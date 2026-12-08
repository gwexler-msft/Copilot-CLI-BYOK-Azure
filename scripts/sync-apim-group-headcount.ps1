#requires -Version 7.4
<#
.SYNOPSIS
  Review/apply membership-sized group token pools for initial setup or a manual sync.
.DESCRIPTION
  Plan uses GET-only Graph/APIM reads. CatalogOnly prepares initial source configuration;
  ExistingPolicies requires a zero-drift baseline and prepares only changed existing native
  policies and the matching caller-limits fragment. Apply requires the exact review SHA256,
  unchanged sources/cohorts/ETags, an exclusive source-change window and explicit decreases.
  Empty groups retain a positive cap. Independent fixed/manual overrides are preserved.
  No scheduler, directory writes, subscription/key reads, model requests or price refresh.
#>
[CmdletBinding()]
param(
    [ValidateSet('Plan','Apply')][string]$Mode='Plan',
    [ValidateSet('CatalogOnly','ExistingPolicies')][string]$Scope='CatalogOnly',
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName='AzureUSGovernment',
    [guid]$TenantId, [guid]$ApplicationId,
    [string]$GroupBindingsPath,
    [string]$CatalogPath=(Join-Path $PSScriptRoot '..\infra\apim-tier-catalog.example.json'),
    [string]$SettingsPath=(Join-Path $PSScriptRoot '..\infra\apim-group-headcount.prod.gov.json'),
    [string]$SizingPath=(Join-Path $PSScriptRoot '..\infra\apim-monthly-token-sizing.example.json'),
    [Parameter(Mandatory)][string]$PackageDirectory,
    [guid]$SubscriptionId, [string]$ResourceGroup, [string]$ApimName, [string]$CallerParametersPath,
    [string]$ApprovedReviewSha256, [switch]$ConfirmExclusiveSourceChangeWindow, [switch]$ApproveDecreases,
    [string]$BicepExecutable='bicep'
)

$ErrorActionPreference = 'Stop'
if ($IsWindows) { & (Join-Path $PSScriptRoot 'Use-LocalTools.ps1') }
. (Join-Path $PSScriptRoot 'apim-group-headcount.ps1')
$PackageDirectory = [IO.Path]::GetFullPath($PackageDirectory)
$graph = $null
$arm = $null
try {
    if ($Mode -ceq 'Plan') {
        if ($TenantId -eq [guid]::Empty -or $ApplicationId -eq [guid]::Empty -or [string]::IsNullOrWhiteSpace($GroupBindingsPath)) {
            throw 'Plan requires the exact tenant/application IDs and private authoritative group bindings.'
        }
        $inputs = Get-ApimHeadcountInputs $CatalogPath $SettingsPath $SizingPath $GroupBindingsPath
        $graph = New-EntraTierContext $CloudName $TenantId $ApplicationId
        $snapshot = Get-ApimHeadcountSnapshot $graph $inputs
        if ($Scope -ceq 'ExistingPolicies') {
            $target = New-ManualPolicyServiceTarget $CloudName $SubscriptionId $ResourceGroup $ApimName
            $arm = New-ManualPolicyArmContext $target
        }
        $result = New-ApimHeadcountPackage $inputs $snapshot $graph.target $PackageDirectory $Scope $CallerParametersPath $arm $BicepExecutable
        $result.groups | ForEach-Object { [pscustomobject]$_ } |
            Format-Table groupName,userCount,currentQuota,proposedQuota,status -AutoSize | Out-Host
        if ($result.summary.emptyGroups) { Write-Warning "$($result.summary.emptyGroups) empty groups retain their existing positive caps; review group-headcount.csv." }
        if ($result.summary.fixedGroups) { Write-Warning "$($result.summary.fixedGroups) groups retain fixed/manual overrides instead of automatic headcount scaling." }
        [pscustomobject]$result | Select-Object -Property * -ExcludeProperty groups
        if ($result.status -ceq 'Blocked') { throw 'Quota overflow blocks this proposal. Review the saved counts and configure an explicit per-group rate/fixed cap; no source or Azure writes occurred.' }
    } else {
        $reviewPath = Join-Path $PackageDirectory 'review.json'
        if ($ApprovedReviewSha256 -cnotmatch '\A[0-9A-Fa-f]{64}\z' -or
            (Get-FileHash -LiteralPath $reviewPath -Algorithm SHA256).Hash -ine $ApprovedReviewSha256) {
            throw 'Apply requires the exact approved review SHA256 before accessing Azure.'
        }
        $review = Read-ApimTierJson $reviewPath
        $graph = New-EntraTierContext $review.graphTarget.cloudName ([guid]$review.graphTarget.tenantId) ([guid]$review.graphTarget.applicationId)
        if ($review.scope -ceq 'ExistingPolicies') { $arm = New-ManualPolicyArmContext $review.serviceTarget }
        $result = Invoke-ApimHeadcountPackage $PackageDirectory $ApprovedReviewSha256 $graph $arm `
            -ConfirmExclusiveSourceChangeWindow:$ConfirmExclusiveSourceChangeWindow -ApproveDecreases:$ApproveDecreases -BicepExecutable $BicepExecutable
        [pscustomobject]$result
    }
} finally {
    if ($null -ne $graph) { $graph.client.Dispose() }
    if ($null -ne $arm) { $arm.client.Dispose() }
}
