#requires -Version 7.4
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1')

function ConvertTo-ApimCleanupUtc {
    param($Value)
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) {
        return ([DateTimeOffset]$Value).ToUniversalTime()
    }
    if ($Value -isnot [string] -or $Value -cnotmatch '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z') {
        throw 'Cleanup timestamps require an explicit UTC offset; unspecified local times are not accepted.'
    }
    [DateTimeOffset]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
}

function ConvertTo-ApimSubscriptionMetadata {
    param($Subscription, [string]$ServiceId)
    $name = [string]$Subscription.name
    if ($name -cnotmatch '\A[a-zA-Z0-9._-]+\z' -or
        $Subscription.id -ine ($ServiceId + '/subscriptions/' + $name) -or
        [string]::IsNullOrWhiteSpace($Subscription.properties.state)) {
        throw 'APIM returned incomplete or out-of-scope subscription metadata.'
    }
    [ordered]@{
        id = [string]$Subscription.id
        name = $name
        displayName = [string]$Subscription.properties.displayName
        ownerId = [string]$Subscription.properties.ownerId
        scope = [string]$Subscription.properties.scope
        state = [string]$Subscription.properties.state
    }
}

function Invoke-ApimSubscriptionRequest {
    param(
        $Context, [ValidateSet('GET','DELETE')][string]$Method = 'GET',
        [string]$Name = '', [string]$NextLink = '', [string]$ETag = ''
    )
    if (($Name -and $Name -cnotmatch '\A[a-zA-Z0-9._-]+\z') -or
        ($NextLink -and ($Name -or $Method -cne 'GET')) -or ($Method -ceq 'DELETE' -and -not $Name)) {
        throw 'Subscription requests require one exact resource, never a wildcard or arbitrary path.'
    }
    $collection = $Context.target.serviceUrl + '/subscriptions'
    $url = $collection + $(if ($Name) { '/' + $Name }) + '?api-version=2024-05-01'
    if ($NextLink) {
        $next = [uri]$NextLink
        if (-not $next.IsAbsoluteUri -or
            $next.GetLeftPart([UriPartial]::Path) -ine $collection -or $next.UserInfo -or $next.Fragment) {
            throw 'APIM returned a subscription continuation link outside the approved collection.'
        }
        $url = $NextLink
    }
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), $url)
    try {
        if ($Method -ceq 'DELETE') {
            $request.Headers.IfMatch.Add([Net.Http.Headers.EntityTagHeaderValue]::Parse((Get-ManualPolicyETag $ETag)))
        }
        $response = $Context.client.SendAsync($request).GetAwaiter().GetResult()
        try {
            $status = [int]$response.StatusCode
            if ($status -eq 412) { throw 'Subscription ETag changed (HTTP 412); deletion was not retried.' }
            if (($Method -ceq 'DELETE' -and $status -notin @(200,204)) -or
                ($Method -ceq 'GET' -and $status -notin @(200,404)) -or
                ($status -eq 404 -and -not $Name)) {
                throw "APIM subscription $Method failed with HTTP $status; raw response suppressed, no write retried."
            }
            $body = $null
            if ($Method -ceq 'GET') {
                $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() |
                    ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
                if ($status -eq 404 -and $body.error.code -cnotin @('ResourceNotFound','NotFound','EntityNotFound')) {
                    throw 'Subscription absence could not be verified.'
                }
            }
            @{status = $status; body = $body; etag = [string]$response.Headers.ETag}
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Get-ApimSubscriptionInventory {
    param($Context)
    $serviceId = ([uri]$Context.target.serviceUrl).AbsolutePath
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $links = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $items = [Collections.Generic.List[object]]::new()
    $next = ''
    do {
        $result = Invoke-ApimSubscriptionRequest $Context -NextLink $next
        if (-not $result.body.ContainsKey('value') -or $result.body.value -isnot [array]) {
            throw 'APIM returned an incomplete subscription collection.'
        }
        foreach ($subscription in $result.body.value) {
            $metadata = ConvertTo-ApimSubscriptionMetadata $subscription $serviceId
            if (-not $seen.Add($metadata.id)) { throw 'APIM returned a duplicate subscription.' }
            $items.Add($metadata)
        }
        $next = [string]$result.body.nextLink
        if ($next -and -not $links.Add($next)) { throw 'APIM repeated a subscription continuation link.' }
    } while ($next)
    [ordered]@{
        version = 1
        serviceId = $serviceId
        capturedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        subscriptions = @($items.ToArray() | Sort-Object { $_.id })
    }
}

function Get-ApimSubscriptionMetadataHash {
    param([object[]]$Subscriptions)
    $json = ConvertTo-Json -InputObject @($Subscriptions | Sort-Object { $_.id }) -Depth 20 -Compress
    Get-ManualPolicySha256 ([Text.Encoding]::UTF8.GetBytes($json))
}

function Read-ApimSubscriptionGatewayUsage {
    param($Context, [guid]$WorkspaceId, [DateTimeOffset]$FromUtc)
    if ($WorkspaceId -eq [guid]::Empty -or $FromUtc -ge [DateTimeOffset]::UtcNow) {
        throw 'A real Log Analytics workspace customer ID and historical baseline time are required.'
    }
    $cloudText = az cloud show --only-show-errors -o json
    if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve the active cloud Log Analytics endpoint.' }
    $cloud = ($cloudText -join "`n") | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $endpoint = switch -CaseSensitive ($Context.target.cloudName) {
        'AzureCloud' { 'https://api.loganalytics.io' }
        'AzureUSGovernment' { 'https://api.loganalytics.us' }
        default { throw 'Unsupported Log Analytics cloud.' }
    }
    if ($cloud.name -cne $Context.target.cloudName -or $cloud.endpoints.logAnalyticsResourceId.TrimEnd('/') -cne $endpoint) {
        throw 'The Log Analytics cloud does not match the approved customer target.'
    }
    $serviceId = ([uri]$Context.target.serviceUrl).AbsolutePath
    $until = [DateTimeOffset]::UtcNow
    $query = 'ApiManagementGatewayLogs | where TimeGenerated >= datetime(' + $FromUtc.UtcDateTime.ToString('o') +
        ') and TimeGenerated <= datetime(' + $until.UtcDateTime.ToString('o') + ") | where _ResourceId =~ '$serviceId'" +
        ' | summarize Requests=count() by SubscriptionId=tostring(ApimSubscriptionId) | project SubscriptionId, Requests'
    $path = Join-Path ([IO.Path]::GetTempPath()) ('apim-subscription-usage-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        Save-ManualPolicyJson $path @{query = $query}
        $text = az rest --subscription $Context.target.subscriptionId --method post `
            --url ($endpoint + '/v1/workspaces/' + $WorkspaceId.ToString() + '/query') --resource $endpoint `
            --headers 'Content-Type=application/json' --body ('@' + $path) --only-show-errors -o json
        if ($LASTEXITCODE -ne 0) { throw 'Gateway usage query failed; no cleanup is authorized.' }
        $result = ($text -join "`n") | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
        if ($result.error -or $result.tables.Count -ne 1 -or
            (@($result.tables[0].columns.name) -join ',') -cne 'SubscriptionId,Requests') {
            throw 'Gateway usage query is partial or has an unexpected subscription/count schema.'
        }
        [ordered]@{
            serviceId = $serviceId
            fromUtc = $FromUtc.ToString('o')
            untilUtc = $until.ToString('o')
            checkedUtc = [DateTimeOffset]::UtcNow.ToString('o')
            query = $query
            rows = @($result.tables[0].rows)
        }
    } finally { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop } }
}

function Assert-ApimSubscriptionGatewayUsage {
    param($Usage, $Plan)
    $now = [DateTimeOffset]::UtcNow
    $from = ConvertTo-ApimCleanupUtc $Usage.fromUtc
    $until = ConvertTo-ApimCleanupUtc $Usage.untilUtc
    $checked = ConvertTo-ApimCleanupUtc $Usage.checkedUtc
    if ($Usage.serviceId -ine $Plan.serviceId -or
        $from -gt (ConvertTo-ApimCleanupUtc $Plan.baselineUtc) -or
        $until -lt (ConvertTo-ApimCleanupUtc $Plan.preparedUtc) -or $until -gt $now -or $checked -gt $now -or
        $until -lt $now.AddMinutes(-15) -or $checked -lt $until -or
        -not $Plan.unsampledLoggingConfirmed -or -not $Plan.coverageSubscriptionIds.Count) {
        throw 'Gateway usage evidence is stale, incomplete, out of scope or does not cover the deployment.'
    }
    $counts = @{}
    foreach ($row in $Usage.rows) {
        $count = 0L
        if ($row.Count -ne 2 -or [string]$row[1] -cnotmatch '\A(?:0|[1-9][0-9]*)\z' -or
            -not [long]::TryParse([string]$row[1], [ref]$count)) {
            throw 'Gateway usage contains an invalid request-count row.'
        }
        $id = [string]$row[0]
        if ($id.Contains('/')) {
            if (-not $id.StartsWith($Plan.serviceId + '/subscriptions/', [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Gateway usage contains an unrecognized subscription identifier.'
            }
            $id = $id.Substring(($Plan.serviceId + '/subscriptions/').Length)
        }
        if ($id -and $id -cnotmatch '\A[a-zA-Z0-9._-]+\z') { throw 'Gateway subscription identifier is invalid.' }
        if ($counts.ContainsKey($id)) { throw 'Gateway usage contains duplicate subscription identifiers.' }
        $counts[$id] = $count
    }
    foreach ($id in $Plan.coverageSubscriptionIds) {
        if (-not $counts.ContainsKey($id) -or $counts[$id] -le 0) {
            throw 'Known subscription traffic is missing; zero candidate rows cannot prove logging coverage.'
        }
    }
    foreach ($candidate in $Plan.candidates) {
        if ($counts.ContainsKey($candidate.metadata.name) -and $counts[$candidate.metadata.name] -ne 0) {
            throw ('Candidate subscription has gateway traffic; stop for review: ' + $candidate.metadata.name)
        }
    }
}

function Get-ApimProductCleanupScopes {
    param([string]$ServiceId, [string[]]$ProductNames)
    if (-not $ProductNames.Count) { throw 'Exact approved product names are required.' }
    $scopes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($product in $ProductNames) {
        if ($product -cnotmatch '\Abyok-group-[a-z0-9-]+-(?:std|pw)\z' -or -not $scopes.Add($ServiceId + '/products/' + $product)) {
            throw 'Cleanup accepts only distinct, explicitly approved BYOK-GROUP STD/PW products.'
        }
    }
    return ,$scopes
}

function Test-ApimProductDefaultSubscriptionCandidate {
    param($Metadata, [string]$ServiceId, $Scopes, $ProtectedNames)
    $Metadata.name -cmatch '\A[a-zA-Z0-9._-]+\z' -and
        $Metadata.id -ieq ($ServiceId + '/subscriptions/' + $Metadata.name) -and
        -not $ProtectedNames.Contains($Metadata.name) -and
        $Metadata.name -ine 'master' -and $Metadata.name -inotmatch '^byok-' -and
        [string]::IsNullOrWhiteSpace($Metadata.displayName) -and
        $Metadata.ownerId -ieq ($ServiceId + '/users/1') -and $Scopes.Contains($Metadata.scope)
}

function New-ApimProductSubscriptionCleanupPlan {
    param(
        $Context, $Baseline, [string[]]$ProductNames, [guid]$WorkspaceId,
        [string[]]$CoverageSubscriptionIds, [string[]]$ProtectedSubscriptionIds = @(),
        [switch]$ConfirmUnsampledLogging
    )
    $serviceId = ([uri]$Context.target.serviceUrl).AbsolutePath
    $baselineUtc = ConvertTo-ApimCleanupUtc $Baseline.capturedUtc
    if ($Baseline.version -ne 1 -or $Baseline.serviceId -ine $serviceId -or
        -not $Baseline.Contains('subscriptions') -or
        $baselineUtc -ge [DateTimeOffset]::UtcNow -or
        -not $ConfirmUnsampledLogging -or -not $CoverageSubscriptionIds.Count -or -not $ProductNames.Count) {
        throw 'An authentic pre-deployment baseline, exact products, known traffic and unsampled logging confirmation are required.'
    }
    $scopes = Get-ApimProductCleanupScopes $serviceId $ProductNames
    foreach ($id in @($CoverageSubscriptionIds) + @($ProtectedSubscriptionIds)) {
        if ($id -cnotmatch '\A[a-zA-Z0-9._-]+\z') { throw 'Coverage and protected subscription IDs must be exact names.' }
    }
    $protected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($subscription in $Baseline.subscriptions) {
        if ($subscription.id -ine ($serviceId + '/subscriptions/' + $subscription.name) -or -not $protected.Add($subscription.name)) {
            throw 'The pre-deployment subscription baseline is invalid or contains duplicates.'
        }
    }
    foreach ($id in $ProtectedSubscriptionIds) { $null = $protected.Add($id) }
    $plan = [ordered]@{
        version = 1; serviceId = $serviceId; cloudName = $Context.target.cloudName
        baselineUtc = $baselineUtc.ToString('o'); preparedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        productNames = @($ProductNames); workspaceId = $WorkspaceId.ToString()
        baselineSubscriptionIds = @($Baseline.subscriptions.name); protectedSubscriptionIds = @($ProtectedSubscriptionIds)
        coverageSubscriptionIds = @($CoverageSubscriptionIds); unsampledLoggingConfirmed = $true
        candidates = @(); preserved = @()
    }
    $inventory = Get-ApimSubscriptionInventory $Context
    foreach ($item in $inventory.subscriptions) {
        if (-not (Test-ApimProductDefaultSubscriptionCandidate $item $serviceId $scopes $protected)) {
            $plan.preserved += $item
            continue
        }
        $read = Invoke-ApimSubscriptionRequest $Context -Name $item.name
        $metadata = ConvertTo-ApimSubscriptionMetadata $read.body $serviceId
        if ((Get-ApimSubscriptionMetadataHash @($metadata)) -cne (Get-ApimSubscriptionMetadataHash @($item))) {
            throw 'A candidate changed during planning; prepare and review a new plan.'
        }
        $plan.candidates += @{metadata = $metadata; etag = (Get-ManualPolicyETag $read.etag)}
    }
    $plan.usage = Read-ApimSubscriptionGatewayUsage $Context $WorkspaceId $baselineUtc
    Assert-ApimSubscriptionGatewayUsage $plan.usage $plan
    $plan
}

function Remove-ApimProductDefaultSubscriptions {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        $Context, [string]$PlanPath, [string]$ApprovedPlanSha256, [string]$ReceiptDirectory,
        [switch]$ConfirmNeverDistributed
    )
    $bytes = [IO.File]::ReadAllBytes($PlanPath)
    if ($ApprovedPlanSha256 -cnotmatch '\A[0-9a-fA-F]{64}\z' -or
        (Get-ManualPolicySha256 $bytes) -ine $ApprovedPlanSha256) {
        throw 'The cleanup plan is not the explicitly approved version.'
    }
    $plan = [Text.UTF8Encoding]::new($false, $true).GetString($bytes) | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
    if ($plan.version -ne 1 -or $plan.serviceId -ine ([uri]$Context.target.serviceUrl).AbsolutePath -or
        $plan.cloudName -cne $Context.target.cloudName -or -not $ConfirmNeverDistributed -or
        -not $plan.ContainsKey('baselineSubscriptionIds') -or -not $plan.ContainsKey('protectedSubscriptionIds') -or
        (ConvertTo-ApimCleanupUtc $plan.preparedUtc) -lt [DateTimeOffset]::UtcNow.AddHours(-24)) {
        throw 'Review a current cleanup plan for this exact target and confirm the administrator keys were never distributed.'
    }
    $scopes = Get-ApimProductCleanupScopes $plan.serviceId $plan.productNames
    $protected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($id in @($plan.baselineSubscriptionIds) + @($plan.protectedSubscriptionIds) + @($plan.preserved.name)) {
        if ($id -cnotmatch '\A[a-zA-Z0-9._-]+\z') { throw 'The cleanup protection inventory is invalid.' }
        $null = $protected.Add($id)
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($candidate in $plan.candidates) {
        if (-not $seen.Add($candidate.metadata.name) -or
            -not (Test-ApimProductDefaultSubscriptionCandidate $candidate.metadata $plan.serviceId $scopes $protected)) {
            throw 'The approved plan includes an ineligible or protected subscription; no deletion is permitted.'
        }
    }
    if (-not [IO.Path]::IsPathFullyQualified($ReceiptDirectory) -or
        -not (Test-Path -LiteralPath $ReceiptDirectory -PathType Container) -or
        [IO.Directory]::GetFileSystemEntries($ReceiptDirectory).Count) {
        throw 'Use a new, empty, durable absolute receipt directory.'
    }
    $current = Get-ApimSubscriptionInventory $Context
    $expected = @($plan.preserved) + @($plan.candidates | ForEach-Object { $_.metadata })
    if ((Get-ApimSubscriptionMetadataHash $current.subscriptions) -cne (Get-ApimSubscriptionMetadataHash $expected)) {
        throw 'Subscription metadata changed after approval; no deletion was sent.'
    }
    foreach ($candidate in $plan.candidates) {
        $read = Invoke-ApimSubscriptionRequest $Context -Name $candidate.metadata.name
        if ($read.status -ne 200 -or (Get-ManualPolicyETag $read.etag) -cne $candidate.etag) {
            throw 'A candidate ETag changed after approval; no deletion was sent.'
        }
    }
    $usage = Read-ApimSubscriptionGatewayUsage $Context ([guid]$plan.workspaceId) (ConvertTo-ApimCleanupUtc $plan.baselineUtc)
    Assert-ApimSubscriptionGatewayUsage $usage $plan
    if (-not $plan.candidates.Count -or
        -not $PSCmdlet.ShouldProcess($plan.serviceId, ('Permanently delete ' + $plan.candidates.Count + ' approved unused product-administrator subscriptions'))) {
        return
    }
    Save-ManualPolicyJson (Join-Path $ReceiptDirectory 'approved-plan.json') @{sha256 = $ApprovedPlanSha256; plan = $plan; freshUsage = $usage}
    $deleted = [Collections.Generic.List[string]]::new()
    $succeeded = $false
    try {
        foreach ($candidate in $plan.candidates) {
            $name = $candidate.metadata.name
            $read = Invoke-ApimSubscriptionRequest $Context -Name $name
            if ($read.status -ne 200 -or (Get-ManualPolicyETag $read.etag) -cne $candidate.etag -or
                (Get-ApimSubscriptionMetadataHash @((ConvertTo-ApimSubscriptionMetadata $read.body $plan.serviceId))) -cne
                (Get-ApimSubscriptionMetadataHash @($candidate.metadata))) {
                throw 'Candidate metadata or ETag changed immediately before deletion; stop without retrying.'
            }
            Save-ManualPolicyJson (Join-Path $ReceiptDirectory ($name + '.attempt.json')) @{name = $name; etag = $read.etag; attemptedUtc = [DateTimeOffset]::UtcNow.ToString('o')}
            $null = Invoke-ApimSubscriptionRequest $Context -Method DELETE -Name $name -ETag $read.etag
            $deleted.Add($name)
            if ((Invoke-ApimSubscriptionRequest $Context -Name $name).status -ne 404) {
                throw 'Deleted subscription is still present; stop and inspect the attempt receipt.'
            }
        }
        $after = Get-ApimSubscriptionInventory $Context
        if ((Get-ApimSubscriptionMetadataHash $after.subscriptions) -cne (Get-ApimSubscriptionMetadataHash $plan.preserved)) {
            throw 'Post-cleanup subscription inventory differs from the protected metadata; investigate without further writes.'
        }
        $succeeded = $true
    } finally {
        Save-ManualPolicyJson (Join-Path $ReceiptDirectory 'result.json') @{
            status = $(if ($succeeded) { 'succeeded' } else { 'failed-requires-review' })
            planSha256 = $ApprovedPlanSha256; deleted = @($deleted.ToArray())
            finishedUtc = [DateTimeOffset]::UtcNow.ToString('o'); automaticRetry = $false
        }
    }
    @{deleted = @($deleted.ToArray()); preserved = $plan.preserved.Count; receiptDirectory = $ReceiptDirectory}
}
