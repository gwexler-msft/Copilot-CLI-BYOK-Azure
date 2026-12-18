#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^\d{4}-(?:0[1-9]|1[0-2])$')][string]$Month,
    [Parameter(Mandatory)][string]$AsOfUtc,
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$AppInsightsResourceId,
    [Parameter(Mandatory)][string]$GatewayRole,
    [Parameter(Mandatory)][string]$CostResourceId,
    [Parameter(Mandatory)][decimal]$DefaultMonthlyUsdTarget,
    [Parameter(Mandatory)][string]$RateSnapshotPath,
    [Parameter(Mandatory)][string]$OutputPath,
    [ValidateRange(0, 31)][int]$MaximumAllocationFreshnessDays = 3,
    [ValidateLength(1, 128)][string]$LocalTimeZone = 'America/New_York'
)

$ErrorActionPreference = 'Stop'
$repositoryRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'apim-executive-report.ps1')

$destination = Assert-ApimExecutiveOutputPath -Path $OutputPath -RepositoryRoot $repositoryRoot
$reviewedRateSnapshot = Assert-ApimExecutiveControlledInputPath -Path $RateSnapshotPath -RepositoryRoot $repositoryRoot -Name 'The reviewed rate snapshot'
$bundle = New-ApimExecutiveReportQueryBundle `
    -Month $Month `
    -AsOfUtc $AsOfUtc `
    -SubscriptionId $SubscriptionId `
    -AppInsightsResourceId $AppInsightsResourceId `
    -GatewayRole $GatewayRole `
    -CostResourceId $CostResourceId `
    -DefaultMonthlyUsdTarget $DefaultMonthlyUsdTarget `
    -RateSnapshotPath $reviewedRateSnapshot `
    -MaximumAllocationFreshnessDays $MaximumAllocationFreshnessDays `
    -LocalTimeZone $LocalTimeZone

$json = ConvertTo-Json -InputObject $bundle -Depth 100
$completed = $false
$created = $false
$stream = $null
try {
    $stream = [IO.File]::Open($destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $created = $true
    $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
    try { $writer.Write($json) } finally { $writer.Dispose() }
    $completed = $true
} finally {
    if ($stream) { $stream.Dispose() }
    if (-not $completed -and $created) { Remove-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue }
}
Write-Output $destination
