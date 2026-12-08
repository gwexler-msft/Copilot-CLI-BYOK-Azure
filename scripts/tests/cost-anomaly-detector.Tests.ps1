#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$temporary = [IO.Directory]::CreateTempSubdirectory('cost-anomaly-detector-').FullName
function Assert-Anomaly([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
try {
    $moduleSource = Get-Content -LiteralPath (Join-Path $root 'infra\modules\cost-anomaly-detector.bicep') -Raw
    $mainSource = Get-Content -LiteralPath (Join-Path $root 'infra\cost-anomaly-detector.bicep') -Raw
    $grantScript = Get-Content -LiteralPath (Join-Path $root 'scripts\grant-cost-anomaly-detector-rbac.ps1') -Raw
    $workflow = Get-Content -LiteralPath (Join-Path $root 'infra\logic-apps\cost-management\costAnomalyDetector\workflow.template') -Raw | ConvertFrom-Json

    Assert-Anomaly ($moduleSource.Contains("param workflowEnabled bool = false") -and $moduleSource.Contains("param alertEnabled bool = false")) 'Detector resources and notifications must default disabled.'
    Assert-Anomaly ($moduleSource.Contains("state: workflowEnabled ? 'Enabled' : 'Disabled'") -and $moduleSource.Contains('enabled: alertEnabled') -and $moduleSource.Contains("muteActionsDuration: 'P1D'") -and $moduleSource.Contains('autoMitigate: false')) 'Workflow and alert activation must remain explicit, with auto-mitigation disabled when action suppression is configured.'
    Assert-Anomaly (-not $mainSource.Contains('Microsoft.Authorization/roleAssignments') -and -not $moduleSource.Contains('Microsoft.Authorization/roleAssignments')) 'Infrastructure deployment must not embed RBAC assignments.'
    Assert-Anomaly ($mainSource.Contains('output detectorPrincipalId') -and $mainSource.Contains('output dataCollectionRuleId')) 'Deployment must expose the exact identity and DCR scopes for the owner grant handoff.'
    Assert-Anomaly ($grantScript.Contains("[switch]$([char]36)Grant") -and $grantScript.Contains("[Parameter(Mandatory)][string]$([char]36)SubscriptionId") -and $grantScript.Contains("[Parameter(Mandatory)][string]$([char]36)ResourceGroupName") -and $grantScript.Contains("ValidateSet('AzureCloud','AzureUSGovernment')") -and $grantScript.Contains("'Cost Management Reader'") -and $grantScript.Contains("'Monitoring Metrics Publisher'") -and $grantScript.Contains("if (-not $([char]36)Grant)")) 'RBAC helper must require explicit controlled scope and cloud inputs, default to dry-run, and request only the two exact roles.'
    Assert-Anomaly ($grantScript.Contains('az role assignment create --assignee-object-id') -and -not $grantScript.Contains('Owner') -and -not $grantScript.Contains('Contributor')) 'RBAC helper must use direct least-privilege grants and must not request broad roles.'
    Assert-Anomaly ($workflow.definition.triggers.dailyCostScan.type -ceq 'Recurrence' -and $workflow.definition.triggers.dailyCostScan.recurrence.frequency -ceq 'Day' -and $workflow.definition.actions.QuerySubscriptionLatestDay.inputs.authentication.type -ceq 'ManagedServiceIdentity' -and $workflow.definition.actions.IngestDailyCost.inputs.authentication.type -ceq 'ManagedServiceIdentity') 'Detector must retain one serialized daily managed-identity cost scan.'
    Assert-Anomaly ($workflow.definition.actions.QuerySubscriptionLatestDay.inputs.uri.Contains('__ARM_AUDIENCE__') -and $workflow.definition.actions.IngestDailyCost.inputs.authentication.audience -ceq '__MONITOR_AUDIENCE__') 'Detector workflow endpoints must remain parameterized for Commercial and Government clouds.'

    $templatePath = Join-Path $temporary 'anomaly-template.json'
    & $BicepExecutable build (Join-Path $root 'infra\cost-anomaly-detector.bicep') --outfile $templatePath
    Assert-Anomaly ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $templatePath)) 'Cost anomaly Bicep must compile.'
    $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json -Depth 100
    $serialized = $template | ConvertTo-Json -Depth 100 -Compress
    Assert-Anomaly ($serialized -notmatch 'Microsoft.Authorization/roleAssignments') 'Compiled package must not contain RBAC deployment resources.'

    $deployScript = Get-Content -LiteralPath (Join-Path $root 'scripts\deploy-cost-anomaly-detector.ps1') -Raw
    Assert-Anomaly ($deployScript.Contains("ValidateSet('AzureCloud','AzureUSGovernment')") -and $deployScript.Contains("parameters.armAudience.value") -eq $false -and $deployScript.Contains("NotePropertyName armAudience") -and $deployScript.Contains("NotePropertyName monitorAudience")) 'Deployment helper must select cloud audiences explicitly before ARM deployment.'
    Assert-Anomaly ($deployScript.Contains("[ValidateSet('Resources','Validation','Activate')]") -and $deployScript.Contains('[string]$SubscriptionId') -and $deployScript.Contains('[switch]$WhatIf') -and $deployScript.Contains('[switch]$Deploy') -and $deployScript.Contains("if ($([char]36)WhatIf)" ) -and $deployScript.Contains('az deployment sub what-if @subscriptionArgs') -and $deployScript.Contains('az deployment sub create @subscriptionArgs')) 'Deployment helper must expose explicit phase gates, explicit subscription targeting, read-only Azure what-if, and default to no deployment.'
    $validationScript = Get-Content -LiteralPath (Join-Path $root 'scripts\validate-cost-anomaly-detector.ps1') -Raw
    Assert-Anomaly ($validationScript.Contains('[switch]$Execute') -and $validationScript.Contains('if (-not $Execute)') -and $validationScript.Contains("& $([char]36)deploymentScript -SubscriptionId $([char]36)SubscriptionId -ParametersPath $([char]36)ParametersPath -Phase Validation -CloudName $([char]36)CloudName -Deploy") -and $validationScript.Contains("& $([char]36)deploymentScript -SubscriptionId $([char]36)SubscriptionId -ParametersPath $([char]36)ParametersPath -Phase Resources -CloudName $([char]36)CloudName -Deploy") -and $validationScript.Contains('$resourcePlan.resourceGroupName -cne $ResourceGroupName') -and $validationScript.Contains('$workspace.customerId -cne $WorkspaceCustomerId') -and $validationScript.Contains('triggers/dailyCostScan/run') -and $validationScript.Contains("'Subscription', 'ResourceGroup'")) 'Controlled validation must default dry-run, require explicit execution, target the reviewed deployment parameters and workspace, trigger one scan, verify both scopes, and always redeploy Resources.'
    Assert-Anomaly ($validationScript.Contains("roleDefinitionName -ceq $([char]36)expected.Role") -and $validationScript.Contains("$([char]36)_.scope -ceq $([char]36)expected.Scope") -and -not $validationScript.Contains('-Grant') -and -not $validationScript.Contains('Phase Activate')) 'Validation helper must require exact role grants, must not grant RBAC, and must not activate the alert.'
    Assert-Anomaly ($deployScript.Contains('[Parameter(Mandatory)][string]$ParametersPath') -and -not $deployScript.Contains('production-parameters')) 'Deployment helper must require a controlled parameter file rather than defaulting to production input.'
    Assert-Anomaly ($validationScript.Contains('[Parameter(Mandatory)][string]$LogicAppName') -and $validationScript.Contains('[Parameter(Mandatory)][string]$DataCollectionRuleName') -and $validationScript.Contains('[Parameter(Mandatory)][string]$AlertRuleName')) 'Validation helper must require exact resource names instead of production defaults.'

    Write-Output 'PASS: cost anomaly detector defaults, exact RBAC handoff, explicit controlled inputs, workflow contract, and Bicep compilation.'
}
finally {
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
