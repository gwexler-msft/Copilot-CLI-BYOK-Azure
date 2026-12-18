#requires -Version 7.6
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'apim-group-usage.ps1')

function Get-ApimNotificationJobEntryPoint {
    param([ValidateSet('notification')][string]$Kind='notification')
    ,@('pwsh','-NoLogo','-NoProfile','-NonInteractive','-File','/opt/worker/scripts/run-apim-group-notification-job.ps1')
}

function Assert-ApimNotificationSchema {
    param([string]$Json, [ValidateSet('config','summary','deployment','mail','job')][string]$Kind)
    $schemas = Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'monitoring') 'schemas'
    $schema = Join-Path $schemas "group-notification-$Kind.schema.json"
    if (-not (Test-Path -LiteralPath $schema -PathType Leaf)) { throw 'Notification schema is missing.' }
    if (-not (Test-Json -Json $Json -SchemaFile $schema -ErrorAction SilentlyContinue)) {
        throw "Notification $Kind does not match its versioned contract; contents suppressed."
    }
}

function ConvertFrom-ApimNotificationJson {
    param([byte[]]$Bytes)
    if (-not $Bytes.Length -or $Bytes.Length -gt 8388608) { throw 'Notification JSON must be nonempty and at most 8 MiB.' }
    try { $text = [Text.UTF8Encoding]::new($false,$true).GetString($Bytes) }
    catch [Text.DecoderFallbackException] { throw 'Notification JSON must be UTF-8.' }
    try {
        $document = [Text.Json.JsonDocument]::Parse($text)
        try {
            if ($document.RootElement.ValueKind -ne [Text.Json.JsonValueKind]::Object) { throw 'Notification JSON requires an object root.' }
        } finally { $document.Dispose() }
    } catch [Text.Json.JsonException] { throw 'Notification JSON is malformed; contents suppressed.' }
    ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 -NoEnumerate -DateKind String -ErrorAction Stop
}

function Assert-ApimNotificationAddress {
    param([string]$Address)
    if ($Address -match '[\x00-\x20]' -or $Address.Length -gt 254) { throw 'Notification mailbox address is invalid.' }
    [Net.Mail.MailAddress]$mailbox = $null
    if (-not [Net.Mail.MailAddress]::TryCreate($Address, [ref]$mailbox)) { throw 'Notification mailbox address is invalid.' }
    if ($mailbox.Address -cne $Address -or $mailbox.DisplayName) { throw 'Notification mailbox must be a plain address, not a display-name expression.' }
}

function Read-ApimNotificationConfiguration {
    param([byte[]]$Bytes, [string]$ExpectedSha256)
    if ($ExpectedSha256 -cnotmatch '\A[0-9A-Fa-f]{64}\z' -or (Get-ManualPolicySha256 $Bytes) -ine $ExpectedSha256) {
        throw 'Notification configuration hash does not match the reviewed input.'
    }
    $config = ConvertFrom-ApimNotificationJson $Bytes
    Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $config -Depth 100) config
    foreach ($value in @($config.subscriptionId,$config.workspaceId)) {
        if ([guid]$value -eq [guid]::Empty) { throw 'Notification target identifiers cannot be empty.' }
    }
    if (-not $config.appInsightsResourceId.StartsWith('/subscriptions/'+$config.subscriptionId+'/', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Notification telemetry resource does not match the approved subscription.'
    }
    Assert-ApimNotificationAddress $config.mail.senderMailbox
    $recipients = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($address in $config.mail.recipients) {
        Assert-ApimNotificationAddress $address
        if (-not $recipients.Add($address)) { throw 'Notification audience contains duplicate addresses.' }
    }
    if ($config.mail.enabled -and (-not $config.mail.inlineContentApproved -or
        -not $config.mail.audienceApproved)) {
        throw 'Notification sending requires explicit inline content and audience approvals.'
    }
    $config
}

function Assert-ApimNotificationReportInputs {
    param($Configuration,[byte[]]$CatalogBytes,[byte[]]$PricingBytes)
    foreach($kind in @('catalog','pricing')){
        $bytes=if($kind -ceq 'catalog'){$CatalogBytes}else{$PricingBytes}
        if(-not $bytes.Length -or $bytes.Length -gt 8388608 -or (Get-ManualPolicySha256 $bytes) -ine $Configuration[$kind].sha256){
            throw 'Notification report input hash does not match the reviewed configuration.'
        }
    }
}

function New-ApimNotificationSchedule {
    param($Configuration, $NowUtc = [DateTimeOffset]::UtcNow)
    $now = ConvertTo-ApimUsageUtc $NowUtc
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Configuration.schedule.timeZone)
    $local = [TimeZoneInfo]::ConvertTime($now,$zone)
    $wallTime = [DateTime]::SpecifyKind($local.Date.AddHours($Configuration.schedule.hour).AddMinutes($Configuration.schedule.minute),[DateTimeKind]::Unspecified)
    $slot = [DateTimeOffset]::new([TimeZoneInfo]::ConvertTimeToUtc($wallTime,$zone))
    $cutoff = $slot.AddMinutes(-$Configuration.schedule.ingestionLagMinutes)
    @{
        businessDate = $local.ToString('yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
        scheduledSlotUtc = $slot.ToString('o')
        asOfUtc = $cutoff.ToString('o')
        runId = $Configuration.scopeAlias+'-'+$slot.ToString("yyyyMMdd't'HHmmss'z'",[Globalization.CultureInfo]::InvariantCulture)
        deadlineUtc = $slot.AddMinutes($Configuration.schedule.completionDeadlineMinutes).ToString('o')
    }
}

function Get-ApimNotificationMonths {
    param($Configuration, $AsOfUtc)
    $cutoff = ConvertTo-ApimUsageUtc $AsOfUtc
    $months = [Collections.Generic.List[string]]::new()
    $months.Add($cutoff.ToString('yyyy-MM',[Globalization.CultureInfo]::InvariantCulture))
    if ($cutoff.Day -le $Configuration.schedule.correctionDays) {
        $months.Add($cutoff.AddMonths(-1).ToString('yyyy-MM',[Globalization.CultureInfo]::InvariantCulture))
    }
    ,$months.ToArray()
}

function Get-ApimNotificationSummary {
    param($Report, $Configuration, [string]$RunId, [string]$ConfigurationSha256)
    if ($Report.version -ne 1 -or $Report.kind -cne 'apim-monthly-group-usage' -or
        $Report.status -cnotin @('Observed','Incomplete','NoData') -or
        $Report.groups -isnot [array] -or $Report.groups.Count -ne $Report.summary.catalogGroups) {
        throw 'Notification requires the unchanged version-1 usage-report contract.'
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $groups = @(foreach ($group in $Report.groups | Sort-Object tier -CaseSensitive) {
        if (-not $names.Add($group.tier)) { throw 'Notification report contains duplicate groups.' }
        foreach ($field in @('observedInputTokens','observedOutputTokens','observedTokens')) {
            if ($null -ne $group[$field]) { $null = Get-ApimUsageCount $group[$field] }
        }
        if ($group.status -ceq 'NoData' -and @('observedInputTokens','observedOutputTokens','observedTokens').Where({$null -ne $group[$_]}).Count) {
            throw 'No-data group cannot contain invented observations.'
        }
        @{
            tier = $group.tier; displayName = $group.groupName; status = $group.status
            sourceAllowancePerPool = $group.monthlyGroupTokenQuota
            observedInputTokens = $group.observedInputTokens; observedOutputTokens = $group.observedOutputTokens
            observedTokens = $group.observedTokens
        }
    })
    $summary = [ordered]@{
        schemaVersion = 1; kind = 'apim-group-notification-summary'; scopeAlias = $Configuration.scopeAlias
        runId = $RunId; configurationSha256 = $ConfigurationSha256
        period = @{month=$Report.period.month;fromUtc=$Report.period.fromUtc;untilUtcExclusive=$Report.period.untilUtcExclusive}
        generatedUtc = $Report.generatedUtc
        status = $(if($Report.status -ceq 'Incomplete'){'Partial'}else{$Report.status})
        catalogGroupCount = $groups.Count; groups = $groups; warnings = @($Report.warnings)
        credentialPoolBasis = 'CombinedObservationsIndependentPools'
        provesQuotaRemaining = $false; provesBilledSpend = $false; completeMonthlyCoverageProven = $false
    }
    Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $summary -Depth 100) summary
    $summary
}

function New-ApimNotificationMailPayload {
    param($Summary, $Configuration, [object[]]$PreviousMonths = @())
    Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $Summary -Depth 100) summary
    if($PreviousMonths.Count -gt 1){throw 'Email supports only the current and adjacent previous UTC month.'}
    foreach($previous in $PreviousMonths){
        Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $previous -Depth 100) summary
        $expected=(ConvertTo-ApimUsageUtc ($Summary.period.month+'-01T00:00:00Z')).AddMonths(-1).ToString('yyyy-MM')
        if($previous.period.month -cne $expected -or $previous.scopeAlias -cne $Summary.scopeAlias -or
            $previous.runId -cne $Summary.runId -or $previous.configurationSha256 -ine $Summary.configurationSha256){
            throw 'Previous-month email data must match the adjacent month and reviewed run/configuration.'
        }
    }
    $encode = { param($Value) [Net.WebUtility]::HtmlEncode([string]$Value) }
    $formatCount = { param($Value) if($null -eq $Value){'No observations'}else{([long]$Value).ToString('N0',[Globalization.CultureInfo]::InvariantCulture)} }
    $body = [Text.StringBuilder]::new()
    $null = $body.Append('<html><body><h1>Observed group usage</h1><p>Status: <strong>')
    $null = $body.Append((& $encode $Summary.status)).Append('</strong>; UTC month: ').Append((& $encode $Summary.period.month))
    $cutoff = ConvertTo-ApimUsageUtc $Summary.period.untilUtcExclusive
    $local = [TimeZoneInfo]::ConvertTime($cutoff,[TimeZoneInfo]::FindSystemTimeZoneById($Configuration.schedule.timeZone))
    $null = $body.Append('; cutoff: ').Append((& $encode $cutoff.ToString('o'))).Append(' / ').Append((& $encode $local.ToString('yyyy-MM-dd HH:mm zzz'))).Append(' Eastern.</p>')
    $null = $body.Append('<p>Generated: ').Append((& $encode $Summary.generatedUtc)).Append('</p>')
    $null = $body.Append('<p><strong>Observed telemetry is not remaining quota or billed spend. Coverage is not proven complete. Native/JWT observations are combined; their counters can be independent.</strong></p>')
    foreach($period in (@($Summary)+@($PreviousMonths))){
        $null=$body.Append('<h2>UTC month ').Append((& $encode $period.period.month)).Append('</h2><p>Status: ')
        $null=$body.Append((& $encode $period.status)).Append('; interval: ').Append((& $encode $period.period.fromUtc))
        $null=$body.Append(' to ').Append((& $encode $period.period.untilUtcExclusive)).Append(' (end exclusive).</p>')
        $null = $body.Append('<table><thead><tr><th>Group</th><th>Observed input</th><th>Observed output</th><th>Observed total</th><th>Current allowance per pool</th><th>Observation status</th></tr></thead><tbody>')
        foreach ($group in $period.groups) {
            $null = $body.Append('<tr><td>').Append((& $encode $group.displayName)).Append('</td>')
            foreach ($field in @('observedInputTokens','observedOutputTokens','observedTokens','sourceAllowancePerPool')) {
                $null = $body.Append('<td>').Append((& $encode (& $formatCount $group[$field]))).Append('</td>')
            }
            $null = $body.Append('<td>').Append((& $encode $group.status)).Append('</td></tr>')
        }
        $null = $body.Append('</tbody></table><ul>')
        foreach ($warning in $period.warnings) { $null = $body.Append('<li>').Append((& $encode $warning)).Append('</li>') }
        $null = $body.Append('</ul>')
    }
    $null = $body.Append('<p>Run reference: ').Append((& $encode $Summary.runId)).Append('</p></body></html>')
    $html = $body.ToString()
    if ([Text.Encoding]::UTF8.GetByteCount($html) -gt $Configuration.mail.maxBodyBytes) { throw 'Notification body exceeds the reviewed size limit; no rows were silently truncated.' }
    $subject = $Configuration.mail.subjectPrefix+' - '+$Summary.period.month+' - '+$cutoff.ToString('yyyy-MM-dd')+' - '+$Summary.status
    $payload=@{
        schemaVersion=1; kind='apim-group-notification-mail'; scopeAlias=$Summary.scopeAlias; runId=$Summary.runId
        configurationSha256=$Summary.configurationSha256; graphBaseUri=$Configuration.mail.graphBaseUri
        senderMailbox=$Configuration.mail.senderMailbox; audienceVersion=$Configuration.mail.audienceVersion
        sendApproved=($Configuration.mail.enabled -and $Configuration.mail.inlineContentApproved -and $Configuration.mail.audienceApproved)
        graphRequest=@{message=@{subject=$subject;body=@{contentType='HTML';content=$html}
            toRecipients=@($Configuration.mail.recipients | ForEach-Object {@{emailAddress=@{address=$_}}})
            internetMessageHeaders=@(@{name='x-byok-report-run';value=$Summary.runId})};saveToSentItems=$true}
    }
    Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $payload -Depth 100) mail
    $payload
}
