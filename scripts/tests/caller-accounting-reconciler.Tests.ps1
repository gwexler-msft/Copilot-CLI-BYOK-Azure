#requires -Version 7.4
[CmdletBinding()]
param()

$ErrorActionPreference='Stop'
$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$template=Join-Path $root 'infra\logic-apps\caller-accounting\callerAccountingReconciliation\workflow.template'
$probeTemplate=Join-Path $root 'infra\logic-apps\caller-accounting\callerAccountingProbe\workflow.template'
$hostTemplate=Join-Path $root 'infra\logic-apps\caller-accounting\host.template'
$deployScript=Join-Path $root 'scripts\deploy-caller-accounting-workflow.ps1'
$temporary=[IO.Directory]::CreateTempSubdirectory('caller-accounting-reconciler-').FullName
$script:checks=0
function Assert-Reconciler([bool]$Condition,[string]$Message){$script:checks++;if(-not $Condition){throw $Message}}
try{
    $workflow=Get-Content -LiteralPath $template -Raw | ConvertFrom-Json
    $probe=Get-Content -LiteralPath $probeTemplate -Raw | ConvertFrom-Json
    Assert-Reconciler ($probe.definition.triggers.manual.type -ceq 'Request') 'Managed-identity probe must use an explicit manual request trigger.'
    foreach($action in @('QueryUsage','QueryCostManagement','ListApprovedRates','ListApprovedOverrides','WriteProbeReceipt','Response')){
        Assert-Reconciler ($null -ne $probe.definition.actions.$action) "Managed-identity probe must include $action."
    }
    Assert-Reconciler ($probe.definition.actions.WriteProbeReceipt.inputs.retryPolicy.type -ceq 'None') 'Probe receipt write must not replay uncertain writes.'
    Assert-Reconciler ($probe.definition.actions.Response.inputs.body.apim_state_touched -eq $false) 'Probe must report that APIM state was not touched.'
    $probeRaw=Get-Content -LiteralPath $probeTemplate -Raw
    Assert-Reconciler ($probeRaw.Contains('rates-approved') -and $probeRaw.Contains('caller-overrides') -and $probeRaw.Contains('reconciliation-receipts/probe')) 'Probe must read approved controls and write one receipt only.'
    Assert-Reconciler (-not $probeRaw.Contains('namedValues') -and -not $probeRaw.Contains('RateCandidates')) 'Probe must not update APIM or write rate candidates.'
    $hostConfig=Get-Content -LiteralPath $hostTemplate -Raw | ConvertFrom-Json
    Assert-Reconciler ($workflow.kind -ceq 'Stateful') 'Standard caller workflow must be stateful.'
    foreach($action in @('ReadApprovedRates','ReadApprovedOverrides','QueryCostManagement','WriteRateCandidate','WriteCallerUsage','WriteCollectionReceipt')){
        Assert-Reconciler ($null -ne $workflow.definition.actions.$action) "Collection workflow must include $action."
    }
    Assert-Reconciler ($workflow.definition.actions.WriteCollectionReceipt.inputs.body.cutoff_enabled -eq $false -and $workflow.definition.actions.WriteCollectionReceipt.inputs.body.apim_state_touched -eq $false) 'Collection workflow must remain observation-only.'
    Assert-Reconciler ($workflow.definition.triggers.fiveMinuteAccountingScan.recurrence.interval -eq 5) 'Workflow recurrence must retain five minutes.'
    Assert-Reconciler ($workflow.definition.triggers.fiveMinuteAccountingScan.runtimeConfiguration.concurrency.runs -eq 1) 'Workflow runs must be serialized.'
    Assert-Reconciler ($workflow.definition.actions.QueryUsage.inputs.authentication.type -ceq 'ManagedServiceIdentity') 'Usage query must use managed identity.'
    Assert-Reconciler ($workflow.definition.actions.QueryUsage.inputs.authentication.audience -ceq '__BYOK_LOG_ANALYTICS_AUDIENCE__') 'Usage query must retain the cloud-selected audience placeholder.'
    Assert-Reconciler ($workflow.definition.actions.WriteCollectionReceipt.inputs.authentication.audience -ceq 'https://storage.azure.com/') 'Collection writes must use the Azure Storage OAuth resource audience, which is valid in Government cloud.'
    Assert-Reconciler ($workflow.definition.actions.WriteCollectionReceipt.inputs.headers.'x-ms-blob-type' -ceq 'BlockBlob') 'Collection receipt must use BlockBlob semantics.'
    Assert-Reconciler ($workflow.definition.actions.WriteCollectionReceipt.inputs.retryPolicy.type -ceq 'None') 'Collection writes must not replay uncertain operations.'
    Assert-Reconciler ($hostConfig.extensionBundle.id -ceq 'Microsoft.Azure.Functions.ExtensionBundle.Workflows') 'Standard host must load the Logic Apps Workflows extension bundle.'

    $templateRaw=Get-Content -LiteralPath $template -Raw
    foreach($placeholder in @('__BYOK_LOG_ANALYTICS_QUERY_URI__','__BYOK_LOG_ANALYTICS_AUDIENCE__','__BYOK_USAGE_QUERY__','__BYOK_RECONCILER_IDENTITY_RESOURCE_ID__','__BYOK_LEDGER_BLOB_ENDPOINT__','__BYOK_ARM_AUDIENCE__')){
        Assert-Reconciler ($templateRaw.Contains($placeholder)) "Workflow template must preserve deployment placeholder $placeholder."
    }
    Assert-Reconciler (-not $templateRaw.Contains('CallerMonthlyCostTargetExceeded') -and -not $templateRaw.Contains('CallerMonthlyTokenQuotaExceeded')) 'Collection workflow must not perform caller eviction.'
    Assert-Reconciler ($templateRaw.Contains('rates-candidates') -and $templateRaw.Contains('caller-usage') -and $templateRaw.Contains('reconciliation-receipts')) 'Collection workflow must write only to candidate, usage, and receipt containers.'
    Assert-Reconciler (-not $templateRaw.Contains('namedValues')) 'Collection workflow must not publish APIM state.'

    $script=Get-Content -LiteralPath $deployScript -Raw
    foreach($term in @('EnableWorkflow','EnableReceiptWrites','FlowState=Disabled','config-zip','--build-remote false','SCM_DO_BUILD_DURING_DEPLOYMENT=false')){
        Assert-Reconciler ($script.Contains($term)) "Deployment script must retain $term."
    }
    Assert-Reconciler ($script.Contains("throw 'Workflow activation is intentionally not implemented by this collection-only deployment script.'")) 'Collection deployment script must reject workflow activation.'
    Assert-Reconciler ($script.Contains('$RateSnapshotPath') -and -not $script.Contains(".operational.json")) 'Packager must require an explicit rate snapshot and must not read ignored production data by default.'
    Assert-Reconciler ($script.Contains('CallerName = arg_max') -and $script.Contains('CallerName = iff(isnotempty(CallerName), CallerName, CallerKey)') -and $script.Contains('startofmonth(now())') -and $script.Contains('developer_oid') -and $script.Contains('developer_upn') -and $script.Contains('caller_name') -and $script.Contains('prompt_tokens') -and $script.Contains('cached_prompt_tokens') -and $script.Contains('reference_equivalent_usd') -and $script.Contains('allocated_actual_usd') -and $script.Contains('allocation_snapshot_as_of') -and $script.Contains('allocation_freshness_days') -and $script.Contains('reconciliation_coverage') -and $script.Contains('monthly_usd_target') -and $script.Contains('would_block') -and $script.Contains('ReferenceRates') -and $script.Contains('AllocatedActualUsd >= MonthlyUsdTarget') -and $script.Contains('between (0 .. 3)')) 'Packager must retain monthly token categories, JWT UPN, model rates, allocation freshness, and allocated-actual cutoff evidence.'
    Assert-Reconciler (-not $script.Contains('roleAssignments')) 'Packager must not assign RBAC.'
    $promotionScript=Get-Content -LiteralPath (Join-Path $root 'scripts\prepare-caller-rate-promotion.ps1') -Raw
    $projectionScript=Get-Content -LiteralPath (Join-Path $root 'scripts\prepare-caller-state-projection.ps1') -Raw
    Assert-Reconciler ($script.Contains('let ModelRows = CallerModelRows') -and $script.Contains('models = pack_array(Model)') -and $workflow.definition.actions.WriteRateCandidate.inputs.body.approval_required -eq $true) 'Recurring collection must emit model-level reference rows and approval-required Cost Management candidates.'
    Assert-Reconciler ($promotionScript.Contains('[switch]$Promote') -and $promotionScript.Contains("if (-not $([char]36)Promote)") -and $promotionScript.Contains('[Parameter(Mandatory)][string]$StorageAccountName') -and $promotionScript.Contains('[Parameter(Mandatory)][string]$ApprovedRatePath') -and $promotionScript.Contains('costManagementAllocationFactor') -and -not $promotionScript.Contains('byok-group-monthly-caller-state')) 'Rate promotion must require explicit controlled inputs, remain dry-run by default, and be incapable of changing caller APIM state.'
    Assert-Reconciler ($projectionScript.Contains('[Parameter(Mandatory)][string]$StorageAccountName') -and $projectionScript.Contains("period = 'disabled'") -and $projectionScript.Contains('blocked = @()') -and $projectionScript.Contains('never writes APIM') -and -not $projectionScript.Contains('Invoke-RestMethod -Method Put')) 'Projection preparation must require explicit storage input, always emit disabled/empty APIM states, and have no APIM write path.'
    $syntheticUsagePath=Join-Path $temporary 'synthetic-caller-usage.json'
    $syntheticRows=@(
        ,@(@{ kind='caller'; coverage='Allocated actual complete'; would_block=$true; auth_method='entraJwt'; caller_key='jwt_candidate' } | ConvertTo-Json -Compress),
        ,@(@{ kind='caller'; coverage='Allocated actual complete'; would_block=$true; auth_method='subscriptionKey'; caller_key='native_candidate' } | ConvertTo-Json -Compress),
        ,@(@{ kind='caller'; coverage='Missing allocation factor'; would_block=$true; auth_method='oktaJwt'; caller_key='incomplete_candidate' } | ConvertTo-Json -Compress)
    )
    @{ rows=$syntheticRows } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $syntheticUsagePath -Encoding utf8NoBOM
    $projectionPath=Join-Path $temporary 'projection.json'
    $projection=& (Join-Path $root 'scripts\prepare-caller-state-projection.ps1') -StorageAccountName synthetic-storage -UsageSnapshotPath $syntheticUsagePath -OutputPath $projectionPath -SimulateEnabled | ConvertFrom-Json
    Assert-Reconciler ($projection.callerRows -eq 3 -and $projection.incompleteRows -eq 1) 'Projection must count caller and incomplete rows explicitly.'
    Assert-Reconciler (-not $projection.enforcementEnabled -and $projection.jwtState.period -ceq 'disabled' -and $projection.jwtState.blocked.Count -eq 0 -and $projection.nativeState.period -ceq 'disabled' -and $projection.nativeState.blocked.Count -eq 0) 'Production projection must remain disabled and empty even during simulation.'
    Assert-Reconciler ($projection.simulation.enforcementEnabled -eq $true -and $projection.simulation.apimWriteAuthorized -eq $false -and $projection.simulation.jwtState.blocked.Count -eq 1 -and $projection.simulation.jwtState.blocked[0] -ceq 'jwt_candidate' -and $projection.simulation.nativeState.blocked[0] -ceq 'native_candidate') 'Simulation must separate JWT and native candidates without authorizing an APIM write.'
    $refreshScript=Get-Content -LiteralPath (Join-Path $root 'scripts\refresh-caller-accounting-workbook.ps1') -Raw
    Assert-Reconciler ($refreshScript.Contains('[switch]$Promote') -and $refreshScript.Contains("if (-not `$Promote)") -and $refreshScript.Contains('[Parameter(Mandatory)][string]$StorageAccountName') -and $refreshScript.Contains('[Parameter(Mandatory)][string]$ResourceGroupName') -and $refreshScript.Contains('Get-FileHash') -and $refreshScript.Contains('group-usage-workbook.bicep') -and $refreshScript.Contains('CallerCutoffChanged = $false') -and -not $refreshScript.Contains('namedValues')) 'Atomic refresh must require explicit controlled inputs, default to dry-run, hash-verify approved rates, redeploy the Workbook and never change caller cutoff/APIM state.'

    $zip=Join-Path $temporary 'workflow.zip'
    & $deployScript -ResourceGroupName synthetic-rg -LogicAppName synthetic-app -WorkspaceCustomerId 00000000-0000-0000-0000-000000000000 -ApplicationInsightsResourceId '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.Insights/components/synthetic' -AppRoleName 'synthetic role' -ReconcilerIdentityResourceId '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.ManagedIdentity/userAssignedIdentities/synthetic' -LedgerBlobEndpoint 'https://synthetic.blob.core.usgovcloudapi.net/' -FoundryResourceId '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.CognitiveServices/accounts/synthetic' -OutputZipPath $zip -IncludeManagedIdentityProbe -CallerMonthlyUsdTarget 100 -CostManagementScope '/subscriptions/synthetic/resourceGroups/synthetic' | Out-Null
    Assert-Reconciler (Test-Path -LiteralPath $zip) 'Packager must produce a ZIP file.'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive=[IO.Compression.ZipFile]::OpenRead($zip)
    try{
        $entries=@($archive.Entries | ForEach-Object FullName)
        Assert-Reconciler ($entries -contains 'host.json') 'Package must contain host.json.'
        Assert-Reconciler ($entries -contains 'callerAccountingReconciliation/workflow.json') 'Package must contain the Standard workflow folder.'
        Assert-Reconciler ($entries -contains 'callerAccountingProbe/workflow.json') 'Package must contain the managed-identity probe workflow when explicitly requested.'
        $workflowEntry=$archive.GetEntry('callerAccountingReconciliation/workflow.json')
        $reader=[IO.StreamReader]::new($workflowEntry.Open())
        try{$packaged=$reader.ReadToEnd() | ConvertFrom-Json}finally{$reader.Dispose()}
        Assert-Reconciler ($packaged.definition.actions.QueryUsage.inputs.uri -ceq 'https://api.loganalytics.us/v1/workspaces/00000000-0000-0000-0000-000000000000/query') 'Package must render the workspace query URI.'
        Assert-Reconciler ($packaged.definition.actions.QueryUsage.inputs.body.query.Contains("synthetic role")) 'Package must render the reviewed AppRoleName.'
        Assert-Reconciler ($packaged.definition.actions.QueryUsage.inputs.body.query.Contains('CallerName = tostring(Properties["developer_upn"])') -and $packaged.definition.actions.QueryUsage.inputs.body.query.Contains('"caller_name", caller_name')) 'Package must retain the token-derived UPN display name separately from the stable caller key.'
        Assert-Reconciler ($packaged.definition.actions.QueryCostManagement.inputs.body.dataset.filter.dimensions.values[0] -ceq '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.CognitiveServices/accounts/synthetic') 'Package must scope Cost Management to the approved Foundry resource.'
        Assert-Reconciler ($packaged.definition.actions.WriteCallerUsage.inputs.body.default_monthly_usd_target -eq 100 -and $packaged.definition.actions.WriteCollectionReceipt.inputs.body.apim_state_touched -eq $false) 'Packaged collection must use the explicitly supplied reference target and never touch APIM.'
        Assert-Reconciler ($packaged.definition.actions.QueryUsage.inputs.authentication.identity.Contains('/userAssignedIdentities/synthetic')) 'Package must render the reconciler identity.'
        Assert-Reconciler (-not (($packaged | ConvertTo-Json -Depth 100 -Compress) -cmatch '__BYOK_[A-Z0-9_]+__')) 'Packaged collection workflow must not retain unresolved deployment placeholders.'
        $probeEntry=$archive.GetEntry('callerAccountingProbe/workflow.json')
        $probeReader=[IO.StreamReader]::new($probeEntry.Open())
        try{$packagedProbe=$probeReader.ReadToEnd() | ConvertFrom-Json}finally{$probeReader.Dispose()}
        Assert-Reconciler ($packagedProbe.definition.actions.QueryCostManagement.inputs.uri.Contains('/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.CostManagement/query')) 'Probe must render the reviewed Cost Management scope.'
        Assert-Reconciler ($packagedProbe.definition.actions.WriteProbeReceipt.inputs.uri.Contains('reconciliation-receipts/probe/')) 'Probe must restrict writes to the probe receipt path.'
        Assert-Reconciler ($packagedProbe.definition.actions.Response.inputs.body.apim_state_touched -eq $false) 'Probe must certify that APIM state was untouched.'
        Assert-Reconciler (-not (($packagedProbe | ConvertTo-Json -Depth 100 -Compress) -cmatch '__BYOK_[A-Z0-9_]+__')) 'Packaged probe must not retain unresolved deployment placeholders.'
    }finally{$archive.Dispose()}

    $commercialZip=Join-Path $temporary 'commercial-workflow.zip'
    & $deployScript -ResourceGroupName synthetic-rg -LogicAppName synthetic-app -WorkspaceCustomerId 00000000-0000-0000-0000-000000000000 -ApplicationInsightsResourceId '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.Insights/components/synthetic' -AppRoleName 'synthetic role' -ReconcilerIdentityResourceId '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.ManagedIdentity/userAssignedIdentities/synthetic' -LedgerBlobEndpoint 'https://synthetic.blob.core.windows.net/' -FoundryResourceId '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.CognitiveServices/accounts/synthetic' -OutputZipPath $commercialZip -CallerMonthlyUsdTarget 100 -CostManagementScope '/subscriptions/synthetic/resourceGroups/synthetic' -CloudName AzureCloud | Out-Null
    $commercialArchive=[IO.Compression.ZipFile]::OpenRead($commercialZip)
    try{
        $commercialReader=[IO.StreamReader]::new($commercialArchive.GetEntry('callerAccountingReconciliation/workflow.json').Open())
        try{$commercial=$commercialReader.ReadToEnd() | ConvertFrom-Json}finally{$commercialReader.Dispose()}
        Assert-Reconciler ($commercial.definition.actions.QueryUsage.inputs.uri.StartsWith('https://api.loganalytics.io/')) 'Commercial package must use the Commercial Log Analytics endpoint.'
        Assert-Reconciler ($commercial.definition.actions.QueryCostManagement.inputs.uri.StartsWith('https://management.azure.com/')) 'Commercial package must use the Commercial ARM endpoint.'
    }finally{$commercialArchive.Dispose()}

    try{
        & $deployScript -ResourceGroupName synthetic-rg -LogicAppName synthetic-app -WorkspaceCustomerId x -ApplicationInsightsResourceId x -AppRoleName x -ReconcilerIdentityResourceId x -LedgerBlobEndpoint 'https://synthetic.blob.core.usgovcloudapi.net/' -FoundryResourceId '/subscriptions/synthetic/resourceGroups/synthetic/providers/Microsoft.CognitiveServices/accounts/synthetic' -OutputZipPath (Join-Path $temporary 'bad.zip') -EnableWorkflow -CallerMonthlyUsdTarget 100 -CostManagementScope '/subscriptions/synthetic/resourceGroups/synthetic' | Out-Null
        throw 'Activation attempt unexpectedly succeeded.'
    }catch{
        Assert-Reconciler ($_.Exception.Message -match 'intentionally not implemented') 'Package must reject workflow activation with a controlled error.'
    }

    Write-Host "PASS: $script:checks caller-accounting reconciler checks"
}finally{
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
