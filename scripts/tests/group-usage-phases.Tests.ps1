#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference='Stop'
$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$temporary=[IO.Directory]::CreateTempSubdirectory('group-usage-phases-').FullName
$script:checks=0
function Assert-Phase([bool]$Condition,[string]$Message){$script:checks++;if(-not $Condition){throw $Message}}
function Get-PhaseResources($Template){
    $resources=if($Template.resources -is [Collections.IDictionary]){@($Template.resources.Values)}elseif($Template.resources -is [pscustomobject]){@($Template.resources.PSObject.Properties.Value)}else{@($Template.resources)}
    foreach($resource in $resources){
        $resource
        if($resource.type -ceq 'Microsoft.Resources/deployments' -and $resource.properties.template){Get-PhaseResources $resource.properties.template}
    }
}
try{
    $workbookCompiled=Join-Path $temporary 'workbook.json'
    & $BicepExecutable build (Join-Path $root 'infra\group-usage-workbook.bicep') --outfile $workbookCompiled
    if($LASTEXITCODE -ne 0){throw 'Workbook Bicep compile failed.'}
    $workbookTemplate=Get-Content -LiteralPath $workbookCompiled -Raw | ConvertFrom-Json
    Assert-Phase ($workbookTemplate.parameters.workbookEnabled.defaultValue -ceq $false) 'Workbook deployment must default off.'
    Assert-Phase ($workbookTemplate.parameters.effectiveModelRates.defaultValue.Count -eq 0) 'Workbook must not require an ignored operational pricing file; rate input must be explicit and default empty.'
    $workbooks=@(Get-PhaseResources $workbookTemplate | Where-Object type -CEQ 'Microsoft.Insights/workbooks')
    Assert-Phase ($workbooks.Count -eq 1 -and $workbooks[0].kind -ceq 'shared') 'Phase 1 must produce one shared Workbook.'
    $itemNames=@($workbookTemplate.variables.workbookDefinition.items.name)
    Assert-Phase ((($itemNames | Select-Object -Skip 1) -join ',') -ceq 'caller-name-filter,caller-cap-total,caller-cap-donut,caller-cap-preview,caller-detail,daily-trend,group-summary,combined-volume') 'Workbook must prioritize caller filter, total and usage ring, then two caller tables, graph, and the two group tables.'
    $serialized=ConvertTo-Json -InputObject $workbookTemplate.variables.workbookDefinition -Depth 40 -Compress
    $workbookRaw=Get-Content -LiteralPath $workbookCompiled -Raw
    foreach($term in @('Combined group utilization (native + JWT; platform limits active)','Diagnostic native/JWT group surface breakdown','Daily token trend by diagnostic surface','Caller detail by diagnostic surface','Per-caller allocated-actual cutoff preview (enforcement separately gated)','CallerName','CallerDisplay','Override','CallerOverrides','developer_oid','PoolSurface','Native product','JWT shared','MonthlyAllowance','MonthlyUsdTarget','CostTargetUtilizationPercent','ReferenceEquivalentUsd','AllocatedActualUsd','AllocatedActualTargetUtilizationPercent','ReconciliationCoverage','Prompt Cached Tokens','Completion Reasoning Tokens','Cost Management','startofmonth(now())','sum(Sum)')){
        Assert-Phase (($serialized+$workbookRaw).Contains($term)) "Workbook must retain required report contract term: $term."
    }
    Assert-Phase ($null -eq $workbookTemplate.parameters.callerMonthlyUsdTarget.PSObject.Properties['defaultValue']) 'Per-caller Workbook target must be supplied explicitly rather than embedding a local spend target.'
    Assert-Phase ($null -eq $workbookTemplate.parameters.PSObject.Properties['callerMonthlyTokenQuota']) 'Per-caller Workbook must not expose a token allowance parameter.'
    Assert-Phase ($workbookTemplate.variables.callerQuery -match 'replace') 'Workbook caller placeholders must be rendered at deployment.'
    $callerCostQuery=$workbookTemplate.variables.callerCapQueryTemplate
    Assert-Phase ($callerCostQuery -notmatch 'MonthlyCallerAllowance|TokenAllowanceUtilizationPercent|__BYOK_CALLER_MONTHLY_QUOTA__') 'Caller preview must not calculate or display token-cap utilization.'
    Assert-Phase ($callerCostQuery -match 'Cannot evaluate allocated-actual cutoff - fail open for caller' -and $callerCostQuery -match 'Would be blocked by allocated actual when enforcement is enabled') 'Caller preview must describe the allocated-actual cutoff decision and incomplete-coverage fail-open state.'
    Assert-Phase ($workbookTemplate.variables.callerCapTotalQuery -match 'AllocatedActualUsdTotal = round\(sum\(AllocatedActualUsd\), 2\)' -and $workbookTemplate.variables.callerCapQueryTemplate -match '\{CallerNameFilter:escape\}') 'Filtered caller total and detail must use the same caller-name parameter and sum AllocatedActualUsd.'
    Assert-Phase ($workbookTemplate.variables.callerCapDonutQuery -match 'UsedForChart = min_of\(Used, Target\)' -and $workbookTemplate.variables.callerCapDonutQuery -match 'Remaining = max_of\(0\.0, Target - Used\)' -and $workbookTemplate.variables.callerCapDonutQuery -match 'Allocated actual used' -and $workbookTemplate.variables.callerCapDonutQuery -match 'Remaining target') 'Caller usage ring must cap used at target and never render negative remaining capacity.'
    $totalItem=$workbookTemplate.variables.workbookDefinition.items | Where-Object name -ceq 'caller-cap-total'
    $donutItem=$workbookTemplate.variables.workbookDefinition.items | Where-Object name -ceq 'caller-cap-donut'
    Assert-Phase ($totalItem.customWidth -ceq '42' -and $donutItem.customWidth -ceq '55' -and $donutItem.content.size -eq 0) 'Caller total and donut must share a compact two-column row.'
    Assert-Phase ($callerCostQuery -match 'AllocatedActualUsd = sum\(AllocatedActualUsd\)' -and $callerCostQuery -match 'CostManagementAllocationFactor' -and $callerCostQuery -match 'AllocationSnapshotFresh' -and $callerCostQuery -match 'ReconciliationCoverage') 'Caller preview must use fresh model-proportional Cost Management allocation as the cutoff basis.'
    Assert-Phase ($workbookTemplate.variables.referenceRateRows -match 'effectiveModelRates' -and
        $workbookTemplate.variables.referenceRateTable -match 'ReferenceRates' -and
        $null -eq $workbookTemplate.variables.PSObject.Properties['approvedRateSnapshot'] -and
        $null -eq $workbookTemplate.variables.PSObject.Properties['resolvedEffectiveModelRates']) 'Workbook rate table must use explicit deployment input and must not load ignored operational pricing.'
    Assert-Phase ($callerCostQuery -match 'tolower\(tostring\(Properties\["deployment_name"\]\)\)' -and
        $callerCostQuery -match 'PromptTokens - CachedPromptTokens' -and
        $callerCostQuery -match 'todouble\(CachedPromptTokens\) \* CachedInputUsdPerMillion' -and
        $callerCostQuery -match 'todouble\(CompletionTokens\) \* OutputUsdPerMillion') 'Cached prompt tokens must be subtracted from prompt tokens and priced at the cached rate without double-counting.'
    Assert-Phase ($workbookRaw.Contains('CallerName, CallerDisplay') -and
        $workbookRaw.Contains('hash_sha256')) 'Caller preview must retain the caller name and pseudonymous caller reference used by the caller detail table.'
    Assert-Phase (@([regex]::Matches($callerCostQuery, 'CallerName = arg_max')).Count -eq 1 -and
        ($workbookTemplate.variables.callerQueryTemplate -match 'CallerName = arg_max') -and
        @([regex]::Matches($callerCostQuery, 'CallerName = iff\(isnotempty\(CallerName\), CallerName, CallerId\)')).Count -eq 1 -and
        ($workbookTemplate.variables.callerQueryTemplate -match 'CallerName = iff\(isnotempty\(CallerName\), CallerName, CallerId\)')) 'Caller tables must select the newest UPN and retain the stable subject only as a fallback for callers with no UPN telemetry.'
    Assert-Phase (-not ($workbookTemplate.variables.summaryQuery).Contains('ReferenceEquivalentUsd') -and
        -not ($workbookTemplate.variables.callerQuery).Contains('ReferenceEquivalentUsd')) 'Reference-cost-equivalent accounting is isolated to the per-caller preview and does not change group or general caller summaries.'

    $digestCompiled=Join-Path $temporary 'digest.json'
    & $BicepExecutable build (Join-Path $root 'infra\group-usage-digest.bicep') --outfile $digestCompiled
    if($LASTEXITCODE -ne 0){throw 'Digest Bicep compile failed.'}
    $digestTemplate=Get-Content -LiteralPath $digestCompiled -Raw | ConvertFrom-Json
    foreach($name in @('digestEnabled','grantQueryAccess','mailSendingEnabled','nativeAlertsEnabled')){
        $parameter=$digestTemplate.parameters.PSObject.Properties[$name].Value
        Assert-Phase ($parameter.defaultValue -eq $false) "$name must default off."
    }
    $digestResources=@(Get-PhaseResources $digestTemplate)
    $workflow=@($digestResources | Where-Object type -CEQ 'Microsoft.Logic/workflows')[0]
    Assert-Phase ($null -ne $workflow) 'Phase 2 must include a Logic App workflow.'
    Assert-Phase ($workflow.properties.state -ceq 'Disabled' -and $workflow.identity.type -ceq 'UserAssigned') 'Digest workflow must be disabled and managed-identity only.'
    $workflowText=ConvertTo-Json -InputObject $workflow.properties.definition -Depth 80 -Compress
    Assert-Phase ($workflowText.Contains('Recurrence') -and $workflowText.Contains('Eastern Standard Time')) 'Digest must preserve the named Eastern daily schedule.'
    $digestRaw=Get-Content -LiteralPath $digestCompiled -Raw
    Assert-Phase (($workflowText+$digestRaw).Contains('api.loganalytics.us') -and ($workflowText+$digestRaw).Contains('graph.microsoft.us')) 'Digest must use reviewed Government query and mail audiences.'
    Assert-Phase ($workflowText.Contains('ManagedServiceIdentity') -and -not $workflowText.Contains('az ') -and -not $workflowText.Contains('pwsh')) 'No CLI or PowerShell runtime is required for phases 1 and 2.'
    Assert-Phase ($workflowText.Contains('mailSendingEnabled')) 'Digest mail must be separately gated.'
    $queryRoles=@($digestResources | Where-Object type -CEQ 'Microsoft.Authorization/roleAssignments')
    Assert-Phase ($queryRoles.Count -ge 1) 'Digest identity must receive workspace query access.'

    $phase3=Get-Content -LiteralPath (Join-Path $root 'infra\group-usage-notifications.bicep') -Raw
    Assert-Phase ($phase3.Contains("jobMode string = 'Disabled'") -and $phase3.Contains('mailSendingEnabled bool = false')) 'Existing phase-3 renderer must remain default off.'

    . (Join-Path $root 'scripts\apim-group-notification-legacy.ps1')
    $legacy=New-ApimNotificationLegacyReview @(
        @{id='/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.App/jobs/synthetic-report-controller';name='synthetic-report-controller';type='Microsoft.App/jobs'},
        @{id='/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.App/jobs/synthetic-report-job';name='synthetic-report-job';type='Microsoft.App/jobs'}
    )
    Assert-Phase ($legacy.deploymentBlocked -and $legacy.legacyCandidateCount -eq 1 -and -not $legacy.deletesPerformed) 'Legacy review must identify the retired job pair but never delete or block the current single job by name.'
    $current=New-ApimNotificationLegacyReview @(@{id='/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.App/jobs/synthetic-report-job';name='synthetic-report-job';type='Microsoft.App/jobs'})
    Assert-Phase (-not $current.deploymentBlocked -and $current.legacyCandidateCount -eq 0) 'The selected single-job renderer must not be misclassified as legacy.'

    Write-Host "Group-usage phase checks passed: $script:checks."
}finally{Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue}
