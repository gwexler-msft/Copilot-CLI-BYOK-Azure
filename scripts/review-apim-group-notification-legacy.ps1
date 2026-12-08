#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName='AzureUSGovernment',
    [Parameter(Mandatory)][string]$ReportPath
)

$ErrorActionPreference='Stop'
$ReportPath=[IO.Path]::GetFullPath($ReportPath)
if(Test-Path -LiteralPath $ReportPath){throw 'Choose a new legacy-review filename; outputs are never overwritten.'}
$parent=Split-Path -Parent $ReportPath
if(-not (Test-Path -LiteralPath $parent -PathType Container)){throw 'The legacy-review output directory must already exist.'}
if($IsWindows){& (Join-Path $PSScriptRoot 'Use-LocalTools.ps1')}
. (Join-Path $PSScriptRoot 'apim-group-notification-legacy.ps1')

$output=az cloud set --name $CloudName --only-show-errors 2>&1
if($LASTEXITCODE -ne 0){throw 'Selected cloud could not be set; no inventory was written.'}
$output=az account show --subscription $SubscriptionId.ToString() --only-show-errors --output json 2>&1
if($LASTEXITCODE -ne 0){throw 'Selected subscription is unavailable; no inventory was written.'}
$raw=az resource list --subscription $SubscriptionId.ToString() --resource-group $ResourceGroup --only-show-errors --output json 2>&1
if($LASTEXITCODE -ne 0){throw 'Resource inventory failed; output suppressed and no cleanup was attempted.'}
$resources=($raw -join "`n") | ConvertFrom-Json
$review=New-ApimNotificationLegacyReview @($resources)
$review|ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $ReportPath -Encoding utf8
Write-Output $review
Write-Warning 'This review is read-only. Legacy candidates are not deleted or modified.'
