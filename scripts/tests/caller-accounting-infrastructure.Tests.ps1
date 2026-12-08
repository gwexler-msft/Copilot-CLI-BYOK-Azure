#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference='Stop'
$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$temporary=[IO.Directory]::CreateTempSubdirectory('caller-accounting-').FullName
$script:checks=0

function Assert-Accounting([bool]$Condition,[string]$Message){
    $script:checks++
    if(-not $Condition){throw $Message}
}
function Get-AccountingResources($Template){
    $resources=if($Template.resources -is [Collections.IDictionary]){@($Template.resources.Values)}elseif($Template.resources -is [pscustomobject]){@($Template.resources.PSObject.Properties.Value)}else{@($Template.resources)}
    foreach($resource in $resources){
        $resource
        if($resource.type -ceq 'Microsoft.Resources/deployments' -and $resource.properties.template){Get-AccountingResources $resource.properties.template}
    }
}

try{
    $compiled=@{}
    foreach($name in @('caller-accounting-infrastructure','modules\caller-accounting-storage','modules\caller-accounting-logic-app-host')){
        $output=Join-Path $temporary (($name -replace '\\','-') + '.json')
        & $BicepExecutable build (Join-Path $root ('infra\' + $name + '.bicep')) --outfile $output
        if($LASTEXITCODE -ne 0){throw "Bicep compile failed for $name."}
        $compiled[$name]=Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
    }

    $top=$compiled['caller-accounting-infrastructure']
    Assert-Accounting ($top.parameters.deployLedger.defaultValue -eq $false) 'Ledger deployment must default off.'
    Assert-Accounting ($top.parameters.deployLogicAppHost.defaultValue -eq $false) 'Logic App host deployment must default off.'

    $ledger=$compiled['modules\caller-accounting-storage']
    $ledgerResources=@(Get-AccountingResources $ledger)
    $account=@($ledgerResources | Where-Object type -CEQ 'Microsoft.Storage/storageAccounts')[0]
    Assert-Accounting ($null -ne $account) 'Ledger module must create a Storage account when enabled.'
    Assert-Accounting ($ledger.parameters.enabled.defaultValue -eq $false) 'Ledger module must default off.'
    Assert-Accounting ($account.properties.publicNetworkAccess -ceq 'Disabled') 'Ledger public network access must be disabled.'
    Assert-Accounting ($account.properties.allowSharedKeyAccess -eq $false) 'Ledger shared-key access must be disabled.'
    Assert-Accounting ($account.properties.defaultToOAuthAuthentication -eq $true) 'Ledger must default to OAuth authentication.'
    Assert-Accounting ($account.properties.allowBlobPublicAccess -eq $false) 'Ledger blob public access must be disabled.'
    Assert-Accounting ($account.properties.allowCrossTenantReplication -eq $false) 'Ledger cross-tenant replication must be disabled.'
    Assert-Accounting ($account.properties.supportsHttpsTrafficOnly -eq $true) 'Ledger must require HTTPS.'
    Assert-Accounting ($account.properties.networkAcls.defaultAction -ceq 'Deny') 'Ledger network default action must be deny.'
    Assert-Accounting ($account.properties.minimumTlsVersion -ceq 'TLS1_2') 'Ledger must require TLS 1.2.'

    $containerNames=@($ledger.variables.containerNames)
    $containerLoops=@($ledgerResources | Where-Object type -CEQ 'Microsoft.Storage/storageAccounts/blobServices/containers')
    Assert-Accounting ($containerLoops.Count -eq 1 -and $containerLoops[0].copy.count -eq "[length(variables('containerNames'))]") 'Ledger containers must be generated from the reviewed container list.'
    foreach($name in @('rates-candidates','rates-approved','caller-usage','caller-overrides','reconciliation-receipts')){
        Assert-Accounting ($containerNames -contains $name) "Ledger must create the $name container."
    }
    $blobService=@($ledgerResources | Where-Object type -CEQ 'Microsoft.Storage/storageAccounts/blobServices')[0]
    Assert-Accounting ($blobService.properties.deleteRetentionPolicy.enabled -eq $true) 'Ledger blob soft delete must be enabled.'
    Assert-Accounting ($blobService.properties.containerDeleteRetentionPolicy.enabled -eq $true) 'Ledger container soft delete must be enabled.'
    Assert-Accounting (@($ledgerResources | Where-Object type -CEQ 'Microsoft.Network/privateEndpoints').Count -eq 1) 'Ledger must have exactly one Blob private endpoint.'
    Assert-Accounting (@($ledgerResources | Where-Object type -CEQ 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups').Count -eq 0) 'Ledger must not create private DNS zone groups.'
    Assert-Accounting (@($ledgerResources | Where-Object type -CEQ 'Microsoft.Authorization/roleAssignments').Count -eq 0) 'Ledger deployment must leave RBAC to owners.'

    $logicHost=$compiled['modules\caller-accounting-logic-app-host']
    $hostResources=@(Get-AccountingResources $logicHost)
    Assert-Accounting ($logicHost.parameters.enabled.defaultValue -eq $false) 'Logic App host module must default off.'
    $plan=@($hostResources | Where-Object type -CEQ 'Microsoft.Web/serverfarms')[0]
    $site=@($hostResources | Where-Object type -CEQ 'Microsoft.Web/sites')[0]
    $hostStorage=@($hostResources | Where-Object type -CEQ 'Microsoft.Storage/storageAccounts')[0]
    Assert-Accounting ($plan.sku.tier -ceq 'WorkflowStandard') 'Standard Logic App plan must use WorkflowStandard.'
    $siteRaw=ConvertTo-Json -InputObject $site -Depth 30 -Compress
    Assert-Accounting ($siteRaw.Contains('functionapp,workflowapp,linux') -and $siteRaw.Contains('functionapp,workflowapp')) 'Standard Logic App module must support Linux and Windows workflow apps.'
    Assert-Accounting ($site.properties.publicNetworkAccess -ceq 'Disabled') 'Standard Logic App public network access must be disabled.'
    Assert-Accounting ($site.identity.type -ceq 'UserAssigned') 'Standard Logic App must use the reviewed user-assigned identity.'
    Assert-Accounting ($null -ne $site.properties.virtualNetworkSubnetId) 'Standard Logic App must have a VNet integration subnet.'
    Assert-Accounting ($siteRaw.Contains('vnetRouteAllEnabled') -and $siteRaw.Contains('true')) 'Standard Logic App must route all traffic through VNet integration.'
    Assert-Accounting ($siteRaw.Contains('NODE|22')) 'Standard Logic App Linux fallback must explicitly select the reviewed Node 22 stack.'
    Assert-Accounting ($siteRaw.Contains('WEBSITE_CONTENTOVERVNET')) 'Standard Logic App must route host Storage content access over the VNet.'
    Assert-Accounting ($siteRaw.Contains('WEBSITE_NODE_DEFAULT_VERSION')) 'Standard Logic App must pin a supported Node runtime instead of defaulting to the unavailable Gov Node 10 image.'
    Assert-Accounting ($siteRaw.Contains('SCM_DO_BUILD_DURING_DEPLOYMENT') -and $siteRaw.Contains('false')) 'Standard Logic App ZIP deployment must be content-only.'
    Assert-Accounting ($siteRaw.Contains('~22')) 'Standard Logic App must use the reviewed Node 22 runtime.'
    Assert-Accounting ($hostStorage.properties.publicNetworkAccess -ceq 'Disabled') 'Logic App host Storage public network access must be disabled.'
    $hostEndpointLoops=@($hostResources | Where-Object { $_.type -CEQ 'Microsoft.Network/privateEndpoints' -and $_.copy })
    Assert-Accounting ($hostEndpointLoops.Count -eq 1 -and $hostEndpointLoops[0].copy.count -eq "[length(variables('storageSubresources'))]") 'Logic App host Storage must have copied blob, file, queue, and table private endpoints.'
    foreach($subresource in @('blob','file','queue','table')){
        Assert-Accounting (@($logicHost.variables.storageSubresources) -contains $subresource) "Logic App host Storage endpoint list must include $subresource."
    }
    $nonCopiedHostEndpoints=@($hostResources | Where-Object { $_.type -CEQ 'Microsoft.Network/privateEndpoints' -and -not $_.copy })
    Assert-Accounting ($nonCopiedHostEndpoints.Count -eq 1 -and ($nonCopiedHostEndpoints[0].properties.privateLinkServiceConnections[0].properties.groupIds | Select-Object -First 1) -ceq 'sites') 'Standard Logic App must have a private sites endpoint for private ZIP deployment.'
    Assert-Accounting (@($hostResources | Where-Object type -CEQ 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups').Count -eq 0) 'Logic App host must not create private DNS zone groups.'
    Assert-Accounting (@($hostResources | Where-Object type -CEQ 'Microsoft.Authorization/roleAssignments').Count -eq 0) 'Logic App host deployment must leave RBAC to owners.'

    $hostRaw=Get-Content -LiteralPath (Join-Path $root 'infra\modules\caller-accounting-logic-app-host.bicep') -Raw
    Assert-Accounting ($hostRaw -match 'allowSharedKeyAccess: true') 'The test must acknowledge the separate Standard host Storage shared-key runtime requirement.'
    Assert-Accounting ($hostRaw -notmatch "allowSharedKeyAccess: true[\s\S]*byok-purpose': 'caller-accounting-ledger'") 'Host Storage settings must remain separate from the ledger account.'

    Write-Host "PASS: $script:checks caller-accounting infrastructure checks"
}finally{
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
