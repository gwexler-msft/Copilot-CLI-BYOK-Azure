#requires -Version 7.4
<#
.SYNOPSIS
  Compare source-managed native and JWT tier policies without changing Azure.
.DESCRIPTION
  Uses the catalog and freshly compiled focused caller-auth parameters. GETs only
  APIM products, their policies and the caller-limits fragment. No subscriptions,
  keys, directory lookups, gateway/model calls, deployments or automatic repairs.
  Exit codes: 0 consistent; 2 drift (report saved); 1 inspection/input failure.
  Existing report files are never overwritten. Raw policies and credentials are
  not copied into the report; unrecognized expression values are SHA256 hashes.
#>
[CmdletBinding()]
param(
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName = 'AzureUSGovernment',
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$ApimName,
    [Parameter(Mandatory)][string]$CallerParametersPath,
    [Parameter(Mandatory)][string]$ReportPath,
    [string]$CatalogPath = (Join-Path $PSScriptRoot '..\infra\apim-tier-catalog.example.json'),
    [string]$BicepExecutable = 'bicep'
)

$ErrorActionPreference = 'Stop'
if ($IsWindows) { & (Join-Path $PSScriptRoot 'Use-LocalTools.ps1') }
. (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1')
$ReportPath = [IO.Path]::GetFullPath($ReportPath)
if ((Test-Path -LiteralPath $ReportPath) -or -not (Test-Path -LiteralPath (Split-Path -Parent $ReportPath) -PathType Container)) {
    throw 'Choose a new report filename in an existing directory; reports are never overwritten.'
}
$target = New-ManualPolicyServiceTarget $CloudName $SubscriptionId $ResourceGroup $ApimName
$expected = Get-ApimTierExpectedPolicies -CatalogPath $CatalogPath -CallerParametersPath $CallerParametersPath -BicepExecutable $BicepExecutable
if ($expected.caller.apimName -cne $ApimName) { throw 'Focused caller parameters target a different APIM service.' }
$context = New-ManualPolicyArmContext $target
try {
    $report = Invoke-ApimTierConsistencyAudit $context $expected
    $completion = Save-ApimTierConsistencyReport $report $ReportPath
    [pscustomobject]$completion
} finally {
    $context.client.Dispose()
}
if ($completion.exitCode -ne 0) {
    Write-Error 'APIM tier-policy drift detected. Review the report; this checker makes no repairs.' -ErrorAction Continue
}
exit $completion.exitCode
