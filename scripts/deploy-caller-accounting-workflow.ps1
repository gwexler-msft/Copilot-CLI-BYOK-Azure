#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$LogicAppName,
    [Parameter(Mandatory)][string]$WorkspaceCustomerId,
    [Parameter(Mandatory)][string]$ApplicationInsightsResourceId,
    [Parameter(Mandatory)][string]$AppRoleName,
    [Parameter(Mandatory)][string]$ReconcilerIdentityResourceId,
    [Parameter(Mandatory)][string]$LedgerBlobEndpoint,
    [Parameter(Mandatory)][string]$FoundryResourceId,
    [string]$RateSnapshotPath,
    [string]$OutputZipPath,
    [switch]$Deploy,
    [switch]$EnableWorkflow,
    [switch]$EnableReceiptWrites,
    [switch]$IncludeManagedIdentityProbe,
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName = 'AzureUSGovernment',
    [Parameter(Mandatory)][int]$CallerMonthlyUsdTarget,
    [Parameter(Mandatory)][string]$CostManagementScope
)

$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$templateRoot=Join-Path $root 'infra\logic-apps\caller-accounting'
$hostTemplate=Join-Path $templateRoot 'host.template'
$workflowName='callerAccountingReconciliation'
$workflowTemplate=Join-Path $templateRoot 'callerAccountingReconciliation\workflow.template'
$logAnalyticsAudience = if ($CloudName -ceq 'AzureUSGovernment') { 'https://api.loganalytics.us' } else { 'https://api.loganalytics.io' }
$logAnalyticsBase = "$logAnalyticsAudience/v1"
$armAudience = if ($CloudName -ceq 'AzureUSGovernment') { 'https://management.usgovcloudapi.net' } else { 'https://management.azure.com' }
if(-not $OutputZipPath){$OutputZipPath=Join-Path ([IO.Path]::GetTempPath()) 'caller-accounting-workflow.zip'}
if(-not $OutputZipPath.EndsWith('.zip',[StringComparison]::OrdinalIgnoreCase)){throw 'OutputZipPath must end in .zip.'}
if(-not $LedgerBlobEndpoint.EndsWith('/')){$LedgerBlobEndpoint += '/'}
if($EnableReceiptWrites -and -not $EnableWorkflow){throw 'Receipt writes cannot be enabled while the workflow is disabled.'}
if($EnableWorkflow){throw 'Workflow activation is intentionally not implemented by this collection-only deployment script.'}
if($Deploy -and [string]::IsNullOrWhiteSpace($RateSnapshotPath)){throw 'A reviewed rate snapshot path is required for deployment packaging; no implicit production file is allowed.'}

$temporary=[IO.Directory]::CreateTempSubdirectory('caller-accounting-package-').FullName
try{
    Copy-Item -LiteralPath $hostTemplate -Destination (Join-Path $temporary 'host.json')
    $workflowDirectory=Join-Path $temporary $workflowName
    New-Item -ItemType Directory -Path $workflowDirectory | Out-Null

    $workflowText=Get-Content -LiteralPath $workflowTemplate -Raw
    $workflow=$workflowText.Replace('__BYOK_LOG_ANALYTICS_BASE__',$logAnalyticsBase).Replace('__BYOK_LOG_ANALYTICS_AUDIENCE__',$logAnalyticsAudience).Replace('__BYOK_ARM_AUDIENCE__',$armAudience) | ConvertFrom-Json
    $roleValue=$AppRoleName.Replace("'","''")
    $resourceValue=$ApplicationInsightsResourceId.Replace("'","''")
    $rateSnapshotId='not-supplied'
    $rateSnapshotAsOf="1970-01-01"
    $rateRows=''
    if(-not [string]::IsNullOrWhiteSpace($RateSnapshotPath)){
        $rateSnapshot=Get-Content -LiteralPath $RateSnapshotPath -Raw | ConvertFrom-Json
        if(-not $rateSnapshot.models -or -not $rateSnapshot.observedMonth -or -not $rateSnapshot.asOfDateUtc){throw 'The reviewed rate snapshot must contain models, observedMonth, and asOfDateUtc.'}
        $rateRows=@($rateSnapshot.models | ForEach-Object {
            '"' + $_.model.Replace('"','\"') + '", ' + $_.uncachedInputUsdPerMillion + ', ' + $_.cachedInputUsdPerMillion + ', ' + $_.outputUsdPerMillion + ', ' + $(if($_.costManagementAllocationFactor){$_.costManagementAllocationFactor}else{'1.0'})
        }) -join ",`n"
        $rateSnapshotId="$($rateSnapshot.observedMonth)-$($rateSnapshot.asOfDateUtc)"
        $rateSnapshotAsOf=$rateSnapshot.asOfDateUtc
    }
    $usageQuery=@"
let ReferenceRates = datatable(Model:string, UncachedInputUsdPerMillion:real, CachedInputUsdPerMillion:real, OutputUsdPerMillion:real, CostManagementAllocationFactor:real) [
$rateRows
];
let RateSnapshotAsOf = todatetime("$rateSnapshotAsOf");
let AllocationSnapshotFresh = datetime_diff("day", startofday(now()), RateSnapshotAsOf) between (0 .. 3);
let Usage = AppMetrics
| where _ResourceId =~ @'$resourceValue' and AppRoleName == @'$roleValue'
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Prompt Cached Tokens", "Completion Tokens", "Completion Reasoning Tokens")
| extend Tier = tostring(Properties["tier"]), Model = tolower(tostring(Properties["deployment_name"])),
         CallerKey = tostring(Properties["developer_oid"]), CallerName = tostring(Properties["developer_upn"]),
         ExplicitAuthMethod = tostring(Properties["auth_method"]), Metric = Name
| extend AuthMethod = iff(isnotempty(ExplicitAuthMethod), ExplicitAuthMethod,
                        iff(CallerKey startswith "byok-" or CallerKey startswith "vscode-", "subscriptionKey", "entraJwt"))
| where isnotempty(Tier)
| summarize PromptTokens = sumif(Sum, Metric == "Prompt Tokens"),
            CachedPromptTokens = sumif(Sum, Metric == "Prompt Cached Tokens"),
            CompletionTokens = sumif(Sum, Metric == "Completion Tokens"),
            ReasoningCompletionTokens = sumif(Sum, Metric == "Completion Reasoning Tokens"),
            InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0),
            ObservedMetrics = make_set(Metric),
            CallerName = arg_max(iff(isnotempty(CallerName) and CallerName != CallerKey, CallerName, ""), TimeGenerated)
            by Tier, CallerKey, AuthMethod, Model;
let GroupRows = Usage
| summarize PromptTokens = sum(PromptTokens), CachedPromptTokens = sum(CachedPromptTokens),
            CompletionTokens = sum(CompletionTokens), ReasoningCompletionTokens = sum(ReasoningCompletionTokens),
            InvalidValues = sum(InvalidValues) by Tier
| project row_kind = "group", period = format_datetime(now(), "yyyy-MM"), tier = Tier,
          caller_key = "", caller_name = "", auth_method = "", model = "", prompt_tokens = tolong(PromptTokens),
          cached_prompt_tokens = tolong(CachedPromptTokens), completion_tokens = tolong(CompletionTokens),
          reasoning_completion_tokens = tolong(ReasoningCompletionTokens), invalid_values = tolong(InvalidValues),
          cached_metric_observed = true;
let CallerModelRows = Usage
| where isnotempty(CallerKey) and AuthMethod in ("subscriptionKey", "entraJwt", "oktaJwt")
| extend CachedMetricObserved = set_has_element(ObservedMetrics, "Prompt Cached Tokens"),
         CachedExceedsPrompt = CachedPromptTokens > PromptTokens,
         UncachedPromptTokens = iff(CachedPromptTokens > PromptTokens, PromptTokens, PromptTokens - CachedPromptTokens)
| lookup kind=leftouter ReferenceRates on Model
| extend RateCovered = isnotnull(UncachedInputUsdPerMillion) and isnotnull(CachedInputUsdPerMillion) and isnotnull(OutputUsdPerMillion)
| extend ReferenceEquivalentUsd = iff(RateCovered and CachedMetricObserved and not(CachedExceedsPrompt) and InvalidValues == 0,
           (todouble(UncachedPromptTokens) * UncachedInputUsdPerMillion + todouble(CachedPromptTokens) * CachedInputUsdPerMillion + todouble(CompletionTokens) * OutputUsdPerMillion) / 1000000.0,
           real(null))
| extend AllocatedActualUsd = iff(isnotnull(ReferenceEquivalentUsd) and isnotnull(CostManagementAllocationFactor) and CostManagementAllocationFactor > 0 and AllocationSnapshotFresh,
           ReferenceEquivalentUsd * CostManagementAllocationFactor, real(null));
let ModelRows = CallerModelRows
| summarize PromptTokens = sum(PromptTokens), CachedPromptTokens = sum(CachedPromptTokens),
            UncachedPromptTokens = sum(UncachedPromptTokens), CompletionTokens = sum(CompletionTokens),
            ReasoningCompletionTokens = sum(ReasoningCompletionTokens), ReferenceEquivalentUsd = sum(ReferenceEquivalentUsd),
            InvalidMetricRows = sum(InvalidValues), CachedOverageRows = countif(CachedExceedsPrompt),
            MissingRateRows = countif(not(RateCovered)), MissingCachedMetricRows = countif(not(CachedMetricObserved))
            by Model
| project row_kind = "model", period = format_datetime(now(), "yyyy-MM"), tier = "", caller_key = "", caller_name = "",
          auth_method = "", model = "", models = pack_array(Model), prompt_tokens = tolong(PromptTokens),
          cached_prompt_tokens = tolong(CachedPromptTokens), uncached_prompt_tokens = tolong(UncachedPromptTokens),
          completion_tokens = tolong(CompletionTokens), reasoning_completion_tokens = tolong(ReasoningCompletionTokens),
          total_tokens = tolong(PromptTokens + CompletionTokens), reference_equivalent_usd = round(todouble(ReferenceEquivalentUsd), 4),
          allocated_actual_usd = real(null), monthly_usd_target = real(null), cost_target_utilization_percent = real(null),
          allocated_actual_target_utilization_percent = real(null), allocation_snapshot_as_of = RateSnapshotAsOf,
          allocation_freshness_days = datetime_diff("day", startofday(now()), RateSnapshotAsOf),
          reconciliation_coverage = "Cost Management candidate requires approval",
          would_block = bool(null), coverage = case(InvalidMetricRows > 0 or CachedOverageRows > 0, "Invalid token metrics",
                                                  MissingRateRows > 0, "Partial - reference model rate missing",
                                                  MissingCachedMetricRows > 0, "Partial - cached metric missing",
                                                  "Model reference complete"), rate_snapshot = "$rateSnapshotId",
          generated_at = now();
let CallerRows = CallerModelRows
| summarize Models = make_set(Model), PromptTokens = sum(PromptTokens), CachedPromptTokens = sum(CachedPromptTokens),
            UncachedPromptTokens = sum(UncachedPromptTokens), CompletionTokens = sum(CompletionTokens),
            ReasoningCompletionTokens = sum(ReasoningCompletionTokens), TotalTokens = sum(PromptTokens + CompletionTokens),
            ReferenceEquivalentUsd = sum(ReferenceEquivalentUsd), AllocatedActualUsd = sum(AllocatedActualUsd), InvalidMetricRows = sum(InvalidValues),
            CachedOverageRows = countif(CachedExceedsPrompt), MissingRateRows = countif(not(RateCovered)),
            MissingCachedMetricRows = countif(not(CachedMetricObserved)), CallerName = take_any(CallerName)
            by Tier, CallerKey, AuthMethod
| extend CallerName = iff(isnotempty(CallerName), CallerName, CallerKey),
         Coverage = case(InvalidMetricRows > 0 or CachedOverageRows > 0, "Invalid token metrics",
                         MissingRateRows > 0, "Partial - reference model rate missing",
                         MissingCachedMetricRows > 0, "Partial - cached metric missing",
                         not(AllocationSnapshotFresh), "Partial - allocation snapshot older than 3 days",
                         isnull(AllocatedActualUsd), "Partial - allocated actual unavailable",
                         "Allocated actual complete"),
         MonthlyUsdTarget = $CallerMonthlyUsdTarget
| extend CostTargetUtilizationPercent = iff(ReferenceEquivalentUsd > 0, round(100.0 * ReferenceEquivalentUsd / MonthlyUsdTarget, 2), real(null)),
         AllocatedActualTargetUtilizationPercent = iff(Coverage == "Allocated actual complete", round(100.0 * AllocatedActualUsd / MonthlyUsdTarget, 2), real(null)),
         WouldBlock = Coverage == "Allocated actual complete" and AllocatedActualUsd >= MonthlyUsdTarget
| project row_kind = "caller", period = format_datetime(now(), "yyyy-MM"), tier = Tier,
          caller_key = CallerKey, caller_name = CallerName, auth_method = AuthMethod, models = Models,
          prompt_tokens = tolong(PromptTokens), cached_prompt_tokens = tolong(CachedPromptTokens),
          uncached_prompt_tokens = tolong(UncachedPromptTokens), completion_tokens = tolong(CompletionTokens),
          reasoning_completion_tokens = tolong(ReasoningCompletionTokens), total_tokens = tolong(TotalTokens),
          reference_equivalent_usd = round(todouble(ReferenceEquivalentUsd), 4), allocated_actual_usd = round(todouble(AllocatedActualUsd), 4),
          monthly_usd_target = MonthlyUsdTarget, cost_target_utilization_percent = CostTargetUtilizationPercent,
          allocated_actual_target_utilization_percent = AllocatedActualTargetUtilizationPercent,
          allocation_snapshot_as_of = RateSnapshotAsOf, allocation_freshness_days = datetime_diff("day", startofday(now()), RateSnapshotAsOf),
          reconciliation_coverage = "Proportional Cost Management allocation", would_block = WouldBlock, coverage = Coverage;
union GroupRows, ModelRows, CallerRows
| project payload = bag_pack("kind", row_kind, "period", period, "tier", tier,
                            "caller_key", caller_key, "caller_name", caller_name, "auth_method", auth_method, "models", models,
                            "prompt_tokens", prompt_tokens, "cached_prompt_tokens", cached_prompt_tokens,
                            "uncached_prompt_tokens", uncached_prompt_tokens, "completion_tokens", completion_tokens,
                            "reasoning_completion_tokens", reasoning_completion_tokens, "total_tokens", total_tokens,
                            "reference_equivalent_usd", reference_equivalent_usd, "allocated_actual_usd", allocated_actual_usd,
                            "monthly_usd_target", monthly_usd_target, "cost_target_utilization_percent", cost_target_utilization_percent,
                            "allocated_actual_target_utilization_percent", allocated_actual_target_utilization_percent,
                            "allocation_snapshot_as_of", allocation_snapshot_as_of, "allocation_freshness_days", allocation_freshness_days,
                            "reconciliation_coverage", reconciliation_coverage, "would_block", would_block,
                            "coverage", coverage, "rate_snapshot", "$rateSnapshotId", "generated_at", now())
"@

    $workflow.definition.actions.QueryUsage.inputs.uri="$logAnalyticsBase/workspaces/$WorkspaceCustomerId/query"
    $workflow.definition.actions.QueryUsage.inputs.body.query=$usageQuery
    $workflow.definition.actions.QueryUsage.inputs.authentication.identity=$ReconcilerIdentityResourceId
    $workflow.definition.actions.QueryCostManagement.inputs.uri=(
        "$armAudience$CostManagementScope/providers/Microsoft.CostManagement/query?api-version=2024-08-01"
    )
    $workflow.definition.actions.QueryCostManagement.inputs.body.dataset.filter.dimensions.values=@($FoundryResourceId)
    foreach($action in @('QueryCostManagement','ReadApprovedRates','ReadApprovedOverrides','WriteRateCandidate','WriteCallerUsage','WriteCollectionReceipt')){
        $workflow.definition.actions.$action.inputs.authentication.identity=$ReconcilerIdentityResourceId
    }
    $workflow.definition.actions.ReadApprovedRates.inputs.uri=$LedgerBlobEndpoint+'rates-approved/current.json'
    $workflow.definition.actions.ReadApprovedOverrides.inputs.uri=$LedgerBlobEndpoint+'caller-overrides/current.json'
    $workflow.definition.actions.WriteRateCandidate.inputs.uri=(
        $LedgerBlobEndpoint + "rates-candidates/@{formatDateTime(utcNow(),'yyyy-MM')}/meter-query-@{formatDateTime(utcNow(),'ddTHHmmss')}.json"
    )
    $workflow.definition.actions.WriteRateCandidate.inputs.body.rate_snapshot=$rateSnapshotId
    $workflow.definition.actions.WriteCallerUsage.inputs.uri=(
        $LedgerBlobEndpoint + "caller-usage/@{formatDateTime(utcNow(),'yyyy-MM')}/usage-@{formatDateTime(utcNow(),'ddTHHmmss')}.json"
    )
    $workflow.definition.actions.WriteCallerUsage.inputs.body.rate_snapshot=$rateSnapshotId
    $workflow.definition.actions.WriteCallerUsage.inputs.body.default_monthly_usd_target=$CallerMonthlyUsdTarget
    $workflow.definition.actions.WriteCollectionReceipt.inputs.uri=(
        $LedgerBlobEndpoint + "reconciliation-receipts/collection/@{formatDateTime(utcNow(),'yyyy-MM/ddTHHmmssfff')}-@{workflow().run.name}.json"
    )
    $workflow.definition.actions.WriteCollectionReceipt.inputs.body.rate_snapshot=$rateSnapshotId
    $workflow | ConvertTo-Json -Depth 80 | Set-Content -LiteralPath (Join-Path $workflowDirectory 'workflow.json') -Encoding utf8NoBOM

    if($IncludeManagedIdentityProbe){
        $probeName='callerAccountingProbe'
        $probeDirectory=Join-Path $temporary $probeName
        New-Item -ItemType Directory -Path $probeDirectory | Out-Null
        $probeText=Get-Content -LiteralPath (Join-Path $templateRoot 'callerAccountingProbe\workflow.template') -Raw
        $probe=$probeText.Replace('__BYOK_LOG_ANALYTICS_BASE__',$logAnalyticsBase).Replace('__BYOK_LOG_ANALYTICS_AUDIENCE__',$logAnalyticsAudience).Replace('__BYOK_ARM_AUDIENCE__',$armAudience) | ConvertFrom-Json
        $probeQuery="AppMetrics | where _ResourceId =~ @'$resourceValue' and AppRoleName == @'$roleValue' | where TimeGenerated >= ago(1h) | summarize RowCount=count()"
        $probe.definition.actions.QueryUsage.inputs.uri="$logAnalyticsBase/workspaces/$WorkspaceCustomerId/query"
        $probe.definition.actions.QueryUsage.inputs.body.query=$probeQuery
        $probe.definition.actions.QueryUsage.inputs.authentication.identity=$ReconcilerIdentityResourceId
        $probe.definition.actions.QueryCostManagement.inputs.uri=(
            "$armAudience$CostManagementScope/providers/Microsoft.CostManagement/query?api-version=2024-08-01"
        )
        $probe.definition.actions.QueryCostManagement.inputs.authentication.identity=$ReconcilerIdentityResourceId
        foreach($action in @('ListApprovedRates','ListApprovedOverrides','WriteProbeReceipt')){
            $probe.definition.actions.$action.inputs.authentication.identity=$ReconcilerIdentityResourceId
        }
        $probe.definition.actions.ListApprovedRates.inputs.uri=(
            $LedgerBlobEndpoint + 'rates-approved?restype=container&comp=list&maxresults=5'
        )
        $probe.definition.actions.ListApprovedOverrides.inputs.uri=(
            $LedgerBlobEndpoint + 'caller-overrides?restype=container&comp=list&maxresults=5'
        )
        $probe.definition.actions.WriteProbeReceipt.inputs.uri=(
            $LedgerBlobEndpoint + "reconciliation-receipts/probe/@{formatDateTime(utcNow(),'yyyy-MM/ddTHHmmssfff')}-@{workflow().run.name}.json"
        )
        $probe | ConvertTo-Json -Depth 80 | Set-Content -LiteralPath (Join-Path $probeDirectory 'workflow.json') -Encoding utf8NoBOM
    }

    $outputDirectory=Split-Path -Parent $OutputZipPath
    if(-not (Test-Path -LiteralPath $outputDirectory)){New-Item -ItemType Directory -Path $outputDirectory | Out-Null}
    if(Test-Path -LiteralPath $OutputZipPath){Remove-Item -LiteralPath $OutputZipPath -Force}
    Compress-Archive -Path (Join-Path $temporary '*') -DestinationPath $OutputZipPath -CompressionLevel Optimal
    Write-Output $OutputZipPath

    if($Deploy){
        $flowStateSetting="Workflows.$workflowName.FlowState=Disabled"
        $settings=@($flowStateSetting,'SCM_DO_BUILD_DURING_DEPLOYMENT=false')
        if($IncludeManagedIdentityProbe){$settings += 'Workflows.callerAccountingProbe.FlowState=Disabled'}
        az webapp config appsettings set --resource-group $ResourceGroupName --name $LogicAppName --settings $settings --output none
        if($LASTEXITCODE -ne 0){throw 'Failed to keep the Standard workflows disabled before ZIP deployment.'}
        az functionapp deployment source config-zip --resource-group $ResourceGroupName --name $LogicAppName --src $OutputZipPath --build-remote false --output none
        if($LASTEXITCODE -ne 0){throw 'Standard Logic App ZIP deployment failed.'}
        Write-Output 'Deployed disabled collection workflow package; receipt writes remain disabled.'
    }
}
finally{
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
