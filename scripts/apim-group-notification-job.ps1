#requires -Version 7.6
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'apim-group-notifications.ps1')

function Initialize-ApimNotificationIdentity {
    param([guid]$SubscriptionId,[guid]$ClientId)
    if($SubscriptionId -eq [guid]::Empty -or $ClientId -eq [guid]::Empty){throw 'Notification managed-identity inputs cannot be empty.'}
    $output=az cloud set --name AzureUSGovernment --only-show-errors 2>&1
    if($LASTEXITCODE -ne 0){throw 'Notification government cloud selection failed; CLI output suppressed.'}
    $output=az login --identity --client-id $ClientId.ToString() --only-show-errors --output none 2>&1
    if($LASTEXITCODE -ne 0){throw 'Notification managed-identity login failed; no user-credential fallback is permitted.'}
    $output=az account show --subscription $SubscriptionId.ToString() --only-show-errors --output json 2>&1
    if($LASTEXITCODE -ne 0){throw 'Notification subscription context verification failed; CLI output suppressed.'}
    $account=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes(($output -join "`n")))
    if($account.id -ine $SubscriptionId.ToString() -or $account.environmentName -cne 'AzureUSGovernment' -or $account.state -cne 'Enabled'){
        throw 'Notification identity does not match the reviewed subscription/cloud.'
    }
}

function Get-ApimNotificationAccessToken {
    param($Context,[ValidateSet('https://api.loganalytics.us','https://graph.microsoft.us','https://dod-graph.microsoft.us','https://graph.microsoft.com')][string]$Resource)
    if($Context.tokens.ContainsKey($Resource) -and $Context.tokens[$Resource].expiresUtc -gt [DateTimeOffset]::UtcNow.AddMinutes(2)){
        return $Context.tokens[$Resource].accessToken
    }
    if($Context.tokenProvider){$token=& $Context.tokenProvider $Resource $Context.subscriptionId}
    else{
        $output=az account get-access-token --subscription $Context.subscriptionId --resource $Resource --only-show-errors -o json 2>&1
        if($LASTEXITCODE -ne 0){throw 'Notification token acquisition failed; CLI output suppressed.'}
        $result=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes(($output -join "`n")))
        $token=@{accessToken=$result.accessToken;expiresUtc=[DateTimeOffset]::FromUnixTimeSeconds([long]$result.expires_on)}
    }
    if($token.accessToken -isnot [string] -or [string]::IsNullOrWhiteSpace($token.accessToken) -or
        $token.accessToken -match '[\x00-\x20]' -or (ConvertTo-ApimUsageUtc $token.expiresUtc) -le [DateTimeOffset]::UtcNow.AddMinutes(1)){
        throw 'Notification token acquisition returned an invalid or expired credential.'
    }
    $token=@{accessToken=$token.accessToken;expiresUtc=(ConvertTo-ApimUsageUtc $token.expiresUtc)}
    $Context.tokens[$Resource]=$token
    $token.accessToken
}

function Read-ApimNotificationJobEnvironment {
    foreach($name in @('REPORT_STORAGE_ACCOUNT','REPORT_CONTAINER','REPORT_CONFIG_CONTAINER','REPORT_CONFIG_BLOB','REPORT_RUN_TABLE',
        'REPORT_DELIVERY_TABLE','REPORT_CONTROLLER_ENABLED','REPORT_WORKER_IMAGE','REPORT_WORKER_CLIENT_ID','REPORT_WORKER_IDENTITY_ID',
        'REPORT_RUN_ID','REPORT_AS_OF_UTC','REPORT_SCHEDULED_SLOT_UTC','REPORT_GRAPH_ORIGIN','REPORT_MAIL_SENDER')){
        if(-not [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($name))){throw 'Superseded controller/reporter/storage environment inputs are not accepted.'}
    }
    $mapping=[ordered]@{
        cloudName='REPORT_CLOUD';subscriptionId='AZURE_SUBSCRIPTION_ID';clientId='AZURE_CLIENT_ID'
        scopeAlias='REPORT_SCOPE_ALIAS';configurationSha256='REPORT_CONFIG_SHA256';jobResourceId='REPORT_JOB_RESOURCE_ID'
        imageDigest='REPORT_IMAGE_DIGEST';executionName='CONTAINER_APP_JOB_EXECUTION_NAME';firstBusinessDate='REPORT_FIRST_BUSINESS_DATE'
        jobEnabled='REPORT_JOB_ENABLED';mailEnabled='REPORT_MAIL_ENABLED'
        ingestionLagMinutes='REPORT_LAG_MINUTES';completionDeadlineMinutes='REPORT_DEADLINE_MINUTES'
    }
    $inputs=@{schemaVersion=1}
    foreach($entry in $mapping.GetEnumerator()){
        $value=[Environment]::GetEnvironmentVariable($entry.Value)
        if([string]::IsNullOrWhiteSpace($value)){throw "Required notification environment input $($entry.Value) is missing."}
        if($entry.Key -cin @('jobEnabled','mailEnabled')){
            if($value -cnotin @('true','false')){throw 'Notification enablement must use exact true/false strings.'}
            $inputs[$entry.Key]=$value -ceq 'true'
        }elseif($entry.Key -cin @('ingestionLagMinutes','completionDeadlineMinutes')){
            if($value -cnotmatch '\A[0-9]{1,3}\z'){throw 'Notification schedule inputs must be reviewed integer minutes.'}
            $inputs[$entry.Key]=[int]$value
        }else{$inputs[$entry.Key]=$value}
    }
    Assert-ApimNotificationJobInputs $inputs
    $inputs
}

function Assert-ApimNotificationJobInputs {
    param($Inputs)
    Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $Inputs -Depth 30) job
    foreach($name in @('subscriptionId','clientId')){if([guid]$Inputs[$name] -eq [guid]::Empty){throw 'Notification identity identifiers cannot be empty.'}}
    if(-not $Inputs.jobResourceId.StartsWith('/subscriptions/'+$Inputs.subscriptionId+'/',[StringComparison]::OrdinalIgnoreCase) -or
        -not $Inputs.executionName.StartsWith($Inputs.jobResourceId.Split('/')[-1]+'-',[StringComparison]::Ordinal)){
        throw 'Notification job/execution must match the reviewed subscription and native job name.'
    }
    if(-not $Inputs.jobEnabled -and $Inputs.mailEnabled){throw 'A disabled notification job cannot permit mail.'}
    $null=[datetime]::ParseExact($Inputs.firstBusinessDate,'yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
}

function Read-ApimNotificationInputEnvironment {
    param([ValidateSet('CONFIGURATION','CATALOG','PRICING')][string]$Kind)
    $value=[Environment]::GetEnvironmentVariable('REPORT_'+$Kind+'_BASE64')
    if([string]::IsNullOrEmpty($value) -or $value.Length -gt 11184812 -or $value -match '\s'){
        throw 'Reviewed base64 job input is missing or exceeds the input contract.'
    }
    try{$bytes=[Convert]::FromBase64String($value)}catch [FormatException]{throw 'Reviewed job input is not valid base64; contents suppressed.'}
    if(-not $bytes.Length -or $bytes.Length -gt 8388608){throw 'Reviewed job input must be nonempty and at most 8 MiB.'}
    ,$bytes
}

function Get-ApimNotificationJobSchedule {
    param($Inputs,$NowUtc)
    New-ApimNotificationSchedule @{
        scopeAlias=$Inputs.scopeAlias
        schedule=@{timeZone='Eastern Standard Time';hour=8;minute=0;ingestionLagMinutes=$Inputs.ingestionLagMinutes;completionDeadlineMinutes=$Inputs.completionDeadlineMinutes}
    } $NowUtc
}

function Write-ApimNotificationJobHealth {
    param($Inputs,$Schedule,[string]$Outcome,[string]$Coverage,$NowUtc,[scriptblock]$EventSink)
    if($Outcome -cnotin @('CandidateSkipped','MailAccepted','ReportReadyMailDisabled','MailUnknown','MailFailed','RunFailed') -or
        $Coverage -cnotin @('Unknown','Observed','Partial','NoData')){throw 'Notification health outcome/coverage is not a sanitized contract value.'}
    $event=[ordered]@{
        schemaVersion=2;kind='group-report-health';scopeAlias=$Inputs.scopeAlias;businessDate=$Schedule.businessDate
        runId=$Schedule.runId;jobExecutionName=$Inputs.executionName;scheduledSlotUtc=$Schedule.scheduledSlotUtc
        deadlineUtc=$Schedule.deadlineUtc;outcome=$Outcome;coverage=$Coverage;recordedUtc=(ConvertTo-ApimUsageUtc $NowUtc).ToString('o')
    }
    if($EventSink){$null=& $EventSink $event}else{[Console]::Out.WriteLine((ConvertTo-Json -InputObject $event -Compress))}
}

function New-ApimNotificationJobContext {
    param($Inputs,[byte[]]$ConfigurationBytes,[byte[]]$CatalogBytes,[byte[]]$PricingBytes,
        [Net.Http.HttpClient]$Client,[scriptblock]$TokenProvider,[scriptblock]$Clock={ [DateTimeOffset]::UtcNow },[scriptblock]$EventSink)
    Assert-ApimNotificationJobInputs $Inputs
    $configuration=Read-ApimNotificationConfiguration $ConfigurationBytes $Inputs.configurationSha256
    if($configuration.scopeAlias -cne $Inputs.scopeAlias -or $configuration.subscriptionId -ine $Inputs.subscriptionId -or
        $configuration.schedule.ingestionLagMinutes -ne $Inputs.ingestionLagMinutes -or
        $configuration.schedule.completionDeadlineMinutes -ne $Inputs.completionDeadlineMinutes -or
        ($Inputs.mailEnabled -and -not $configuration.mail.enabled)){
        throw 'Notification configuration does not match the reviewed runtime scope/schedule/mail binding.'
    }
    Assert-ApimNotificationReportInputs $configuration $CatalogBytes $PricingBytes
    $ownsClient=-not $Client
    if($ownsClient){
        $handler=[Net.Http.HttpClientHandler]::new();$handler.AllowAutoRedirect=$false
        $Client=[Net.Http.HttpClient]::new($handler);$Client.Timeout=[timespan]::FromSeconds(60)
    }
    @{
        inputs=$Inputs.Clone();configuration=$configuration;configurationBytes=$ConfigurationBytes.Clone()
        catalogBytes=$CatalogBytes.Clone();pricingBytes=$PricingBytes.Clone()
        subscriptionId=$Inputs.subscriptionId;client=$Client;ownsClient=$ownsClient;tokens=@{};tokenProvider=$TokenProvider
        clock=$Clock;eventSink=$EventSink;lastNow=$null;submissionStarted=$false
    }
}

function Get-ApimNotificationJobNow {
    param($Context)
    $now=ConvertTo-ApimUsageUtc (& $Context.clock)
    if($null -ne $Context.lastNow -and $now -lt $Context.lastNow){throw 'Notification clock moved backwards; no submission may be replayed.'}
    $Context.lastNow=$now
    $now
}

function Assert-ApimNotificationJobDeadline {
    param($Context,$Schedule)
    if((Get-ApimNotificationJobNow $Context) -ge (ConvertTo-ApimUsageUtc $Schedule.deadlineUtc)){
        throw 'Notification completion deadline elapsed; no mail was submitted or replayed.'
    }
}

function Send-ApimNotificationMail {
    param($Context,$Mail,$Schedule)
    Assert-ApimNotificationJobDeadline $Context $Schedule
    Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $Mail -Depth 100) mail
    $configuration=Read-ApimNotificationConfiguration $Context.configurationBytes $Context.inputs.configurationSha256
    if(-not $Context.inputs.mailEnabled -or -not $Mail.sendApproved -or
        $Mail.graphBaseUri -cne $configuration.mail.graphBaseUri -or $Mail.senderMailbox -cne $configuration.mail.senderMailbox -or
        $Mail.configurationSha256 -ine $Context.inputs.configurationSha256 -or $Mail.runId -cne $Schedule.runId -or
        (ConvertTo-Json -InputObject @($Mail.graphRequest.message.toRecipients.emailAddress.address) -Compress) -cne
        (ConvertTo-Json -InputObject @($configuration.mail.recipients) -Compress)){
        throw 'Mail requires the exact reviewed sender, audience, configuration and runtime approval.'
    }
    $uri=$configuration.mail.graphBaseUri+'/v1.0/users/'+[uri]::EscapeDataString($configuration.mail.senderMailbox)+'/sendMail'
    $bodyBytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Mail.graphRequest -Depth 100 -Compress))
    $credential=Get-ApimNotificationAccessToken $Context $configuration.mail.graphBaseUri
    Assert-ApimNotificationJobDeadline $Context $Schedule
    $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,$uri)
    $cancellation=[Threading.CancellationTokenSource]::new()
    try{
        $remaining=(ConvertTo-ApimUsageUtc $Schedule.deadlineUtc)-(Get-ApimNotificationJobNow $Context)
        if($remaining.TotalMilliseconds -le 0){throw 'Notification deadline elapsed before submission.'}
        $cancellation.CancelAfter([timespan]::FromSeconds([Math]::Min(60,$remaining.TotalSeconds)))
        $request.Headers.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$credential)
        $request.Content=[Net.Http.ByteArrayContent]::new($bodyBytes)
        $request.Content.Headers.ContentType=[Net.Http.Headers.MediaTypeHeaderValue]::new('application/json')
        $Context.submissionStarted=$true
        try{$response=$Context.client.SendAsync($request,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cancellation.Token).GetAwaiter().GetResult()}
        catch [Net.Http.HttpRequestException]{throw 'Mail transport outcome is unknown; reconcile without blind replay.'}
        catch [OperationCanceledException]{throw 'Mail submission timed out; reconcile without blind replay.'}
        try{[int]$response.StatusCode}finally{$response.Dispose()}
    }finally{$request.Dispose();$cancellation.Dispose()}
}

function Invoke-ApimNotificationJob {
    param($Context)
    $now=Get-ApimNotificationJobNow $Context
    $schedule=Get-ApimNotificationJobSchedule $Context.inputs $now
    $outcome='RunFailed';$coverage='Unknown';$temporary=$null
    $Context.submissionStarted=$false
    try{
        Assert-ApimNotificationJobInputs $Context.inputs
        if(-not $Context.inputs.jobEnabled -or $schedule.businessDate -clt $Context.inputs.firstBusinessDate -or
            $now -lt (ConvertTo-ApimUsageUtc $schedule.scheduledSlotUtc) -or $now -ge (ConvertTo-ApimUsageUtc $schedule.deadlineUtc)){
            $outcome='CandidateSkipped'
            return @{outcome=$outcome;coverage=$coverage;runId=$schedule.runId}
        }
        $configuration=Read-ApimNotificationConfiguration $Context.configurationBytes $Context.inputs.configurationSha256
        Assert-ApimNotificationReportInputs $configuration $Context.catalogBytes $Context.pricingBytes
        $temporary=[IO.Directory]::CreateTempSubdirectory('byok-notification-inputs-').FullName
        $catalog=Join-Path $temporary 'catalog.json';$pricing=Join-Path $temporary 'pricing.json'
        [IO.File]::WriteAllBytes($catalog,$Context.catalogBytes);[IO.File]::WriteAllBytes($pricing,$Context.pricingBytes)
        $inputs=Read-ApimGroupUsageInputs $catalog $pricing
        $target=New-ManualPolicyServiceTarget $configuration.cloudName ([guid]$configuration.subscriptionId) $configuration.resourceGroup $configuration.apimName
        $queryContext=@{target=$target;client=$Context.client;queryEndpoint='https://api.loganalytics.us'}
        $summaries=[Collections.Generic.List[object]]::new()
        foreach($month in (Get-ApimNotificationMonths $configuration $schedule.asOfUtc)){
            Assert-ApimNotificationJobDeadline $Context $schedule
            $credential=Get-ApimNotificationAccessToken $Context 'https://api.loganalytics.us'
            $Context.client.DefaultRequestHeaders.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$credential)
            Assert-ApimNotificationJobDeadline $Context $schedule
            $query=New-ApimGroupUsageQuery $inputs $month $schedule.asOfUtc $configuration.appInsightsResourceId $configuration.gatewayRole
            $result=Invoke-ApimGroupUsageQuery $queryContext ([guid]$configuration.workspaceId) $query
            Assert-ApimNotificationJobDeadline $Context $schedule
            $rows=ConvertFrom-ApimGroupUsageResult $result $query
            $report=Get-ApimGroupUsageReport $inputs $query $rows $target ([guid]$configuration.workspaceId)
            $summaries.Add((Get-ApimNotificationSummary $report $configuration $schedule.runId $Context.inputs.configurationSha256))
        }
        $coverage=$summaries[0].status
        $previous=@($summaries | Select-Object -Skip 1)
        $mail=New-ApimNotificationMailPayload $summaries[0] $configuration $previous
        Assert-ApimNotificationJobDeadline $Context $schedule
        if(-not $Context.inputs.mailEnabled){
            $outcome='ReportReadyMailDisabled'
            return @{outcome=$outcome;coverage=$coverage;runId=$schedule.runId}
        }
        $status=Send-ApimNotificationMail $Context $mail $schedule
        if($status -eq 202){$outcome='MailAccepted'}
        elseif($status -ge 400 -and $status -lt 500){$outcome='MailFailed';throw "Mail rejected with HTTP $status; no retry was made."}
        else{$outcome='MailUnknown';throw "Unexpected mail HTTP $status; submission outcome is unknown and was not replayed."}
        @{outcome=$outcome;coverage=$coverage;runId=$schedule.runId}
    }finally{
        if($Context.submissionStarted -and $outcome -ceq 'RunFailed'){$outcome='MailUnknown'}
        try{Write-ApimNotificationJobHealth $Context.inputs $schedule $outcome $coverage (Get-ApimNotificationJobNow $Context) $Context.eventSink}
        finally{if($temporary){[IO.Directory]::Delete($temporary,$true)}}
    }
}
