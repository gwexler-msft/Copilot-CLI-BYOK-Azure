#requires -Version 7.4
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'entra-group-tiers.ps1')
. (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1')
. (Join-Path $PSScriptRoot 'apim-group-quota-responses.ps1')

function Get-ApimHeadcountInputs {
    param([string]$CatalogPath, [string]$SettingsPath, [string]$SizingPath, [string]$GroupBindingsPath)
    $paths = [ordered]@{}
    foreach ($entry in @(
        @{name='catalog';path=$CatalogPath}, @{name='settings';path=$SettingsPath},
        @{name='sizing';path=$SizingPath}, @{name='bindings';path=$GroupBindingsPath}
    )) {
        $paths[$entry.name] = (Resolve-Path -LiteralPath $entry.path -ErrorAction Stop).ProviderPath
    }
    if (@($paths.Values | Sort-Object -Unique).Count -ne 4) { throw 'Headcount inputs must be four distinct source files.' }
    $catalog = Read-ApimTierJson $paths.catalog Array
    $settings = Read-ApimTierJson $paths.settings
    $sizing = Read-ApimTierJson $paths.sizing
    $bindings = Read-ApimTierJson $paths.bindings
    $groups = @(Get-ApimTierMonthlyPools $catalog)
    if (-not $groups.Count -or @($catalog.name | Sort-Object -Unique).Count -ne $catalog.Count -or
        $settings.version -ne 1 -or $settings.groups -isnot [array] -or
        @($settings.Keys | Where-Object { $_ -cnotin @('version','groups') }).Count -or
        $bindings.version -ne 1 -or $bindings.bindings -isnot [array] -or $bindings.bindings.Count -ne $groups.Count -or
        $sizing.schemaVersion -ne 1 -or
        ($sizing.calculation.conservativeTokensPerDeveloper -isnot [int] -and $sizing.calculation.conservativeTokensPerDeveloper -isnot [long]) -or
        $sizing.calculation.conservativeTokensPerDeveloper -lt 1 -or
        $sizing.calculation.conservativeTokensPerDeveloper -gt [int]::MaxValue -or
        $sizing.calculation.baselineGroupTokenQuota -ne
            [long]$sizing.assumptions.baselineDevelopers * $sizing.calculation.conservativeTokensPerDeveloper) {
        throw 'Headcount inputs require a complete monthly-pool catalog, versioned settings/bindings and a valid conservative sizing reference.'
    }
    foreach ($field in @('tenantId','applicationId')) {
        $id = [guid]::Empty
        if (-not [guid]::TryParse($bindings[$field], [ref]$id) -or $id -eq [guid]::Empty) {
            throw "Authoritative group bindings require a nonempty $field GUID."
        }
    }
    $bindingMap = @{}
    $groupNameMap = @{}
    $groupIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($group in $groups) {
        $legacy = $group.name -cin @('byok-standard','byok-power')
        if ($group.displayName -isnot [string] -or [string]::IsNullOrWhiteSpace($group.displayName) -or
            (-not $legacy -and
             ($group.name -cnotmatch '\Abyok-group-[a-z0-9]+(?:-[a-z0-9]+)*-(std|pw)\z' -or
              $group.displayName.ToLowerInvariant() -cne $group.name))) {
            throw 'Headcount sizing requires canonical named STD/PW pools or explicitly bound legacy Standard/Power pools.'
        }
        foreach ($field in @('callsPerMinute','tokensPerMinute','monthlyCallQuota','monthlyGroupTokenQuota')) {
            if (($group[$field] -isnot [int] -and $group[$field] -isnot [long]) -or
                $group[$field] -lt 1 -or $group[$field] -gt [int]::MaxValue) {
                throw "The catalog requires a positive supported $field for $($group.name)."
            }
        }
        $matches = @($bindings.bindings | Where-Object { $_.tier -ceq $group.name })
        $id = [guid]::Empty
        if ($matches.Count -ne 1 -or -not [guid]::TryParse($matches[0].groupId, [ref]$id) -or
            $id -eq [guid]::Empty -or -not $groupIds.Add($id.ToString())) {
            throw 'Every monthly pool requires one distinct authoritative group GUID.'
        }
        $binding = $matches[0]
        $groupName = if ($binding.Contains('groupName')) { $binding.groupName } elseif (-not $legacy) { $group.displayName }
        if ($groupName -isnot [string] -or [string]::IsNullOrWhiteSpace($groupName) -or
            $groupName.Length -gt 256 -or $groupName -cne $groupName.Trim() -or $groupName -match '[\x00-\x1f]' -or
            (-not $legacy -and $groupName -cne $group.displayName)) {
            throw 'Legacy pools require an explicit authoritative groupName binding; named pools must retain their exact catalog group name.'
        }
        $bindingMap[$group.name] = $id.ToString()
        $groupNameMap[$group.name] = $groupName
    }
    $settingsMap = @{}
    foreach ($setting in $settings.groups) {
        if ($setting -isnot [Collections.IDictionary] -or $setting.tier -cnotin @($groups.name) -or
            $settingsMap.ContainsKey($setting.tier) -or $setting.mode -cnotin @('Headcount','Fixed') -or
            @($setting.Keys | Where-Object { $_ -cnotin @('tier','mode','tokensPerUser','lastManagedQuota') }).Count) {
            throw 'Headcount settings require unique known tiers, Headcount/Fixed mode and supported fields.'
        }
        foreach ($field in @('tokensPerUser','lastManagedQuota')) {
            if ($setting.Contains($field) -and
                (($setting[$field] -isnot [int] -and $setting[$field] -isnot [long]) -or
                 $setting[$field] -lt 1 -or $setting[$field] -gt [int]::MaxValue)) {
                throw "Headcount setting $field must be a positive supported integer."
            }
        }
        if ($setting.mode -ceq 'Headcount' -and -not $setting.Contains('lastManagedQuota')) {
            throw 'A managed headcount entry must retain its lastManagedQuota to protect later manual edits.'
        }
        $settingsMap[$setting.tier] = $setting
    }
    $root = Split-Path -Parent $PSScriptRoot
    $sourcePaths = @($paths.Values) + @(
        (Join-Path $PSScriptRoot 'apim-group-headcount.ps1'),
        (Join-Path $PSScriptRoot 'sync-apim-group-headcount.ps1'),
        (Join-Path $PSScriptRoot 'entra-group-tiers.ps1'),
        (Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1'),
        (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1'),
        (Join-Path $PSScriptRoot 'apim-group-quota-responses.ps1'),
        (Join-Path $root 'infra\modules\apim-token-quotas.bicep'))
    [ordered]@{
        paths=$paths; catalog=$catalog; groups=$groups; settings=$settings; settingsMap=$settingsMap
        sizing=$sizing; bindings=$bindings; bindingMap=$bindingMap; groupNameMap=$groupNameMap
        sourceHashes=@($sourcePaths | ForEach-Object {
            [ordered]@{path=$_;sha256=(Get-FileHash -LiteralPath $_ -Algorithm SHA256 -ErrorAction Stop).Hash}
        })
    }
}

function Get-ApimHeadcountSnapshot {
    param($Context, $Inputs)
    if ($Inputs.bindings.tenantId -ine $Context.target.tenantId -or
        $Inputs.bindings.applicationId -ine $Context.target.applicationId) {
        throw 'Headcount bindings do not match the explicit directory target.'
    }
    $users = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $rows = @(
        foreach ($group in $Inputs.groups) {
            $membership = Get-EntraTierGroupMembership $Context $Inputs.bindingMap[$group.name] $Inputs.groupNameMap[$group.name] -Authoritative
            $ids = @(
                foreach ($value in $membership.transitiveUserIds) {
                    $id = [guid]::Empty
                    if (-not [guid]::TryParse($value, [ref]$id) -or $id -eq [guid]::Empty -or -not $users.Add($id.ToString())) {
                        throw 'A user has an invalid ID, duplicate membership or conflicting monthly-pool assignments; resolve membership before sizing.'
                    }
                    $id.ToString()
                }
            )
            $ids = @($ids | Sort-Object -CaseSensitive)
            [ordered]@{
                tier=$group.name; groupName=$Inputs.groupNameMap[$group.name]; groupId=$Inputs.bindingMap[$group.name]
                userCount=@($ids).Count; excludedNonUserCount=$membership.directMembers.Count-@($ids).Count
                membershipHash=(Get-EntraTierValueHash @($ids))
            }
        }
    )
    [ordered]@{
        capturedUtc=[DateTimeOffset]::UtcNow.ToString('o')
        basis='Distinct direct user objects; includes guest/disabled users; excludes devices/service principals; nested/conflicting groups rejected'
        groups=$rows; distinctUsers=$users.Count; membershipHash=(Get-EntraTierValueHash $rows)
    }
}

function New-ApimHeadcountProposal {
    param($Inputs, $Snapshot)
    if ($Snapshot.groups -isnot [array] -or
        (($Snapshot.groups.tier | Sort-Object -CaseSensitive) -join ',') -cne
        (($Inputs.groups.name | Sort-Object -CaseSensitive) -join ',')) {
        throw 'The headcount snapshot must cover every configured monthly pool exactly once.'
    }
    $catalog = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Inputs.catalog -Depth 100) -AsHashtable -Depth 100 -NoEnumerate
    $rows = [Collections.Generic.List[object]]::new()
    $settings = [Collections.Generic.List[object]]::new()
    foreach ($group in $Inputs.groups) {
        $cohort = @($Snapshot.groups | Where-Object { $_.tier -ceq $group.name })[0]
        if (($cohort.userCount -isnot [int] -and $cohort.userCount -isnot [long]) -or $cohort.userCount -lt 0 -or $cohort.userCount -gt [int]::MaxValue) {
            throw 'Membership counts must be nonnegative supported integers.'
        }
        $setting = $Inputs.settingsMap[$group.name]
        $rate = if ($null -ne $setting -and $setting.Contains('tokensPerUser')) { $setting.tokensPerUser } else { $Inputs.sizing.calculation.conservativeTokensPerDeveloper }
        $mode = if ($null -ne $setting) { $setting.mode } elseif ($group.monthlyGroupTokenQuota -eq $Inputs.sizing.calculation.baselineGroupTokenQuota) { 'Headcount' } else { 'Fixed' }
        $status = 'Unchanged'
        if ($mode -ceq 'Headcount' -and $null -ne $setting -and $group.monthlyGroupTokenQuota -ne $setting.lastManagedQuota) {
            $mode = 'Fixed'
            $status = 'ManualOverridePreserved'
        }
        $quota = [long]$group.monthlyGroupTokenQuota
        $calculated = [long]$cohort.userCount * [long]$rate
        if ($mode -ceq 'Fixed') {
            if ($status -ceq 'Unchanged') { $status = 'FixedQuotaPreserved' }
        } elseif ($cohort.userCount -eq 0) {
            $status = 'EmptyGroupQuotaPreserved'
        } elseif ($calculated -gt [int]::MaxValue) {
            $status = 'BlockedQuotaOverflow'
        } else {
            $quota = $calculated
            if ($quota -ne $group.monthlyGroupTokenQuota) { $status = if ($quota -gt $group.monthlyGroupTokenQuota) { 'Increase' } else { 'Decrease' } }
        }
        $next = [ordered]@{tier=$group.name;mode=$mode;lastManagedQuota=$quota}
        if ($null -ne $setting -and $setting.Contains('tokensPerUser')) { $next.tokensPerUser = $rate }
        $settings.Add($next)
        @($catalog | Where-Object { $_.name -ceq $group.name })[0].monthlyGroupTokenQuota = $quota
        $rows.Add([ordered]@{
            tier=$group.name;groupName=$cohort.groupName;userCount=$cohort.userCount
            excludedNonUserCount=$cohort.excludedNonUserCount;sizingMode=$mode;tokensPerUser=$rate
            currentQuota=[long]$group.monthlyGroupTokenQuota;proposedQuota=$quota;calculatedQuota=$calculated;status=$status
        })
    }
    [ordered]@{
        catalog=$catalog;settings=[ordered]@{version=1;groups=@($settings.ToArray())};groups=@($rows.ToArray())
        summary=[ordered]@{
            namedGroups=$rows.Count;distinctUsers=$Snapshot.distinctUsers
            changedGroups=@($rows | Where-Object { $_.currentQuota -ne $_.proposedQuota }).Count
            increases=@($rows | Where-Object status -CEQ Increase).Count;decreases=@($rows | Where-Object status -CEQ Decrease).Count
            emptyGroups=@($rows | Where-Object userCount -EQ 0).Count
            fixedGroups=@($rows | Where-Object sizingMode -CEQ Fixed).Count
            blockedGroups=@($rows | Where-Object status -CEQ BlockedQuotaOverflow).Count
        }
    }
}

function Assert-ApimHeadcountQuotaOnlyChange {
    param([string]$Before, [string]$After, [ValidateSet('policies','fragment')][string]$RootName, [int]$MonthlyCount, [object[]]$Changes)
    $original = Read-ManualPolicyXmlDocument $Before $RootName
    $candidate = Read-ManualPolicyXmlDocument $After $RootName
    foreach ($document in @($original,$candidate)) {
        if ($document.SelectNodes('//llm-token-limit[@token-quota-period="Monthly"]').Count -ne $MonthlyCount -or
            $document.SelectNodes('//llm-token-limit[starts-with(@id,"byok-group-monthly-")]').Count -ne $MonthlyCount) {
            throw 'Quota-only review requires complete owned monthly limiter coverage.'
        }
    }
    $restored = 0
    foreach ($change in $Changes) {
        if (($change.tier -cnotin @('byok-standard','byok-power') -and
             $change.tier -cnotmatch '\Abyok-group-[a-z0-9]+(?:-[a-z0-9]+)*-(std|pw)\z') -or
            $change.currentQuota -lt 1 -or $change.proposedQuota -lt 1 -or $change.proposedQuota -gt [int]::MaxValue -or
            $change.currentQuota -eq $change.proposedQuota) { throw 'Invalid monthly-pool quota delta.' }
        $xpath = '//llm-token-limit[@id="byok-group-monthly-' + $change.tier + '"]'
        $old = @($original.SelectNodes($xpath))
        $new = @($candidate.SelectNodes($xpath))
        if ($old.Count -ne 1 -or $new.Count -ne 1 -or
            $old[0].GetAttribute('token-quota') -cne [string]$change.currentQuota -or
            $new[0].GetAttribute('token-quota') -cne [string]$change.proposedQuota) {
            throw 'The reviewed group quota delta does not match the exact old/new limiter.'
        }
        $oldMetadata = $old[0].SelectSingleNode('preceding-sibling::set-variable[@name="byokGroupMonthlyTokenQuota"][1]')
        $newMetadata = $new[0].SelectSingleNode('preceding-sibling::set-variable[@name="byokGroupMonthlyTokenQuota"][1]')
        if ($null -eq $oldMetadata -or $null -eq $newMetadata -or
            $oldMetadata.GetAttribute('value') -cne ('@(' + $change.currentQuota + ')') -or
            $newMetadata.GetAttribute('value') -cne ('@(' + $change.proposedQuota + ')')) {
            throw 'Quota response metadata must match each reviewed limiter amount.'
        }
        $new[0].SetAttribute('token-quota', [string]$change.currentQuota)
        $newMetadata.SetAttribute('value', '@(' + $change.currentQuota + ')')
        $restored++
    }
    if (-not $restored) { throw 'An unchanged policy must not be included in a quota-write package.' }
    Assert-ManualPolicyXmlContent $candidate.OuterXml $original.OuterXml $RootName
}

function Save-ApimHeadcountBytes {
    param([string]$Path, [byte[]]$Bytes)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write($Bytes) } finally { $stream.Dispose() }
}

function Get-ApimHeadcountFileReference {
    param([string]$Path)
    [ordered]@{path=[IO.Path]::GetFullPath($Path);sha256=(Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash}
}

function Assert-ApimHeadcountFiles {
    param([object[]]$Files)
    foreach ($file in $Files) {
        if ((Get-FileHash -LiteralPath $file.path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $file.sha256) {
            throw "A headcount review input or artifact changed: $($file.path). Prepare and approve a new package."
        }
    }
}

function New-ApimHeadcountPackage {
    param(
        $Inputs, $Snapshot, $GraphTarget, [string]$Directory,
        [ValidateSet('CatalogOnly','ExistingPolicies')][string]$Scope,
        [string]$CallerParametersPath, $ArmContext, [string]$BicepExecutable = 'bicep'
    )
    if (-not [IO.Path]::IsPathFullyQualified($Directory) -or (Test-Path -LiteralPath $Directory)) {
        throw 'Choose a new absolute private package directory; existing evidence is never overwritten.'
    }
    $root = Split-Path -Parent $PSScriptRoot
    if ($Directory.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        git -C $root --no-pager check-ignore --quiet --no-index -- (Join-Path $Directory 'review.json')
        if ($LASTEXITCODE -ne 0) { throw 'Headcount packages inside the checkout must be Git-ignored.' }
    }
    $null = New-Item -ItemType Directory -Path $Directory -ErrorAction Stop
    $proposal = New-ApimHeadcountProposal $Inputs $Snapshot
    $files = [Collections.Generic.List[object]]::new()
    $updates = @(
        foreach ($name in @('catalog','settings')) {
            $path = Join-Path $Directory ($name + '.proposed.json')
            Save-ManualPolicyJson $path $proposal[$name]
            $reference = Get-ApimHeadcountFileReference $path
            $files.Add($reference)
            [ordered]@{
                name=$name;path=$Inputs.paths[$name];before=(Get-ApimHeadcountFileReference $Inputs.paths[$name])
                forward=$reference;changed=($reference.sha256 -cne (Get-FileHash -LiteralPath $Inputs.paths[$name] -Algorithm SHA256).Hash)
            }
        }
    )
    $csv = @($proposal.groups | ForEach-Object { [pscustomobject]$_ } |
        Select-Object groupName,userCount,excludedNonUserCount,sizingMode,tokensPerUser,currentQuota,proposedQuota,status |
        ConvertTo-Csv -NoTypeInformation)
    $csvPath = Join-Path $Directory 'group-headcount.csv'
    Save-ApimHeadcountBytes $csvPath ([Text.UTF8Encoding]::new($false).GetBytes(($csv -join "`n") + "`n"))
    $files.Add((Get-ApimHeadcountFileReference $csvPath))
    $sourceHashes = [Collections.Generic.List[object]]::new()
    foreach ($source in $Inputs.sourceHashes) { $sourceHashes.Add($source) }
    $policies = [Collections.Generic.List[object]]::new()
    $service = $null
    $callerReference = $null
    $baselineCallerReference = $null
    if ($Scope -ceq 'ExistingPolicies') {
        if ($null -eq $ArmContext -or [string]::IsNullOrWhiteSpace($CallerParametersPath)) {
            throw 'Existing-policy synchronization requires the exact APIM context and compiled caller parameters.'
        }
        $service = $ArmContext.target
        $baselineCallerReference = Get-ApimHeadcountFileReference $CallerParametersPath
        $expected = Get-ApimTierExpectedPolicies $Inputs.paths.catalog $CallerParametersPath $BicepExecutable
        if ($expected.caller.apimName -cne $service.apimName -or -not $expected.caller.monthlyGroupQuotasEnabled) {
            throw 'Caller parameters must target this service with group monthly enforcement already enabled.'
        }
        foreach ($source in $expected.sourceHashes) { $sourceHashes.Add($source) }
        $audit = Invoke-ApimTierConsistencyAudit $ArmContext $expected
        $auditPath = Join-Path $Directory 'consistency.before.json'
        $null = Save-ApimTierConsistencyReport $audit $auditPath
        $files.Add((Get-ApimHeadcountFileReference $auditPath))
        if ($audit.summary.driftCount -ne 0) { throw 'Live source drift blocks headcount sizing; review consistency.before.json without adopting or repairing live state.' }
        $caller = Read-ApimTierJson $CallerParametersPath
        foreach ($tier in $caller.parameters.tierCatalog.value) {
            $source = @($proposal.catalog | Where-Object { $_.name -ceq $tier.name })[0]
            $tier.monthlyGroupTokenQuota = $source.monthlyGroupTokenQuota
        }
        $callerPath = Join-Path $Directory 'caller.proposed.parameters.json'
        Save-ManualPolicyJson $callerPath $caller
        $callerReference = Get-ApimHeadcountFileReference $callerPath
        $files.Add($callerReference)
        $candidate = Get-ApimTierExpectedPolicies $updates[0].forward.path $callerPath $BicepExecutable
        if ($candidate.sourceFindings.Count -or [Text.Encoding]::UTF8.GetByteCount($candidate.callerPolicy) -gt 131072) {
            throw 'The proposed native/JWT source projection is inconsistent or exceeds the reviewed fragment size budget.'
        }
        $changes = @($proposal.groups | Where-Object { $_.currentQuota -ne $_.proposedQuota })
        $targets = @(
            foreach ($change in $changes) {
                $render = @($candidate.nativePolicies | Where-Object { $_.name -ceq $change.tier })[0]
                @{kind='Product';name=$change.tier;xml=$render.policy;changes=@($change);monthlyCount=1}
            }
            if ($changes.Count) {
                @{kind='Caller';name=$candidate.caller.resourcePrefix+'byok-apply-caller-limits';xml=$candidate.callerPolicy;changes=$changes;monthlyCount=$Inputs.groups.Count}
            }
        )
        foreach ($entry in $targets) {
            $target = New-ApimGroupQuotaResponseTarget $service $entry.kind $entry.name
            $context = @{target=$target;client=$ArmContext.client}
            $before = Read-ManualPolicyVersion $context $target.resource -EncodedXml
            if ($before.status -ne 200 -or $before.body.id -ine $target.resourceId) { throw 'Every selected policy must already exist at its exact resource ID.' }
            Assert-ApimHeadcountQuotaOnlyChange $before.body.properties.value $entry.xml $target.rootName $entry.monthlyCount $entry.changes
            $prefix = $entry.kind.ToLowerInvariant() + '-' + $entry.name
            $beforePath = Join-Path $Directory ($prefix + '.before.json')
            $forwardPath = Join-Path $Directory ($prefix + '.forward.json')
            $rollbackPath = Join-Path $Directory ($prefix + '.rollback.json')
            Save-ManualPolicyJson $beforePath $before
            $forward = [ordered]@{format='xml';value=$entry.xml}
            $rollback = [ordered]@{format='xml';value=$before.body.properties.value}
            if ($target.resource -ceq 'Fragment' -and $before.body.properties.Contains('description')) {
                $forward.description = $before.body.properties.description
                $rollback.description = $before.body.properties.description
            }
            Save-ManualPolicyJson $forwardPath @{properties=$forward}
            Save-ManualPolicyJson $rollbackPath @{properties=$rollback}
            $record = [ordered]@{
                target=$target;monthlyCount=$entry.monthlyCount;changes=$entry.changes;baselineETag=$before.etag
                before=(Get-ApimHeadcountFileReference $beforePath);forward=(Get-ApimHeadcountFileReference $forwardPath)
                rollback=(Get-ApimHeadcountFileReference $rollbackPath)
            }
            foreach ($name in @('before','forward','rollback')) { $files.Add($record[$name]) }
            $policies.Add($record)
        }
        foreach ($entry in $policies) {
            $context = @{target=$entry.target;client=$ArmContext.client}
            Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context $entry.target.resource -EncodedXml) (Read-ApimTierJson $entry.before.path)
        }
    }
    Assert-ApimHeadcountFiles @($sourceHashes.ToArray())
    $manifest = [ordered]@{
        version=1;kind='apim-group-headcount-review'
        status=$(if ($proposal.summary.blockedGroups) { 'Blocked' } else { 'PreparedNotApplied' })
        preparedUtc=[DateTimeOffset]::UtcNow.ToString('o');scope=$Scope;graphTarget=$GraphTarget;serviceTarget=$service
        inputs=$Inputs.paths;sourceHashes=@($sourceHashes.ToArray());files=@($files.ToArray())
        membership=$Snapshot;groups=$proposal.groups;summary=$proposal.summary
        proposalHash=(Get-EntraTierValueHash $proposal);sourceUpdates=$updates;policies=@($policies.ToArray())
        callerParameters=$callerReference;baselineCallerParameters=$baselineCallerReference
        approvalRequired='Approve this exact review SHA256. Apply rechecks sources, membership and existing-policy ETags. Decreases require explicit acknowledgement.'
        limits='Snapshot sizing only; no scheduler, offboarding, key rotation, directory writes, price refresh or hard-dollar enforcement.'
    }
    $reviewPath = Join-Path $Directory 'review.json'
    Save-ManualPolicyJson $reviewPath $manifest
    [ordered]@{
        status=$manifest.status;summary=$proposal.summary;groups=$proposal.groups
        reviewPath=$reviewPath;reviewSha256=(Get-FileHash -LiteralPath $reviewPath -Algorithm SHA256).Hash
        azureWrites=0;directoryWrites=0;modelRequests=0
    }
}

function Invoke-ApimHeadcountPackage {
    param(
        [string]$Directory, [string]$ApprovedReviewSha256, $GraphContext, $ArmContext,
        [switch]$ConfirmExclusiveSourceChangeWindow, [switch]$ApproveDecreases, [string]$BicepExecutable='bicep'
    )
    $path = Join-Path $Directory 'review.json'
    if ($ApprovedReviewSha256 -cnotmatch '\A[0-9A-Fa-f]{64}\z' -or
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $ApprovedReviewSha256) {
        throw 'The headcount review is not the explicitly approved SHA256.'
    }
    $review = Read-ApimTierJson $path
    $prepared = [DateTimeOffset]::MinValue
    if ($review.version -ne 1 -or $review.kind -cne 'apim-group-headcount-review' -or $review.status -cne 'PreparedNotApplied' -or
        $review.scope -cnotin @('CatalogOnly','ExistingPolicies') -or
        -not [DateTimeOffset]::TryParse($review.preparedUtc, [ref]$prepared) -or
        $prepared -gt [DateTimeOffset]::UtcNow -or $prepared -lt [DateTimeOffset]::UtcNow.AddMinutes(-30)) {
        throw 'The headcount review is blocked, unsupported or older than 30 minutes; prepare a new review.'
    }
    if (-not $ConfirmExclusiveSourceChangeWindow) { throw 'Confirm an exclusive source-change window before applying reviewed catalog/settings updates.' }
    if ($review.summary.decreases -gt 0 -and -not $ApproveDecreases) {
        throw 'Explicitly approve decreases: a smaller active monthly pool can block requests immediately; no counter reset is promised.'
    }
    if ((Get-EntraTierValueHash $GraphContext.target) -cne (Get-EntraTierValueHash $review.graphTarget) -or
        ($review.scope -ceq 'ExistingPolicies' -and
         ($null -eq $ArmContext -or (Get-EntraTierValueHash $ArmContext.target) -cne (Get-EntraTierValueHash $review.serviceTarget)))) {
        throw 'The live directory/APIM context differs from the approved target.'
    }
    Assert-ApimHeadcountFiles @($review.sourceHashes)
    Assert-ApimHeadcountFiles @($review.files)
    $inputs = Get-ApimHeadcountInputs $review.inputs.catalog $review.inputs.settings $review.inputs.sizing $review.inputs.bindings
    $snapshot = Get-ApimHeadcountSnapshot $GraphContext $inputs
    $proposal = New-ApimHeadcountProposal $inputs $snapshot
    if ($snapshot.membershipHash -cne $review.membership.membershipHash -or (Get-EntraTierValueHash $proposal) -cne $review.proposalHash) {
        throw 'Membership or sizing changed since review; prepare and approve a fresh proposal.'
    }
    if ($review.sourceUpdates -isnot [array] -or ($review.sourceUpdates.name -join ',') -cne 'catalog,settings') {
        throw 'A headcount package must update only its reviewed catalog and sizing settings.'
    }
    foreach ($update in $review.sourceUpdates) {
        $kind = if ($update.name -ceq 'catalog') { 'Array' } else { 'Object' }
        if ($update.path -cne $inputs.paths[$update.name] -or $update.before.path -cne $update.path -or
            $update.changed -ne ($update.forward.sha256 -cne $update.before.sha256) -or
            (Get-EntraTierValueHash (Read-ApimTierJson $update.forward.path $kind)) -cne (Get-EntraTierValueHash $proposal[$update.name])) {
            throw 'Proposed source files differ from the freshly recomputed catalog/settings; no write was sent.'
        }
    }
    $changes = @($proposal.groups | Where-Object { $_.currentQuota -ne $_.proposedQuota })
    $expectedPolicyCount = if ($review.scope -ceq 'ExistingPolicies' -and $changes.Count) { $changes.Count + 1 } else { 0 }
    if ($review.policies.Count -ne $expectedPolicyCount -or
        @($review.policies.target.resourceId | Sort-Object -Unique).Count -ne $review.policies.Count) {
        throw 'Policy coverage differs from the exact changed-group native policies and one matching caller fragment.'
    }
    $baseline = $null
    if ($review.scope -ceq 'ExistingPolicies') {
        Assert-ApimHeadcountFiles @($review.baselineCallerParameters)
        $baseline = Get-ApimTierExpectedPolicies $review.inputs.catalog $review.baselineCallerParameters.path $BicepExecutable
        $audit = Invoke-ApimTierConsistencyAudit $ArmContext $baseline
        $preflightPath = Join-Path $Directory ('consistency.preflight-' + [guid]::NewGuid().ToString('N') + '.json')
        $null = Save-ApimTierConsistencyReport $audit $preflightPath
        if ($audit.summary.driftCount -ne 0) { throw 'Live source drift since review blocks apply; inspect the saved preflight report. No source or policy write occurred.' }
    }
    foreach ($entry in $review.policies) {
        $rebuilt = New-ApimGroupQuotaResponseTarget $review.serviceTarget $entry.target.kind $entry.target.name
        if ((Get-EntraTierValueHash $rebuilt) -cne (Get-EntraTierValueHash $entry.target)) { throw 'A policy target differs from the bounded quota-only scope.' }
        $expectedChanges = if ($rebuilt.kind -ceq 'Product') {
            @($changes | Where-Object { $_.tier -ceq $rebuilt.name })
        } elseif ($rebuilt.kind -ceq 'Caller' -and $rebuilt.name -ceq ($baseline.caller.resourcePrefix + 'byok-apply-caller-limits')) {
            $changes
        } else { throw 'Only an exact changed native product or the configured caller-limits fragment can be updated.' }
        $expectedMonthlyCount = if ($rebuilt.kind -ceq 'Product') { 1 } else { $inputs.groups.Count }
        if (-not @($expectedChanges).Count -or $entry.monthlyCount -ne $expectedMonthlyCount -or
            (Get-EntraTierValueHash @($entry.changes)) -cne (Get-EntraTierValueHash @($expectedChanges))) {
            throw 'Policy deltas do not match the freshly recomputed per-group source proposal.'
        }
        $context = @{target=$rebuilt;client=$ArmContext.client}
        $before = Read-ApimTierJson $entry.before.path
        $forward = Read-ApimTierJson $entry.forward.path
        Assert-ApimHeadcountQuotaOnlyChange $before.body.properties.value $forward.properties.value $rebuilt.rootName $entry.monthlyCount $entry.changes
        Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context $rebuilt.resource -EncodedXml) $before
    }
    Assert-ApimHeadcountFiles @($review.sourceHashes)
    $receiptDirectory = Join-Path $Directory 'apply'
    if (Test-Path -LiteralPath $receiptDirectory) { throw 'An apply attempt already exists; inspect receipts and live/source state instead of replaying it.' }
    $null = New-Item -ItemType Directory -Path $receiptDirectory -ErrorAction Stop
    Save-ManualPolicyJson (Join-Path $receiptDirectory 'attempt.json') @{
        approvedReviewSha256=$ApprovedReviewSha256;startedUtc=[DateTimeOffset]::UtcNow.ToString('o');summary=$review.summary
    }
    foreach ($update in $review.sourceUpdates) {
        $backup = Join-Path $receiptDirectory ($update.name + '.before.json')
        Save-ApimHeadcountBytes $backup ([IO.File]::ReadAllBytes($update.path))
    }
    foreach ($update in $review.sourceUpdates) {
        Assert-ApimHeadcountFiles @($update.before)
        if ($update.changed) {
            $stage = $update.path + '.' + [guid]::NewGuid().ToString('N') + '.headcount-stage'
            try {
                Save-ApimHeadcountBytes $stage ([IO.File]::ReadAllBytes($update.forward.path))
                [IO.File]::Move($stage, $update.path, $true)
            } finally {
                if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Force -ErrorAction Stop }
            }
        }
        if ((Get-FileHash -LiteralPath $update.path -Algorithm SHA256).Hash -cne $update.forward.sha256) {
            throw 'Source update readback failed; stop and inspect the preserved source backups and attempt receipt.'
        }
    }
    Save-ManualPolicyJson (Join-Path $receiptDirectory 'sources.verified.json') $review.sourceUpdates
    $verified = [Collections.Generic.List[object]]::new()
    foreach ($entry in $review.policies) {
        $context = @{target=$entry.target;client=$ArmContext.client}
        $before = Read-ApimTierJson $entry.before.path
        Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context $entry.target.resource -EncodedXml) $before
        $prefix = $entry.target.kind.ToLowerInvariant() + '-' + $entry.target.name
        $receiptPath = Join-Path $receiptDirectory ($prefix + '.write.json')
        $write = Write-ManualPolicyVersion $context $entry.target.resource $entry.forward.path $entry.forward.sha256 $entry.baselineETag $receiptPath -VerifyReadback
        $after = Read-ManualPolicyVersion $context $entry.target.resource -EncodedXml
        $forward = Read-ApimTierJson $entry.forward.path
        if ($after.body.id -ine $entry.target.resourceId -or $after.etag -cne $write.etag -or $after.etag -ceq $entry.baselineETag -or
            ($entry.target.resource -ceq 'Fragment' -and
             ($after.body.properties.description -cne $before.body.properties.description -or
              ($after.body.properties.Contains('provisioningState') -and $after.body.properties.provisioningState -cne 'Succeeded')))) {
            throw 'Policy readback returned an unexpected ID, ETag, fragment description or provisioning state; no write was retried.'
        }
        Assert-ManualPolicyXmlContent $after.body.properties.value $forward.properties.value $entry.target.rootName
        $record = [ordered]@{target=$entry.target;etag=$after.etag;verifiedUtc=[DateTimeOffset]::UtcNow.ToString('o');rollback=$entry.rollback}
        Save-ManualPolicyJson (Join-Path $receiptDirectory ($prefix + '.verified.json')) $record
        $verified.Add($record)
    }
    $consistency = $null
    if ($review.scope -ceq 'ExistingPolicies') {
        $expected = Get-ApimTierExpectedPolicies $review.inputs.catalog $review.callerParameters.path $BicepExecutable
        $audit = Invoke-ApimTierConsistencyAudit $ArmContext $expected
        $consistency = Save-ApimTierConsistencyReport $audit (Join-Path $receiptDirectory 'consistency.after.json')
        if ($audit.summary.driftCount -ne 0) { throw 'Post-sync native/JWT consistency failed; inspect the report and receipts without replaying writes.' }
    }
    $completion = [ordered]@{
        version=1;status=$(if ($review.scope -ceq 'ExistingPolicies') { 'SourcesAndExistingPoliciesVerified' } else { 'CatalogReadyForInitialDeployment' })
        completedUtc=[DateTimeOffset]::UtcNow.ToString('o');approvedReviewSha256=$ApprovedReviewSha256
        membershipCapturedUtc=$review.membership.capturedUtc;summary=$review.summary;policies=@($verified.ToArray());consistency=$consistency
        directoryWrites=0;modelRequests=0;subscriptionKeyReads=0;subscriptionWrites=0;productDefinitionWrites=0;apiPolicyWrites=0
        counterKeyChanges=0;runtimeAccountingProven=$false;scheduledChecksEnabled=$false
    }
    Save-ManualPolicyJson (Join-Path $receiptDirectory 'completion.json') $completion
    $completion
}
