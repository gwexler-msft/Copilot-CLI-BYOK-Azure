#requires -Version 7.0
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string] $EnvironmentName,
  [Parameter(Mandatory)][string] $SubscriptionId,
  [Parameter(Mandatory)][string] $Cloud,
  [string] $AzdExecutable = 'azd',
  [string] $GuardScript = (Join-Path $PSScriptRoot 'check-private-client-access-hold.ps1'),
  [ValidateRange(1, 99)][int] $MaxAttempts = 3,
  [ValidateRange(0, 999)][int] $DelaySeconds = 20
)

$ErrorActionPreference = 'Stop'

function Test-AcrLogPublicationRace {
  param([string]$Output)
  $Output.Contains('rawtext.log') -and
    $Output.Contains('RESPONSE 404:') -and
    $Output.Contains('ERROR CODE: BlobNotFound')
}

for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
  & $GuardScript -EnvironmentName $EnvironmentName -SubscriptionId $SubscriptionId `
    -Cloud $Cloud -IncludeCallerTransition -IncludeActiveDeployments
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

  Write-Host "::group::azd deploy register attempt $attempt/$MaxAttempts"
  $output = @(& $AzdExecutable deploy register --no-prompt 2>&1)
  $exitCode = $LASTEXITCODE
  $output | Write-Host
  Write-Host '::endgroup::'
  if ($exitCode -eq 0) { exit 0 }

  if (-not (Test-AcrLogPublicationRace -Output ($output -join [Environment]::NewLine)) -or
      $attempt -ge $MaxAttempts) {
    exit $exitCode
  }
  Write-Host "::warning::azd register deploy hit the ACR Tasks log-publication race; retrying in ${DelaySeconds}s."
  Start-Sleep -Seconds $DelaySeconds
}
