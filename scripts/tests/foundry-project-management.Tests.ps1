#requires -Version 7.0
[CmdletBinding()]
param([Parameter(Mandatory)][string] $CompiledMainTemplatePath)

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\..'
$template = Get-Content -LiteralPath $CompiledMainTemplatePath -Raw | ConvertFrom-Json -AsHashtable -Depth 100

function Assert-Condition {
  param([bool] $Condition, [string] $Message)
  if (-not $Condition) { throw $Message }
}

Assert-Condition ($template.parameters.foundryAllowProjectManagement.type -ceq 'bool' -and
  $template.parameters.foundryAllowProjectManagement.defaultValue -eq $true) 'Foundry project management must be a default-on boolean option.'

$resources = if ($template.resources -is [Collections.IDictionary]) { @($template.resources.Values) } else { @($template.resources) }
$foundryModuleCount = 0
foreach ($module in $resources | Where-Object type -CEQ 'Microsoft.Resources/deployments') {
  $nested = $module.properties.template
  $nestedResources = if ($nested.resources -is [Collections.IDictionary]) { @($nested.resources.Values) } else { @($nested.resources) }
  foreach ($legacyAccount in $nestedResources | Where-Object { $_.type -ceq 'Microsoft.CognitiveServices/accounts' -and $_.kind -ceq 'OpenAI' }) {
    Assert-Condition (-not $legacyAccount.properties.Contains('allowProjectManagement')) 'Classic Azure OpenAI accounts must not receive the Foundry project-management flag.'
  }
  $accounts = @($nestedResources | Where-Object { $_.type -ceq 'Microsoft.CognitiveServices/accounts' -and $_.kind -ceq 'AIServices' })
  if ($accounts.Count -eq 0) { continue }
  $foundryModuleCount++
  Assert-Condition ($accounts.Count -eq 1) 'Each Foundry module must manage exactly one account.'
  Assert-Condition ($module.properties.parameters.allowProjectManagement.value -ceq "[parameters('foundryAllowProjectManagement')]") 'Both Foundry callers must forward the option, including an explicit false override.'
  Assert-Condition ($nested.parameters.allowProjectManagement.type -ceq 'bool' -and
    $nested.parameters.allowProjectManagement.defaultValue -eq $true) 'The standalone Foundry module must also default project management on.'
  $account = $accounts[0]
  Assert-Condition ([string]::CompareOrdinal($account.apiVersion, '2025-06-01') -ge 0) 'Foundry accounts must use API 2025-06-01 or later to support project management.'
  Assert-Condition ($account.properties.allowProjectManagement -ceq "[parameters('allowProjectManagement')]") 'The Foundry account must bind allowProjectManagement to the module option.'
  Assert-Condition ($account.identity.type -ceq 'SystemAssigned') 'Foundry project management requires the existing system-assigned identity.'
  Assert-Condition ($account.properties.publicNetworkAccess -ceq 'Disabled' -and
    $account.properties.disableLocalAuth -eq $true -and
    $account.properties.networkAcls.defaultAction -ceq 'Deny') 'Project management must preserve private networking and disabled local authentication.'
  Assert-Condition (@($nestedResources | Where-Object type -CEQ 'Microsoft.CognitiveServices/accounts/projects').Count -eq 0) 'Enabling project management must not create projects automatically.'
}
Assert-Condition ($foundryModuleCount -eq 2) 'Both primary and regional Foundry modules must be checked.'
Write-Output 'PASS: primary and regional Foundry accounts use the default-on configurable flag without changing account guardrails or creating projects.'

$profiles = @(
  'main.parameters.gov.example.json',
  'main.parameters.commercial.example.json',
  'main.parameters.ci.gov.json',
  'main.parameters.ci.commercial.json',
  'main.parameters.ci.gov-dev.json',
  'main.parameters.ci.commercial-dev.json'
)
foreach ($profile in $profiles) {
  $parameters = (Get-Content -LiteralPath (Join-Path $root "infra\$profile") -Raw | ConvertFrom-Json -AsHashtable).parameters
  Assert-Condition ($parameters.foundryAllowProjectManagement.value -is [bool] -and
    $parameters.foundryAllowProjectManagement.value -eq $true) "$profile must explicitly enable Foundry project management."
}
Write-Output 'PASS: all six Government and Commercial example/CI profiles enable Foundry project management.'
