#requires -Version 7.0
param([string]$BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$validation = Join-Path $root '.validation\poc-existing-test'
New-Item -ItemType Directory -Path $validation -Force | Out-Null
$compiled = Join-Path $validation 'poc-existing.json'

function Assert-Test([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$diagnostics = & $BicepExecutable build (Join-Path $root 'infra\poc-existing.bicep') --outfile $compiled 2>&1
if ($LASTEXITCODE -ne 0) { throw "POC Bicep compilation failed: $($diagnostics -join [Environment]::NewLine)" }
$template = Get-Content -LiteralPath $compiled -Raw | ConvertFrom-Json -AsHashtable -Depth 100
$text = Get-Content -LiteralPath (Join-Path $root 'infra\poc-existing.bicep') -Raw
$example = Get-Content -LiteralPath (Join-Path $root 'infra\poc-existing.parameters.example.json') -Raw
$driver = Get-Content -LiteralPath (Join-Path $root 'scripts\deploy-poc-existing.ps1') -Raw

$rootTypes = @($template.resources | ForEach-Object { [string]$_.type })
Assert-Test ($rootTypes -notcontains 'Microsoft.ApiManagement/service') 'POC overlay must reference, not create, APIM.'
Assert-Test ($rootTypes -notcontains 'Microsoft.Network/virtualNetworks') 'POC overlay must not create or rewrite a VNet.'
Assert-Test ($text.Contains("authMode: 'subscriptionKey'")) 'POC overlay must remain subscription-key only.'
Assert-Test ($text.Contains('deployPrivateDns: false')) 'POC overlay must hand DNS to central DNS.'
Assert-Test ($text.Contains("module register 'production-register.bicep'")) 'POC overlay must include the register stack.'
Assert-Test ($example -notmatch '<SCRIPT_SECRET>|secretValue') 'Parameter example must not contain secret inputs.'
Assert-Test ($driver.Contains("-Approve")) 'Attended apply path must have an explicit approval flag.'
Assert-Test ($driver.Contains("@('Delete','Unsupported')") -and $driver.Contains("'Replace'")) 'Attended preview must reject destructive, replacement, or unsupported changes by default.'
Assert-Test ($template.parameters.ContainsKey('existingApimName')) 'Compiled template must require the existing APIM name.'

Write-Output 'PASS: existing-infrastructure POC overlay remains subscription-key, central-DNS, attended, and APIM/VNet non-owning.'
