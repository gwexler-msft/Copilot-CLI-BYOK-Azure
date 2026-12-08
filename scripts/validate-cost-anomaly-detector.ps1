#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$WorkspaceCustomerId,
    [Parameter(Mandatory)][string]$ParametersPath,
    [Parameter(Mandatory)][string]$LogicAppName,
    [Parameter(Mandatory)][string]$DataCollectionRuleName,
    [Parameter(Mandatory)][string]$AlertRuleName,
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName = 'AzureUSGovernment',
    [ValidateRange(1,30)][int]$WaitMinutes = 15,
    [switch]$Execute
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
& (Join-Path $root 'scripts\Use-LocalTools.ps1')
$deploymentScript = Join-Path $root 'scripts\deploy-cost-anomaly-detector.ps1'
$managementBase = if ($CloudName -ceq 'AzureUSGovernment') { 'https://management.usgovcloudapi.net' } else { 'https://management.azure.com' }

$resourcePlan = & $deploymentScript -SubscriptionId $SubscriptionId -ParametersPath $ParametersPath -Phase Resources -CloudName $CloudName -DeploymentName 'cost-anomaly-validation-preflight' -WarningAction SilentlyContinue | ConvertFrom-Json
if ($resourcePlan.resourceGroupName -cne $ResourceGroupName) { throw 'Validation resource group does not match the reviewed deployment parameters.' }
$workspace = az monitor log-analytics workspace show --subscription $SubscriptionId --ids $resourcePlan.workspaceResourceId -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $null -eq $workspace -or $workspace.customerId -cne $WorkspaceCustomerId) { throw 'Validation workspace does not match the reviewed deployment parameters.' }

$workflow = az resource show --subscription $SubscriptionId --resource-group $ResourceGroupName --name $LogicAppName --resource-type Microsoft.Logic/workflows -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($workflow.identity.principalId)) { throw 'Detector workflow identity is unavailable.' }
$dcr = az resource show --subscription $SubscriptionId --resource-group $ResourceGroupName --name $DataCollectionRuleName --resource-type Microsoft.Insights/dataCollectionRules -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($dcr.id)) { throw 'Detector DCR is unavailable.' }
$roleScopes = @(
    @{ Role = 'Cost Management Reader'; Scope = "/subscriptions/$SubscriptionId" },
    @{ Role = 'Monitoring Metrics Publisher'; Scope = $dcr.id }
)
$roleChecks = foreach ($expected in $roleScopes) {
    $assignments = @(az role assignment list --assignee $workflow.identity.principalId --scope $expected.Scope --include-inherited -o json | ConvertFrom-Json)
    [ordered]@{
        role = $expected.Role
        scope = $expected.Scope
        present = @($assignments | Where-Object { $_.roleDefinitionName -ceq $expected.Role -and $_.scope -ceq $expected.Scope }).Count -eq 1
    }
}
$alert = az resource show --subscription $SubscriptionId --resource-group $ResourceGroupName --name $AlertRuleName --resource-type Microsoft.Insights/scheduledQueryRules -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'Detector scheduled query alert is unavailable.' }

$plan = [ordered]@{
    workflowId = $workflow.id
    principalId = $workflow.identity.principalId
    workflowState = $workflow.properties.state
    alertEnabled = [bool]$alert.properties.enabled
    roleChecks = @($roleChecks)
    ready = @($roleChecks | Where-Object { -not $_.present }).Count -eq 0 -and $workflow.properties.state -ceq 'Disabled' -and -not $alert.properties.enabled
    executeRequested = [bool]$Execute
}
$plan | ConvertTo-Json -Depth 10
if (-not $Execute) {
    Write-Warning 'Dry run only. No workflow, alert, or RBAC state was changed.'
    return
}
if (-not $plan.ready) { throw 'Validation is not ready. Require both exact grants, disabled workflow, and disabled alert before execution.' }

$cleanupAttempted = $false
$runStartUtc = [DateTimeOffset]::UtcNow
try {
    & $deploymentScript -SubscriptionId $SubscriptionId -ParametersPath $ParametersPath -Phase Validation -CloudName $CloudName -Deploy -DeploymentName "cost-anomaly-validation-$(Get-Date -Format yyyyMMddHHmmss)" | Out-Null

    $triggerUri = "$managementBase$($workflow.id)/triggers/dailyCostScan/run?api-version=2016-10-01"
    az rest --method post --url $triggerUri --only-show-errors -o none
    if ($LASTEXITCODE -ne 0) { throw 'Failed to trigger the controlled cost anomaly scan.' }

    $deadline = [DateTimeOffset]::UtcNow.AddMinutes($WaitMinutes)
    $successfulRun = $null
    while ([DateTimeOffset]::UtcNow -lt $deadline) {
        $runsUri = "$managementBase$($workflow.id)/runs?api-version=2016-10-01&`$top=20"
        $runs = @(az rest --method get --url $runsUri -o json | ConvertFrom-Json | Select-Object -ExpandProperty value | Where-Object { [DateTimeOffset]$_.properties.startTime -ge $runStartUtc.AddSeconds(-5) })
        $failed = @($runs | Where-Object { $_.properties.status -in @('Failed','Cancelled','Aborted','TimedOut') } | Select-Object -First 1)
        if ($failed.Count) { throw "Controlled scan ended in $($failed[0].properties.status)." }
        $successfulRun = @($runs | Where-Object { $_.properties.status -ceq 'Succeeded' } | Select-Object -First 1)
        if ($successfulRun.Count) { break }
        Start-Sleep -Seconds 15
    }
    if (-not $successfulRun) { throw "Controlled scan did not succeed within $WaitMinutes minutes." }

    $query = @"
CostAnomaly_CL
| where TimeGenerated >= datetime($($runStartUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ')))
| where Scope in ('Subscription', 'ResourceGroup')
| summarize Rows=count(), LatestTime=max(TimeGenerated) by Scope
| order by Scope asc
"@
    $summary = $null
    $summaryDeadline = [DateTimeOffset]::UtcNow.AddMinutes(5)
    while ([DateTimeOffset]::UtcNow -lt $summaryDeadline) {
        $summary = @(az monitor log-analytics query --workspace $WorkspaceCustomerId --analytics-query $query --timespan PT30M -o json | ConvertFrom-Json)
        if ($summary.Count -eq 2 -and @($summary | Where-Object { [int]$_.Rows -eq 1 -and $_.Scope -in @('Subscription','ResourceGroup') }).Count -eq 2) { break }
        Start-Sleep -Seconds 15
    }
    if ($summary.Count -ne 2 -or @($summary.Scope | Sort-Object -Unique).Count -ne 2) { throw 'Expected one Subscription and one ResourceGroup summary row after the controlled run.' }

    $finalAlert = az resource show --subscription $SubscriptionId --resource-group $ResourceGroupName --name $AlertRuleName --resource-type Microsoft.Insights/scheduledQueryRules -o json | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $null -eq $finalAlert) { throw 'Unable to verify the detector alert after validation.' }
    if ([bool]$finalAlert.properties.enabled) { throw 'Alert became enabled during validation.' }
    [ordered]@{
        validated = $true
        workflowRunId = $successfulRun[0].name
        summaryRows = @($summary | Select-Object Scope,Rows,LatestTime)
        alertEnabled = $false
    } | ConvertTo-Json -Depth 10
}
finally {
    $cleanupAttempted = $true
    & $deploymentScript -SubscriptionId $SubscriptionId -ParametersPath $ParametersPath -Phase Resources -CloudName $CloudName -Deploy -DeploymentName "cost-anomaly-disable-$(Get-Date -Format yyyyMMddHHmmss)"
}
if (-not $cleanupAttempted) { throw 'Validation cleanup was not attempted.' }
