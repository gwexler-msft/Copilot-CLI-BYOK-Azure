#requires -Version 7.4
<#
.SYNOPSIS
  Prepare, but never apply, a bounded monthly quota response and warning rollout.
.DESCRIPTION
  GETs existing encoded policies and exact ETags. Proves source-generated native
  and JWT changes add only trusted metadata, APIM output variables and handlers.
  Saves immutable forward/rollback requests. No inference, key or write mode.
#>
[CmdletBinding()]
param(
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName = 'AzureUSGovernment',
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$ApimName,
    [Parameter(Mandatory)][ValidateSet('copilot-byok-foundry','copilot-byok-aoai')][string[]]$ApiNames,
    [Parameter(Mandatory)][string]$CatalogPath,
    [Parameter(Mandatory)][string]$CallerParametersPath,
    [Parameter(Mandatory)][string]$PackageDirectory,
    [string]$BicepExecutable = 'bicep'
)
$ErrorActionPreference = 'Stop'
if ($IsWindows) { & (Join-Path $PSScriptRoot 'Use-LocalTools.ps1') }
. (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1')
. (Join-Path $PSScriptRoot 'apim-group-quota-responses.ps1')
$root = Split-Path -Parent $PSScriptRoot
if (-not [IO.Path]::IsPathFullyQualified($PackageDirectory)) { throw 'Choose an absolute private review directory.' }
$PackageDirectory = [IO.Path]::GetFullPath($PackageDirectory)
if ((Test-Path -LiteralPath $PackageDirectory) -or $ApiNames.Count -gt 2 -or
    @($ApiNames | Sort-Object -Unique).Count -ne $ApiNames.Count) {
    throw 'Choose a new private review directory and one or two distinct existing OpenAI APIs.'
}
$service = New-ManualPolicyServiceTarget $CloudName $SubscriptionId $ResourceGroup $ApimName
$expected = Get-ApimTierExpectedPolicies -CatalogPath $CatalogPath -CallerParametersPath $CallerParametersPath -BicepExecutable $BicepExecutable
if ($expected.sourceFindings.Count -or $expected.caller.apimName -cne $ApimName -or -not $expected.caller.monthlyGroupQuotasEnabled) {
    throw 'Resolve source readiness and verify the active monthly quota inputs before preparing responses.'
}
$groupNames = @($expected.catalog | Where-Object { $null -ne $_.monthlyGroupTokenQuota } | ForEach-Object { $_.name })
$groups = @($expected.nativePolicies | Where-Object { $_.name -cin $groupNames })
$jwtGroupCount = @($expected.projectedCatalog | Where-Object { $null -ne $_.monthlyGroupTokenQuota }).Count
if (-not $groups.Count -or $groups.Count -ne $jwtGroupCount -or
    @($groups | Where-Object { $_.name -cnotmatch '\Abyok-group-[a-z0-9-]{1,72}\z' -and $_.name -cnotin @('byok-standard','byok-power') }).Count) {
    throw 'Only already-configured, matching supported native/JWT monthly pools may be included.'
}
$sourcePaths = @(
    (Join-Path $PSScriptRoot 'prepare-apim-group-quota-responses.ps1'),
    (Join-Path $PSScriptRoot 'apim-group-quota-responses.ps1'),
    (Join-Path $root 'samples\byok-proxy\caller-policies.bicepparam'),
    (Join-Path $root 'infra\modules\apim-foundry-api.bicep'),
    (Join-Path $root 'infra\modules\apim-aoai-api.bicep')
)
$hashes = @($expected.sourceHashes) + @($sourcePaths | ForEach-Object { @{path=$_;sha256=(Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash} })
Push-Location $root
try {
    git --no-pager check-ignore --quiet --no-index -- (Join-Path $PackageDirectory 'review.json')
    if ($LASTEXITCODE -ne 0) { throw 'The private policy review directory must be ignored by Git.' }
} finally { Pop-Location }
$null = New-Item -ItemType Directory -Path $PackageDirectory -ErrorAction Stop
$packagePath = Join-Path $PackageDirectory 'caller-package.json'
& $BicepExecutable build-params (Join-Path $root 'samples\byok-proxy\caller-policies.bicepparam') --outfile $packagePath
if ($LASTEXITCODE -ne 0) { throw 'Quota response source package compilation failed.' }
$package = (Read-ApimTierJson $packagePath).parameters.callerPackage.value
$statements = Get-ApimGroupQuotaResponseStatements $package
$callerBytes = [Text.Encoding]::UTF8.GetByteCount($expected.callerPolicy)
if ($callerBytes -gt 131072) { throw 'The source-rendered caller fragment exceeds the reviewed 128 KiB budget.' }
$entries = [Collections.Generic.List[object]]::new()
$unchanged = [Collections.Generic.List[object]]::new()
$versions = @{}
$context = New-ManualPolicyArmContext $service
try {
    $servicePolicyTarget = New-ApimGroupQuotaResponseTarget $service ServicePolicy
    $context.target = $servicePolicyTarget
    $servicePolicy = Read-ManualPolicyVersion $context Policy -EncodedXml
    if ($servicePolicy.body.id -ine $servicePolicyTarget.resourceId) { throw 'Service policy readback returned a different resource.' }
    $serviceDocument = Read-ManualPolicyXmlDocument $servicePolicy.body.properties.value policies
    if ($serviceDocument.SelectNodes('/policies/on-error//return-response').Count) {
        throw 'Inherited service error handling exits early; obtain a separate composition review.'
    }
    $serviceBeforePath = Join-Path $PackageDirectory 'service-policy.before.json'
    Save-ManualPolicyJson $serviceBeforePath $servicePolicy
    $plans = @(
        foreach ($apiName in $ApiNames) {
            @{kind='Api';name=$apiName;monthlyCount=0;handlers=$true}
        }
        foreach ($group in $groups) {
            @{kind='Product';name=$group.name;monthlyCount=1;handlers=$true;candidate=$group.policy}
        }
        @{kind='Caller';name=$expected.caller.resourcePrefix+'byok-apply-caller-limits';monthlyCount=$jwtGroupCount;handlers=$false;candidate=$expected.callerPolicy}
    )
    foreach ($plan in $plans) {
        $target = New-ApimGroupQuotaResponseTarget $service $plan.kind $plan.name
        $context.target = $target
        $before = Read-ManualPolicyVersion $context $target.resource -EncodedXml
        if ($before.status -ne 200 -or $before.body.id -ine $target.resourceId) { throw 'Every selected policy must already exist at its exact approved resource ID.' }
        $versions[$target.resourceId] = $before
        $candidate = if ($plan.kind -ceq 'Api') {
            New-ApimGroupQuotaResponseApiPolicy $before.body.properties.value $statements
        } else { $plan.candidate }
        Assert-ApimGroupQuotaResponseUpgrade -Before $before.body.properties.value -After $candidate -RootName $target.rootName `
            -MonthlyCount $plan.monthlyCount -Handlers:$plan.handlers -Statements $statements
        $beforeHash = Get-ApimTierTextHash (Get-ManualPolicyXmlContent $before.body.properties.value $target.rootName)
        $candidateHash = Get-ApimTierTextHash (Get-ManualPolicyXmlContent $candidate $target.rootName)
        if ($beforeHash -ceq $candidateHash) {
            $unchanged.Add(@{kind=$plan.kind;name=$plan.name;target=$target;baselineETag=$before.etag;policyXmlSha256=$beforeHash})
            continue
        }
        $prefix = $plan.kind.ToLowerInvariant() + '-' + $plan.name
        $beforePath = Join-Path $PackageDirectory ($prefix + '.before.json')
        $forwardPath = Join-Path $PackageDirectory ($prefix + '.forward.json')
        $rollbackPath = Join-Path $PackageDirectory ($prefix + '.rollback.json')
        Save-ManualPolicyJson $beforePath $before
        $properties = @{format='xml';value=$candidate}
        if ($plan.kind -ceq 'Caller' -and $before.body.properties.Contains('description')) {
            $properties['description'] = $before.body.properties.description
        }
        Save-ManualPolicyJson $forwardPath @{properties=$properties}
        $rollbackProperties = @{format='xml';value=$before.body.properties.value}
        if ($plan.kind -ceq 'Caller' -and $before.body.properties.Contains('description')) { $rollbackProperties['description'] = $before.body.properties.description }
        Save-ManualPolicyJson $rollbackPath @{properties=$rollbackProperties}
        $entries.Add(@{
            kind=$plan.kind;name=$plan.name;target=$target;baselineETag=$before.etag
            monthlyCount=$plan.monthlyCount;handlers=$plan.handlers
            beforeXmlSha256=$beforeHash
            candidateXmlSha256=$candidateHash
            before=@{path=$beforePath;sha256=(Get-FileHash -LiteralPath $beforePath -Algorithm SHA256).Hash}
            forward=@{path=$forwardPath;sha256=(Get-FileHash -LiteralPath $forwardPath -Algorithm SHA256).Hash}
            rollback=@{path=$rollbackPath;sha256=(Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash}
        })
    }
    foreach ($source in $hashes) {
        if ((Get-FileHash -LiteralPath $source.path -Algorithm SHA256).Hash -cne $source.sha256) { throw 'Source changed during preparation; obtain a new coherent review package.' }
    }
    foreach ($entry in @($entries.ToArray()) + @($unchanged.ToArray())) {
        $context.target = $entry.target
        Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context $entry.target.resource -EncodedXml) $versions[$entry.target.resourceId]
    }
    $context.target = $servicePolicyTarget
    Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context Policy -EncodedXml) $servicePolicy
} finally { $context.client.Dispose() }
$manifestPath = Join-Path $PackageDirectory 'review.json'
Save-ManualPolicyJson $manifestPath @{
    version=1;kind='apim-group-quota-response-review';status='PreparedNotApplied';preparedUtc=[DateTimeOffset]::UtcNow.ToString('o')
    target=$service;policies=@($entries.ToArray());unchangedPolicies=@($unchanged.ToArray());sourceHashes=$hashes;callerFragmentBytes=$callerBytes
    responsePackage=@{path=$packagePath;sha256=(Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash}
    servicePolicy=@{target=$servicePolicyTarget;baselineETag=$servicePolicy.etag;before=@{path=$serviceBeforePath;sha256=(Get-FileHash -LiteralPath $serviceBeforePath -Algorithm SHA256).Hash}}
    scope=@{apiPolicies=@($entries | Where-Object kind -CEQ 'Api').Count;nativeProductPolicies=@($entries | Where-Object kind -CEQ 'Product').Count;callerFragments=@($entries | Where-Object kind -CEQ 'Caller').Count;unchangedPolicyCount=$unchanged.Count;azureWrites=0;modelRequests=0;subscriptionKeyReads=0;directoryWrites=0;productDefinitionWrites=0}
    approvalRequired='Approve exact review/request hashes and ETags before conditional writes. No apply mode exists here.'
    verification='Removing only exact source handlers, three trusted setters and three added limiter attributes restores every normalized baseline. Amounts, cadence, keys, auth, telemetry, other errors and comments are unchanged.'
}
[pscustomobject]@{
    status='PreparedNotApplied';policyCount=$entries.Count;unchangedPolicyCount=$unchanged.Count;nativeGroupCount=@($entries | Where-Object kind -CEQ 'Product').Count;callerFragmentBytes=$callerBytes
    reviewPath=$manifestPath;reviewSha256=(Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash;azureWrites=0
}
