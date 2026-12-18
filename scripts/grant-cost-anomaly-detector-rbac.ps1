#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$LogicAppName,
    [Parameter(Mandatory)][string]$DataCollectionRuleName,
    [Parameter(Mandatory)][string]$SubscriptionId,
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName = 'AzureUSGovernment',
    [switch]$Grant
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
& (Join-Path $root 'scripts\Use-LocalTools.ps1')

$account = az account show --query '{id:id,environment:environmentName,name:user.name}' -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $account.id -cne $SubscriptionId) { throw "Sign in to the reviewed subscription $SubscriptionId before running this owner operation." }
if ($account.environment -cne $CloudName) { throw "The cost anomaly detector owner operation must run in $CloudName." }

$detector = az resource show --subscription $SubscriptionId --resource-group $ResourceGroupName --name $LogicAppName --resource-type Microsoft.Logic/workflows -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($detector.identity.principalId)) { throw 'The detector Logic App system-assigned identity was not found. Deploy the disabled detector resources first.' }
$dcr = az resource show --subscription $SubscriptionId --resource-group $ResourceGroupName --name $DataCollectionRuleName --resource-type Microsoft.Insights/dataCollectionRules -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($dcr.id)) { throw 'The cost anomaly data collection rule was not found. Deploy the disabled detector resources first.' }

$assignments = @(
    @{ Role = 'Cost Management Reader'; Scope = "/subscriptions/$SubscriptionId" },
    @{ Role = 'Monitoring Metrics Publisher'; Scope = $dcr.id }
)

$result = foreach ($assignment in $assignments) {
    $record = [ordered]@{
        role = $assignment.Role
        scope = $assignment.Scope
        principalId = $detector.identity.principalId
        granted = $false
    }
    if ($Grant) {
        az role assignment create --assignee-object-id $detector.identity.principalId --assignee-principal-type ServicePrincipal --role $assignment.Role --scope $assignment.Scope --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) { throw "Failed to grant $($assignment.Role) at $($assignment.Scope)." }
        $record.granted = $true
    }
    $record
}

$result | ConvertTo-Json -Depth 10
if (-not $Grant) { Write-Warning 'Dry run only. No RBAC was changed. Re-run with -Grant only after the owner approves these exact two assignments.' }
