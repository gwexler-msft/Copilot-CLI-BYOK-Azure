#requires -Version 7.4
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1')

function ConvertTo-EntraTierCanonicalValue {
    param($Value)
    if ($Value -is [Collections.IDictionary]) {
        $result = [ordered]@{}
        $keys = [string[]]@($Value.Keys)
        [Array]::Sort($keys, [StringComparer]::Ordinal)
        foreach ($key in $keys) {
            $result[$key] = ConvertTo-EntraTierCanonicalValue $Value[$key]
        }
        return $result
    }
    if ($Value -is [array]) {
        $items = [Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-EntraTierCanonicalValue $item)) }
        return ,$items.ToArray()
    }
    $Value
}

function Get-EntraTierValueHash {
    param($Value)
    $json = ConvertTo-Json -InputObject (ConvertTo-EntraTierCanonicalValue $Value) -Depth 100 -Compress
    Get-ManualPolicySha256 ([Text.Encoding]::UTF8.GetBytes($json))
}

function Get-EntraTierSourceHashes {
    param([string]$GroupBindingsPath)
    $root = Split-Path -Parent $PSScriptRoot
    $files = [ordered]@{
        catalog = Join-Path $root 'infra\apim-tier-catalog.example.json'
        definitions = Join-Path $root 'infra\entra-group-tiers.example.gov.bicepparam'
        implementation = Join-Path $PSScriptRoot 'entra-group-tiers.ps1'
        deployment = Join-Path $PSScriptRoot 'deploy-entra-group-tiers.ps1'
        helpers = Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1'
        bindings = $GroupBindingsPath
    }
    $hashes = [ordered]@{}
    foreach ($key in $files.Keys) {
        $hashes[$key] = (Get-FileHash -LiteralPath $files[$key] -Algorithm SHA256 -ErrorAction Stop).Hash
    }
    $hashes
}

function Get-EntraTierDefinitions {
    param([guid]$ApplicationId, [string]$BicepExecutable = 'bicep')
    if ($ApplicationId -eq [guid]::Empty) { throw 'An explicit gateway application ID is required.' }
    $previous = $env:BYOK_GATEWAY_API_APP_ID
    $path = [IO.Path]::GetTempFileName()
    try {
        $env:BYOK_GATEWAY_API_APP_ID = $ApplicationId.ToString()
        $source = Join-Path (Split-Path -Parent $PSScriptRoot) 'infra\entra-group-tiers.example.gov.bicepparam'
        $diagnostics = & $BicepExecutable build-params $source --outfile $path 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Entra tier definition compilation failed: $($diagnostics -join [Environment]::NewLine)" }
        $parameters = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -Depth 100).parameters
        @{applicationId = $parameters.targetApplicationId.value; tierRoles = $parameters.tierRoles.value}
    } finally {
        $env:BYOK_GATEWAY_API_APP_ID = $previous
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
    }
}

function Invoke-EntraTierAzJson {
    param([string[]]$Arguments)
    $text = az @Arguments --only-show-errors -o json
    if ($LASTEXITCODE -ne 0) { throw 'Azure CLI context/token acquisition failed; no directory write was sent.' }
    ($text -join "`n") | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
}

function New-EntraTierContext {
    param(
        [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName,
        [guid]$TenantId, [guid]$ApplicationId
    )
    if ($TenantId -eq [guid]::Empty -or $ApplicationId -eq [guid]::Empty) {
        throw 'Set the exact tenant and gateway application IDs before accessing the directory.'
    }
    $graph = if ($CloudName -ceq 'AzureUSGovernment') { 'https://graph.microsoft.us' } else { 'https://graph.microsoft.com' }
    $account = Invoke-EntraTierAzJson @('account','show')
    $cloud = Invoke-EntraTierAzJson @('cloud','show')
    if ($account.tenantId -ine $TenantId.ToString() -or $account.environmentName -cne $CloudName -or
        $account.state -cne 'Enabled' -or $cloud.name -cne $CloudName -or
        ([string]$cloud.endpoints.microsoftGraphResourceId).TrimEnd('/') -cne $graph) {
        throw 'Azure CLI tenant/cloud does not match the approved directory target.'
    }
    $token = Invoke-EntraTierAzJson @('account','get-access-token','--resource',$graph)
    if ([string]::IsNullOrWhiteSpace($token.accessToken) -or $token.tenant -ine $TenantId.ToString()) {
        throw 'Graph token acquisition did not return a token for the approved tenant.'
    }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds(60)
    $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token.accessToken)
    $client.DefaultRequestHeaders.Accept.ParseAdd('application/json')
    $token = $null
    @{
        target = [ordered]@{cloudName = $CloudName; tenantId = $TenantId.ToString(); applicationId = $ApplicationId.ToString(); graph = $graph}
        client = $client
    }
}

function Invoke-EntraTierGraph {
    param(
        $Context, [ValidateSet('GET','PATCH','POST')][string]$Method = 'GET',
        [string]$Path, $Body, [string]$NextLink = ''
    )
    if ($Path -cnotmatch '\A/(applications|servicePrincipals|groups)(?:/|\()' -or
        $Path.Contains('..') -or $Path.Contains('#') -or $Path.Contains('\')) {
        throw 'Directory request path is outside the tier deployment surface.'
    }
    $url = $Context.target.graph + '/v1.0' + $Path
    if ($NextLink) {
        $next = [uri]$NextLink
        if ($Method -cne 'GET' -or -not $next.IsAbsoluteUri -or $next.UserInfo -or $next.Fragment -or
            $next.GetLeftPart([UriPartial]::Path) -cne ([uri]$url).GetLeftPart([UriPartial]::Path)) {
            throw 'Graph continuation left the approved collection.'
        }
        $url = $NextLink
    }
    if (($Method -ceq 'PATCH' -and
            ($Path -cnotmatch '\A/applications/[0-9a-f-]{36}\z' -or $Body.Count -ne 1 -or -not $Body.Contains('appRoles'))) -or
        ($Method -ceq 'POST' -and
            ($Path -cnotmatch '\A/servicePrincipals/[0-9a-f-]{36}/appRoleAssignedTo\z' -or
             (($Body.Keys | Sort-Object) -join ',') -cne 'appRoleId,principalId,resourceId'))) {
        throw 'Only an appRoles-only PATCH and exact group-role assignment POSTs are permitted.'
    }
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), $url)
    try {
        if ($Method -cne 'GET') {
            $request.Content = [Net.Http.StringContent]::new(
                (ConvertTo-Json -InputObject $Body -Depth 100 -Compress), [Text.Encoding]::UTF8, 'application/json')
        }
        $response = $Context.client.SendAsync($request).GetAwaiter().GetResult()
        try {
            $status = [int]$response.StatusCode
            $expected = switch ($Method) { 'GET' { @(200) }; 'PATCH' { @(200,204) }; 'POST' { @(201) } }
            if ($status -notin $expected) {
                throw "Graph $Method failed with HTTP $status at $Path. No write was retried; check directory permissions and the deployment receipts."
            }
            $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if ($text) { $text | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop }
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Get-EntraTierCollection {
    param($Context, [string]$Path)
    $items = [Collections.Generic.List[object]]::new()
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $links = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $next = ''
    do {
        $page = Invoke-EntraTierGraph $Context -Path $Path -NextLink $next
        if (-not $page.ContainsKey('value') -or $page.value -isnot [array]) {
            throw 'Graph returned an incomplete directory collection.'
        }
        foreach ($item in $page.value) {
            if ([string]::IsNullOrWhiteSpace($item.id) -or -not $ids.Add($item.id)) {
                throw 'Graph returned a missing or duplicate directory object ID.'
            }
            $items.Add($item)
        }
        $next = [string]$page.'@odata.nextLink'
        if ($next -and -not $links.Add($next)) { throw 'Graph repeated a directory continuation link.' }
    } while ($next)
    $items.ToArray()
}

function ConvertTo-EntraTierRole {
    param($Role)
    if ($Role.id -notmatch '\A[0-9a-fA-F-]{36}\z' -or [guid]$Role.id -eq [guid]::Empty -or
        $Role.isEnabled -isnot [bool] -or $Role.allowedMemberTypes -isnot [array] -or
        -not $Role.allowedMemberTypes.Count -or
        @($Role.allowedMemberTypes | Where-Object { $_ -cnotin @('User','Application') }).Count) {
        throw 'Application returned an incomplete app-role definition.'
    }
    [ordered]@{
        id = ([guid]$Role.id).ToString()
        allowedMemberTypes = @($Role.allowedMemberTypes | Sort-Object -CaseSensitive)
        description = $Role.description
        displayName = $Role.displayName
        isEnabled = $Role.isEnabled
        value = $Role.value
    }
}

function Get-EntraTierGroupMembership {
    param($Context, [string]$GroupId, [string]$DisplayName, [switch]$Authoritative)
    $group = Invoke-EntraTierGraph $Context -Path ("/groups/${GroupId}?" + '$select=id,displayName,securityEnabled')
    if ($group.id -ine $GroupId -or ($Authoritative -and
        ($group.securityEnabled -isnot [bool] -or -not $group.securityEnabled -or
         $group.displayName -cne $DisplayName))) {
        throw 'An authoritative group is missing, renamed or not security-enabled.'
    }
    $members = @(Get-EntraTierCollection $Context ("/groups/$GroupId/members?" + '$select=id'))
    if (@($members | Where-Object { [string]::IsNullOrWhiteSpace($_.'@odata.type') }).Count) {
        throw 'Directory membership omitted object types; the cohort audit is incomplete.'
    }
    if ($Authoritative -and @($members | Where-Object { $_.'@odata.type' -ceq '#microsoft.graph.group' }).Count) {
        throw 'Named tier groups must not contain nested groups: group app-role assignments do not expand nested membership.'
    }
    $users = @($members | Where-Object { $_.'@odata.type' -ceq '#microsoft.graph.user' } | ForEach-Object { $_.id } | Sort-Object)
    $transitive = @()
    if ($Authoritative) {
        $transitive = @(Get-EntraTierCollection $Context ("/groups/$GroupId/transitiveMembers/microsoft.graph.user?" + '$select=id') |
            ForEach-Object { $_.id } | Sort-Object)
        if (($users -join ',') -cne ($transitive -join ',')) { throw 'Named group direct/transitive users differ; nested or partial membership needs review.' }
    }
    [ordered]@{
        id = $GroupId; displayName = $group.displayName; securityEnabled = $group.securityEnabled
        directMembers = @($members | Sort-Object { $_.id }); transitiveUserIds = $transitive
    }
}

function New-EntraGroupTierPlan {
    param($Context, $Definitions, $GroupBindings, $SourceHashes)
    if ($Definitions.applicationId -ine $Context.target.applicationId -or
        $GroupBindings.version -ne 1 -or $GroupBindings.tenantId -ine $Context.target.tenantId -or
        $GroupBindings.applicationId -ine $Context.target.applicationId -or
        $Definitions.tierRoles -isnot [array] -or -not $Definitions.tierRoles.Count -or
        $GroupBindings.bindings -isnot [array] -or $GroupBindings.bindings.Count -ne $Definitions.tierRoles.Count) {
        throw 'Definitions and authoritative group bindings must match the exact target and tier count.'
    }
    $bindingMap = @{}
    $groupIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($binding in $GroupBindings.bindings) {
        if ($binding.tier -cnotmatch '\Abyok-group-[a-z0-9]+(?:-[a-z0-9]+)*-(std|pw)\z' -or
            $binding.groupId -notmatch '\A[0-9a-fA-F-]{36}\z' -or [guid]$binding.groupId -eq [guid]::Empty -or
            $bindingMap.ContainsKey($binding.tier) -or -not $groupIds.Add($binding.groupId)) {
            throw 'Every named tier requires one distinct authoritative group GUID.'
        }
        $bindingMap[$binding.tier] = ([guid]$binding.groupId).ToString()
    }
    $applicationId = $Context.target.applicationId
    $application = Invoke-EntraTierGraph $Context -Path (
        "/applications(appId='$applicationId')?" + '$select=id,appId,displayName,appRoles,api,identifierUris,optionalClaims,groupMembershipClaims,requiredResourceAccess')
    $sp = Invoke-EntraTierGraph $Context -Path (
        "/servicePrincipals(appId='$applicationId')?" + '$select=id,appId,appOwnerOrganizationId,appRoles,appRoleAssignmentRequired')
    if ($application.appId -ine $applicationId -or $sp.appId -ine $applicationId -or
        $sp.appOwnerOrganizationId -ine $Context.target.tenantId -or
        $application.id -notmatch '\A[0-9a-fA-F-]{36}\z' -or $sp.id -notmatch '\A[0-9a-fA-F-]{36}\z' -or
        $application.appRoles -isnot [array] -or $sp.appRoles -isnot [array]) {
        throw 'Gateway application/service principal ownership could not be verified.'
    }
    $roles = @($application.appRoles | ForEach-Object { ConvertTo-EntraTierRole $_ } | Sort-Object { $_.id })
    if (@($roles.id | Sort-Object -Unique).Count -ne $roles.Count) { throw 'Application contains duplicate role IDs.' }
    foreach ($value in @('BYOK.Standard','BYOK.Power')) {
        $legacy = @($roles | Where-Object value -CEQ $value)
        if ($legacy.Count -ne 1 -or -not $legacy[0].isEnabled -or $legacy[0].allowedMemberTypes -cnotcontains 'User') {
            throw "The enabled legacy $value role must already exist and remain unchanged."
        }
    }
    $addRoles = [Collections.Generic.List[object]]::new()
    $expectedRoles = [Collections.Generic.List[object]]::new()
    foreach ($role in $roles) { $expectedRoles.Add($role) }
    $desiredByGroup = @{}
    $desiredByRole = @{}
    foreach ($entry in $Definitions.tierRoles) {
        $role = ConvertTo-EntraTierRole $entry.role
        if (-not $bindingMap.ContainsKey($entry.tier) -or
            $entry.groupDisplayName -cne $role.value -or $role.displayName -cne $role.value -or
            $role.value -cnotmatch '\ABYOK-GROUP-.+-(STD|PW)\z' -or $role.value.ToLowerInvariant() -cne $entry.tier -or
            -not $role.isEnabled -or ($role.allowedMemberTypes -join ',') -cne 'User' -or
            $desiredByRole.ContainsKey($role.id) -or $desiredByGroup.ContainsKey($bindingMap[$entry.tier])) {
            throw 'Catalog roles must have unique IDs, exact group names and enabled User-only membership.'
        }
        $existing = @($roles | Where-Object { $_.id -ieq $role.id -or $_.value -ieq $role.value })
        if ($existing.Count -gt 1 -or
            ($existing.Count -eq 1 -and (Get-EntraTierValueHash $existing[0]) -cne (Get-EntraTierValueHash $role))) {
            throw "Existing role conflicts with the catalog definition for $($entry.tier); no role will be replaced."
        }
        if (-not $existing.Count) { $addRoles.Add($role); $expectedRoles.Add($role) }
        $desiredByRole[$role.id] = $bindingMap[$entry.tier]
        $desiredByGroup[$bindingMap[$entry.tier]] = @{tier = $entry.tier; groupDisplayName = $entry.groupDisplayName; roleId = $role.id}
    }
    $sp.appRoles = @($sp.appRoles | ForEach-Object { ConvertTo-EntraTierRole $_ } | Sort-Object { $_.id })
    if ((Get-EntraTierValueHash $sp.appRoles) -cne (Get-EntraTierValueHash $roles)) {
        throw 'Service-principal app roles differ from the application; wait for propagation or review drift before deployment.'
    }
    $assignments = @(Get-EntraTierCollection $Context ("/servicePrincipals/$($sp.id)/appRoleAssignedTo?" + '$select=id,appRoleId,principalId,principalType,resourceId') |
        Sort-Object { $_.id })
    foreach ($assignment in $assignments) {
        if ($assignment.resourceId -ine $sp.id -or
            $assignment.principalId -notmatch '\A[0-9a-fA-F-]{36}\z' -or
            $assignment.appRoleId -notmatch '\A[0-9a-fA-F-]{36}\z') { throw 'Assignment collection contains an invalid resource or principal.' }
        if ($desiredByRole.ContainsKey($assignment.appRoleId) -and
            ($assignment.principalType -cne 'Group' -or $assignment.principalId -ine $desiredByRole[$assignment.appRoleId])) {
            throw 'A named tier already has an assignment outside its authoritative group; review it before deployment.'
        }
    }
    $addAssignments = @(
        foreach ($groupId in @($desiredByGroup.Keys | Sort-Object)) {
            $entry = $desiredByGroup[$groupId]
            $existing = @($assignments | Where-Object { $_.principalId -ieq $groupId -and $_.appRoleId -ieq $entry.roleId })
            if ($existing.Count -gt 1) { throw 'Duplicate group-role assignments require review.' }
            if (-not $existing.Count) {
                [ordered]@{principalId = $groupId; resourceId = $sp.id; appRoleId = $entry.roleId}
            }
        }
    )
    $mappedRoles = @{}
    foreach ($role in $expectedRoles) {
        if ($role.value -cin @('BYOK.Standard','BYOK.Power') -or $desiredByRole.ContainsKey($role.id)) {
            $mappedRoles[$role.id] = [string]$role.value
        }
    }
    $groupRoles = @{}
    $userRoles = @{}
    foreach ($assignment in @($assignments) + @($addAssignments)) {
        if (-not $mappedRoles.ContainsKey($assignment.appRoleId)) { continue }
        $roleValue = $mappedRoles[$assignment.appRoleId]
        if ($desiredByGroup.ContainsKey($assignment.principalId) -or $assignment.principalType -ceq 'Group') {
            if (-not $groupRoles.ContainsKey($assignment.principalId)) { $groupRoles[$assignment.principalId] = @() }
            $groupRoles[$assignment.principalId] += $roleValue
        } elseif ($assignment.principalType -ceq 'User') {
            if (-not $userRoles.ContainsKey($assignment.principalId)) { $userRoles[$assignment.principalId] = @() }
            $userRoles[$assignment.principalId] += $roleValue
        } else { throw 'A mapped tier assignment has an unsupported principal type.' }
    }
    $groups = @(
        foreach ($groupId in @($groupRoles.Keys | Sort-Object)) {
            $group = Get-EntraTierGroupMembership $Context $groupId $desiredByGroup[$groupId].groupDisplayName `
                -Authoritative:$desiredByGroup.ContainsKey($groupId)
            $users = @($group.directMembers | Where-Object { $_.'@odata.type' -ceq '#microsoft.graph.user' } | ForEach-Object { $_.id })
            foreach ($userId in $users) {
                if (-not $userRoles.ContainsKey($userId)) { $userRoles[$userId] = @() }
                $userRoles[$userId] += $groupRoles[$groupId]
            }
            $group
        }
    )
    foreach ($userId in $userRoles.Keys) {
        if (@($userRoles[$userId] | Sort-Object -Unique -CaseSensitive).Count -gt 1) {
            throw "Conflicting mapped tier roles for user $userId; deployment would make JWT admission ambiguous."
        }
    }
    $application.appRoles = $roles
    [ordered]@{
        version = 1
        kind = 'entra-group-tiers-additive'
        capturedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        target = $Context.target
        sourceHashes = $SourceHashes
        desiredHash = Get-EntraTierValueHash @{definitions = $Definitions; bindings = $GroupBindings}
        before = [ordered]@{application = $application; servicePrincipal = $sp; assignments = $assignments; groups = $groups}
        changes = [ordered]@{rolesToAdd = @($addRoles.ToArray() | Sort-Object { $_.id }); assignmentsToAdd = $addAssignments}
        expectedRoles = @($expectedRoles.ToArray() | Sort-Object { $_.id })
        distinctMappedUsers = $userRoles.Count
    }
}

function Invoke-EntraGroupTierDeployment {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        $Context, $Definitions, $GroupBindings, $SourceHashes,
        [string]$PlanPath, [string]$ApprovedPlanSha256, [string]$ReceiptDirectory,
        [switch]$ConfirmExclusiveDirectoryChangeWindow
    )
    $planBytes = [IO.File]::ReadAllBytes((Get-Item -LiteralPath $PlanPath -ErrorAction Stop).FullName)
    if ($ApprovedPlanSha256 -notmatch '\A[0-9a-fA-F]{64}\z' -or
        (Get-ManualPolicySha256 $planBytes) -ine $ApprovedPlanSha256) {
        throw 'The plan file is not the explicitly approved SHA256 version.'
    }
    $plan = [Text.Encoding]::UTF8.GetString($planBytes) | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
    $captured = [DateTimeOffset]$plan.capturedUtc
    if ($plan.version -ne 1 -or $plan.kind -cne 'entra-group-tiers-additive' -or
        (Get-EntraTierValueHash $plan.target) -cne (Get-EntraTierValueHash $Context.target) -or
        (Get-EntraTierValueHash $plan.sourceHashes) -cne (Get-EntraTierValueHash $SourceHashes) -or
        $captured -gt [DateTimeOffset]::UtcNow -or $captured -lt [DateTimeOffset]::UtcNow.AddMinutes(-30)) {
        throw 'Plan target/source changed or the 30-minute approval window expired; create a fresh plan.'
    }
    $fresh = New-EntraGroupTierPlan $Context $Definitions $GroupBindings $SourceHashes
    foreach ($field in @('desiredHash','before','changes','expectedRoles')) {
        if ((Get-EntraTierValueHash $fresh[$field]) -cne (Get-EntraTierValueHash $plan[$field])) {
            throw "Directory or desired-state drift in $field; no write was sent. Create and approve a fresh plan."
        }
    }
    if (-not $ConfirmExclusiveDirectoryChangeWindow) {
        throw 'Confirm an exclusive directory-change window: Graph appRoles PATCH replaces the collection and cannot provide an atomic merge.'
    }
    if (-not $PSCmdlet.ShouldProcess($Context.target.applicationId, 'Apply the hash-approved additive app-role/group-assignment plan')) {
        return @{status = 'NotApplied'; rolesToAdd = $plan.changes.rolesToAdd.Count; assignmentsToAdd = $plan.changes.assignmentsToAdd.Count}
    }
    if ([string]::IsNullOrWhiteSpace($ReceiptDirectory)) { throw 'A new persistent receipt directory is required.' }
    $null = New-Item -ItemType Directory -Path $ReceiptDirectory -ErrorAction Stop
    Save-ManualPolicyJson (Join-Path $ReceiptDirectory 'before.json') $fresh.before
    $approvedCopy = [IO.File]::Open((Join-Path $ReceiptDirectory 'approved-plan.json'), [IO.FileMode]::CreateNew)
    try { $approvedCopy.Write($planBytes) } finally { $approvedCopy.Dispose() }
    $completed = $false
    $writes = 0
    try {
        if ($plan.changes.rolesToAdd.Count) {
            $path = "/applications/$($plan.before.application.id)"
            $latest = Invoke-EntraTierGraph $Context -Path (
                $path + '?' + '$select=id,appId,displayName,appRoles,api,identifierUris,optionalClaims,groupMembershipClaims,requiredResourceAccess')
            $latest.appRoles = @($latest.appRoles | ForEach-Object { ConvertTo-EntraTierRole $_ } | Sort-Object { $_.id })
            if ((Get-EntraTierValueHash $latest) -cne (Get-EntraTierValueHash $plan.before.application)) {
                throw 'Application changed immediately before PATCH; no role write was sent.'
            }
            Save-ManualPolicyJson (Join-Path $ReceiptDirectory 'roles.attempt.json') @{
                method = 'PATCH'; path = $path; approvedPlanSha256 = $ApprovedPlanSha256
                body = @{appRoles = $plan.expectedRoles}; attemptedUtc = [DateTimeOffset]::UtcNow.ToString('o')
            }
            $null = Invoke-EntraTierGraph $Context -Method PATCH -Path $path -Body @{appRoles = $plan.expectedRoles}
            $writes++
            Save-ManualPolicyJson (Join-Path $ReceiptDirectory 'roles.accepted.json') @{acceptedUtc = [DateTimeOffset]::UtcNow.ToString('o')}
        }
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            $sp = Invoke-EntraTierGraph $Context -Path ("/servicePrincipals/$($plan.before.servicePrincipal.id)?" + '$select=id,appRoles')
            $spRoles = @($sp.appRoles | ForEach-Object { ConvertTo-EntraTierRole $_ } | Sort-Object { $_.id })
            if ((Get-EntraTierValueHash $spRoles) -ceq (Get-EntraTierValueHash $plan.expectedRoles)) { break }
            if ($attempt -eq 29) { throw 'Application roles have not propagated to the service principal; stop and replan, do not retry writes.' }
            Start-Sleep -Seconds 2
        }
        for ($index = 0; $index -lt $plan.changes.assignmentsToAdd.Count; $index++) {
            $body = $plan.changes.assignmentsToAdd[$index]
            $name = 'assignment-' + $index.ToString('D2')
            $path = "/servicePrincipals/$($plan.before.servicePrincipal.id)/appRoleAssignedTo"
            Save-ManualPolicyJson (Join-Path $ReceiptDirectory ($name + '.attempt.json')) @{
                method = 'POST'; path = $path; body = $body; approvedPlanSha256 = $ApprovedPlanSha256
                attemptedUtc = [DateTimeOffset]::UtcNow.ToString('o')
            }
            $assignment = Invoke-EntraTierGraph $Context -Method POST -Path $path -Body $body
            $writes++
            Save-ManualPolicyJson (Join-Path $ReceiptDirectory ($name + '.accepted.json')) $assignment
            if ([string]::IsNullOrWhiteSpace($assignment.id) -or $assignment.principalId -ine $body.principalId -or
                $assignment.resourceId -ine $body.resourceId -or $assignment.appRoleId -ine $body.appRoleId) {
                throw 'Graph accepted an assignment but returned unexpected metadata; inspect receipts before replanning.'
            }
        }
        $after = New-EntraGroupTierPlan $Context $Definitions $GroupBindings $SourceHashes
        Save-ManualPolicyJson (Join-Path $ReceiptDirectory 'after.json') $after.before
        $beforeMetadata = @{} + $plan.before.application
        $afterMetadata = @{} + $after.before.application
        $beforeMetadata.Remove('appRoles')
        $afterMetadata.Remove('appRoles')
        $beforeSp = @{} + $plan.before.servicePrincipal
        $afterSp = @{} + $after.before.servicePrincipal
        $beforeSp.Remove('appRoles')
        $afterSp.Remove('appRoles')
        if ($after.changes.rolesToAdd.Count -or $after.changes.assignmentsToAdd.Count -or
            (Get-EntraTierValueHash $beforeMetadata) -cne (Get-EntraTierValueHash $afterMetadata) -or
            (Get-EntraTierValueHash $beforeSp) -cne (Get-EntraTierValueHash $afterSp) -or
            (Get-EntraTierValueHash $plan.before.groups) -cne (Get-EntraTierValueHash $after.before.groups) -or
            (Get-EntraTierValueHash $plan.expectedRoles) -cne (Get-EntraTierValueHash $after.before.application.appRoles)) {
            throw 'Directory readback failed role, cohort or application-setting preservation checks.'
        }
        $expectedAssignments = @(
            foreach ($item in @($plan.before.assignments) + @($plan.changes.assignmentsToAdd)) {
                "$($item.principalId)|$($item.resourceId)|$($item.appRoleId)"
            }
        ) | Sort-Object
        $actualAssignments = @($after.before.assignments | ForEach-Object { "$($_.principalId)|$($_.resourceId)|$($_.appRoleId)" } | Sort-Object)
        if (($expectedAssignments -join ',') -cne ($actualAssignments -join ',')) {
            throw 'Directory readback did not preserve the complete existing/new assignment set.'
        }
        foreach ($existing in $plan.before.assignments) {
            $retained = @($after.before.assignments | Where-Object id -CEQ $existing.id)
            if ($retained.Count -ne 1 -or (Get-EntraTierValueHash $retained[0]) -cne (Get-EntraTierValueHash $existing)) {
                throw 'An existing assignment changed during deployment.'
            }
        }
        $completed = $true
        @{status = 'Verified'; rolesAdded = $plan.changes.rolesToAdd.Count; assignmentsAdded = $plan.changes.assignmentsToAdd.Count; writes = $writes}
    } finally {
        Save-ManualPolicyJson (Join-Path $ReceiptDirectory 'completion.json') @{
            completed = $completed; writesAccepted = $writes; approvedPlanSha256 = $ApprovedPlanSha256
            finishedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        }
    }
}
