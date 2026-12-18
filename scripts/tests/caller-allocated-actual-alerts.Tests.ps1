#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference='Stop'
$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$checks=0
function Assert-CallerAlert([bool]$Condition,[string]$Message){$script:checks++;if(-not$Condition){throw $Message}}
$temp=[IO.Directory]::CreateTempSubdirectory('caller-actual-alerts-').FullName
try {
  $sourcePath=Join-Path $root 'infra\modules\apim-caller-allocated-actual-alerts.bicep'
  $source=Get-Content -LiteralPath $sourcePath -Raw
  $template=Join-Path $temp 'template.json'
  & $BicepExecutable build $sourcePath --outfile $template
  Assert-CallerAlert ($LASTEXITCODE-eq0) 'Caller alert module must compile.'
  $compiled=Get-Content $template -Raw
  Assert-CallerAlert ($compiled.Contains('alert-byok-caller-actual-') -and $compiled.Contains('"thresholds"') -and $compiled.Contains('75') -and $compiled.Contains('85') -and $compiled.Contains('95')) 'Three caller allocated-actual thresholds must be rendered.'
  Assert-CallerAlert ($compiled.Contains('hash_sha256(CallerKey)') -and $compiled.Contains('CallerReference = substring') -and -not $compiled.Contains('CallerName')) 'Alert dimensions must use a bounded pseudonymous caller reference, not names or raw keys.'
  Assert-CallerAlert ($compiled.Contains('AllocatedActualUsd') -and $compiled.Contains('MonthlyUsdTarget') -and $compiled.Contains('AllocationSnapshotFresh') -and $compiled.Contains('MissingCachedMetricRows == 0')) 'Alert query must preserve allocated-actual, freshness and completeness gates.'
  Assert-CallerAlert ($source.Contains('param enabled bool = false') -and $source.Contains('param callerMonthlyUsdTarget int') -and -not $source.Contains('param callerMonthlyUsdTarget int =')) 'Alert rules must preserve default-off behavior and require an explicit target.'
  Assert-CallerAlert ($source.Contains('param effectiveModelRates array') -and $source.Contains('param effectiveModelRatesAsOfDate string') -and $source.Contains('param allocationSnapshotMaxAgeDays int = 3')) 'Alerts require explicit model factors and as-of metadata with reviewed freshness.'
  Write-Output "PASS: $script:checks caller allocated-actual alert checks; default-off, pseudonymous, fresh and complete."
} finally { Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue }
