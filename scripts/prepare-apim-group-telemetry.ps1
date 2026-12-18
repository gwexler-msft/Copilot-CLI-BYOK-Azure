#requires -Version 7.4
<#
.SYNOPSIS
  Prepare, but never apply, a bounded telemetry-only OpenAI API-policy change.
.DESCRIPTION
  GETs exact encoded API policies and ETags. Source-rendered candidates may add
  only the tier observer and one dimension. Saves immutable forward/rollback
  request bodies and review hashes. Has no apply, subscription or inference mode.
#>
[CmdletBinding()]
param(
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName='AzureUSGovernment',
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$ApimName,
    [Parameter(Mandatory)][ValidateSet('copilot-byok-foundry','copilot-byok-aoai')][string[]]$ApiNames,
    [Parameter(Mandatory)][string]$PackageDirectory,
    [string]$BicepExecutable='bicep'
)
$ErrorActionPreference='Stop'
if($IsWindows){& (Join-Path $PSScriptRoot 'Use-LocalTools.ps1')}
. (Join-Path $PSScriptRoot 'apim-group-usage.ps1')
$PackageDirectory=[IO.Path]::GetFullPath($PackageDirectory)
if((Test-Path -LiteralPath $PackageDirectory) -or $ApiNames.Count -gt 2 -or @($ApiNames | Sort-Object -Unique).Count -ne $ApiNames.Count){
    throw 'Choose a new private package directory and one or two distinct reviewed OpenAI API names.'
}
$target=New-ManualPolicyServiceTarget $CloudName $SubscriptionId $ResourceGroup $ApimName
$root=Split-Path -Parent $PSScriptRoot
$sources=@(
    (Join-Path $PSScriptRoot 'prepare-apim-group-telemetry.ps1'),(Join-Path $PSScriptRoot 'apim-group-usage.ps1'),
    (Join-Path $PSScriptRoot 'group-usage-candidates.bicepparam'),(Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1'),
    (Join-Path $root 'infra\modules\apim-group-usage.bicep'),(Join-Path $root 'infra\modules\apim-group-usage-rollout.bicep'),
    (Join-Path $root 'policies\fragments\byok-observe-token-tier.xml'))
$hashes=@($sources | ForEach-Object {@{path=$_;sha256=(Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash}})
$baselines=[Collections.Generic.List[object]]::new()
$versions=@{}
foreach($apiName in $ApiNames){
    $apiTarget=New-ManualPolicyTarget $CloudName $SubscriptionId $ResourceGroup $ApimName $apiName $(if($apiName -ceq 'copilot-byok-foundry'){'foundry'}else{'aoai'})
    $context=New-ManualPolicyArmContext $apiTarget
    try{
        $version=Read-ManualPolicyVersion $context Policy -EncodedXml
        if($version.body.id -ine (([uri]$apiTarget.apiUrl).AbsolutePath+'/policies/policy')){throw 'Policy export returned a different API resource.'}
        Assert-ApimGroupUsageBaseline $version.body.properties.value
        $baselines.Add(@{apiName=$apiName;policy=$version.body.properties.value})
        $versions[$apiName]=$version
    }finally{$context.client.Dispose()}
}
$null=New-Item -ItemType Directory -Path $PackageDirectory
$baselinePath=Join-Path $PackageDirectory 'baselines.json'
Save-ManualPolicyJson $baselinePath @{apimName=$ApimName;baselines=@($baselines.ToArray())}
$previous=[Environment]::GetEnvironmentVariable('BYOK_GROUP_USAGE_BASELINES','Process')
try{
    $env:BYOK_GROUP_USAGE_BASELINES=[IO.Path]::GetRelativePath($PSScriptRoot,$baselinePath).Replace('\','/')
    $renderedPath=Join-Path $PackageDirectory 'candidates.json'
    & $BicepExecutable build-params (Join-Path $PSScriptRoot 'group-usage-candidates.bicepparam') --outfile $renderedPath
    if($LASTEXITCODE -ne 0){throw 'Telemetry candidate rendering failed.'}
}finally{[Environment]::SetEnvironmentVariable('BYOK_GROUP_USAGE_BASELINES',$previous,'Process')}
$candidates=@((Read-ApimTierJson $renderedPath).parameters.candidates.value)
if($candidates.Count -ne $baselines.Count){throw 'Candidate API coverage differs from the reviewed baseline.'}
$entries=@(foreach($baseline in $baselines){
    $candidate=@($candidates | Where-Object apiName -CEQ $baseline.apiName)
    if($candidate.Count -ne 1){throw 'Candidate API names are incomplete or duplicated.'}
    Assert-ApimGroupUsageUpgrade $baseline.policy $candidate[0].policy
    $forwardPath=Join-Path $PackageDirectory ($baseline.apiName+'.forward.json')
    $rollbackPath=Join-Path $PackageDirectory ($baseline.apiName+'.rollback.json')
    Save-ManualPolicyJson $forwardPath @{properties=@{format='xml';value=$candidate[0].policy}}
    Save-ManualPolicyJson $rollbackPath @{properties=@{format='xml';value=$baseline.policy}}
    @{apiName=$baseline.apiName;baselineETag=$versions[$baseline.apiName].etag
        beforeXmlSha256=(Get-ApimTierTextHash (Get-ManualPolicyXmlContent $baseline.policy policies))
        candidateXmlSha256=(Get-ApimTierTextHash (Get-ManualPolicyXmlContent $candidate[0].policy policies))
        forward=@{path=$forwardPath;sha256=(Get-FileHash -LiteralPath $forwardPath -Algorithm SHA256).Hash}
        rollback=@{path=$rollbackPath;sha256=(Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash}}
})
foreach($source in $hashes){
    if((Get-FileHash -LiteralPath $source.path -Algorithm SHA256).Hash -cne $source.sha256){throw 'Telemetry source changed while preparing; obtain a new coherent review package.'}
}
foreach($entry in $entries){
    $apiTarget=New-ManualPolicyTarget $CloudName $SubscriptionId $ResourceGroup $ApimName $entry.apiName $(if($entry.apiName -ceq 'copilot-byok-foundry'){'foundry'}else{'aoai'})
    $context=New-ManualPolicyArmContext $apiTarget
    try{Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context Policy -EncodedXml) $versions[$entry.apiName]}
    finally{$context.client.Dispose()}
}
$manifestPath=Join-Path $PackageDirectory 'review.json'
Save-ManualPolicyJson $manifestPath @{
    version=1;kind='apim-group-telemetry-review';status='PreparedNotApplied';preparedUtc=[DateTimeOffset]::UtcNow.ToString('o')
    target=$target;apis=$entries;sourceHashes=$hashes
    scope=@{azureWrites=0;modelRequests=0;subscriptionKeyReads=0;directoryWrites=0;callerFragmentWrites=0;productWrites=0}
    approvalRequired='Review exact hashes and ETags. No apply mode exists here. Conditional forward/rollback writes require separate explicit approval.'
    futureIac='After an approved rollout, retain groupUsageTelemetryEnabled=true in the reviewed main deployment inputs; its default remains false.'
    verification='Only the source observer and tier dimension differ; every pre-existing policy node/expression/order is preserved.'
}
[pscustomobject]@{status='PreparedNotApplied';apiCount=$entries.Count;reviewPath=$manifestPath;reviewSha256=(Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash;azureWrites=0}
