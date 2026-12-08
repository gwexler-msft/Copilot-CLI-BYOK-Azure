#requires -Version 7.6
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference='Stop'
$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$temp=Join-Path $root ('.tools\acr-pool-source-tests\'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($temp)
$script:checks=0
function Assert-PoolSource([bool]$Condition,[string]$Message){$script:checks++;if(-not $Condition){throw $Message}}
try{
    & $BicepExecutable build (Join-Path $root 'infra\modules\register-acr.bicep') --outfile (Join-Path $temp 'acr.json')
    if($LASTEXITCODE-ne0){throw 'Optional ACR module failed compilation.'}
    $t=Get-Content -LiteralPath (Join-Path $temp 'acr.json') -Raw|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
    Assert-PoolSource ($t.parameters.agentPoolConfig.defaultValue.mode -ceq 'Disabled' -and -not $t.parameters.privateNetworking.defaultValue -and $t.parameters.deployRbac.defaultValue) 'Existing ACR public/Standard/RBAC defaults and pool opt-out must remain unchanged.'
    Assert-PoolSource ($t.variables.poolEnabled.Contains("'Disabled'") -and $t.variables.effectivePrivateNetworking.Contains('privateNetworking')) 'Disabled pool must preserve legacy network selection; selected mode is explicit PrivatePremium.'
    $res=@(if($t.resources-is[Collections.IDictionary]){$t.resources.Values}else{$t.resources})
    $acr=@($res|Where-Object type -CEQ 'Microsoft.ContainerRegistry/registries')[0]
    Assert-PoolSource (-not $acr.properties.adminUserEnabled -and $acr.sku.name.Contains("'Premium', 'Standard'") -and $acr.properties.publicNetworkAccess.Contains("'Disabled', 'Enabled'")) 'Registry defaults/credential policy must not change when pool is disabled.'
    $pool=@($res|Where-Object{$_.type-ceq'Microsoft.Resources/deployments' -and $_.name-ceq'register-acr-agent-pool'})[0]
    Assert-PoolSource ($pool.condition.Contains('poolEnabled') -and $pool.properties.parameters.phase.Contains("createObject('value', 'Create')") -and $pool.properties.parameters.phase.Contains("createObject('value', 'Idle')")) 'Only explicit pool mode deploys it; create and existing-idle states remain distinct.'
    $nested=$pool.properties.template
    $nestedResources=@(if($nested.resources-is[Collections.IDictionary]){$nested.resources.Values}else{$nested.resources})
    $agent=@($nestedResources|Where-Object type -CEQ 'Microsoft.ContainerRegistry/registries/agentPools')[0]
    Assert-PoolSource ($agent.properties.tier-ceq"[parameters('tier')]" -and $nested.parameters.tier.defaultValue-ceq'S1' -and
        $nested.parameters.tier['$ref']-ceq'#/definitions/acrAgentPoolTier' -and ($nested.definitions.acrAgentPoolTier.allowedValues -join ',')-ceq'S1,S2,S3' -and $agent.properties.os-ceq'Linux' -and $agent.properties['count'].Contains("'Create'), 1, 0")) 'Create needs one initial agent; idle permits zero; explicit standard tier must render while S1 remains the default.'
    Assert-PoolSource ($pool.properties.parameters.tier.Contains('CreatePrivateStandard') -and $pool.properties.parameters.tier.Contains('IdlePrivateStandard') -and $pool.properties.parameters.tier.Contains("parameters('agentPoolConfig').tier") -and $pool.properties.parameters.tier.Contains("'S1'")) 'Shared registry creation must pass the selected standard tier and preserve legacy S1.'
    Assert-PoolSource (@($nestedResources|Where-Object{$_.type-match'Microsoft.Compute|roleAssignments|privateEndpoints'}).Count-eq0) 'Pool module must not add customer VM, role or network resources.'
    $selections=@(@{mode='Disabled';tier=''},@{mode='CreatePrivateS1';tier='S1'},@{mode='IdlePrivateS1';tier='S1'})
    foreach($tier in @('S1','S2','S3')){
        foreach($mode in @('CreatePrivateStandard','IdlePrivateStandard')){$selections+=@(@{mode=$mode;tier=$tier})}
    }
    foreach($selection in $selections){
        $mode=$selection.mode;$tier=$selection.tier
        foreach($environment in @('gov-dev','gov-test','gov-uat')){
            $body="using '../../../infra/modules/register-acr.bicep'`nparam envName = '$environment'`nparam suffix = 'abcdef'`nparam location = 'usgovvirginia'`n"
            if($mode-ceq'Disabled'){$body+="param agentPoolConfig = { mode: 'Disabled' }`n"}
            else{
                $tierField=if($mode.EndsWith('Standard')){"tier: '$tier', "}else{''}
                $body+="param agentPoolConfig = { mode: '$mode', $tierField registryMode: 'PrivatePremium', name: 'fixturepool', agentSubnetResourceId: '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/fixture/providers/Microsoft.Network/virtualNetworks/fixture/subnets/build', registryPrivateEndpointSubnetResourceId: '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/fixture/providers/Microsoft.Network/virtualNetworks/fixture/subnets/pe' }`n"
            }
            $path=Join-Path $temp ($environment+'-'+$mode+'-'+$tier+'.bicepparam');[IO.File]::WriteAllText($path,$body)
            $output=Join-Path $temp ($environment+'-'+$mode+'-'+$tier+'.json')
            & $BicepExecutable build-params $path --outfile $output
            if($LASTEXITCODE-ne0){throw 'Valid DEV/TEST/UAT pool selection failed parameter/type rendering.'}
            $p=Get-Content -LiteralPath $output -Raw|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
            Assert-PoolSource ($p.parameters.envName.value-ceq$environment -and $p.parameters.agentPoolConfig.value.mode-ceq$mode) 'Environment and reviewed create/idle selection must render exactly.'
            if($mode.EndsWith('Standard')){Assert-PoolSource ($p.parameters.agentPoolConfig.value.tier-ceq$tier) 'Explicit standard tier must survive every DEV/TEST/UAT parameter render.'}
        }
    }
    foreach($tier in @('S1','S2','S3')){
        $path=Join-Path $temp ('focused-'+$tier+'.bicepparam')
        [IO.File]::WriteAllText($path,("using '../../../infra/modules/acr-agent-pool.bicep'`nparam registryName = 'fixtureacr'`nparam location = 'usgovvirginia'`nparam poolName = 'fixturepool'`nparam subnetResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/fixture/providers/Microsoft.Network/virtualNetworks/fixture/subnets/build'`nparam phase = 'Create'`nparam tier = '$tier'`n"))
        $output=Join-Path $temp ('focused-'+$tier+'.json')
        & $BicepExecutable build-params $path --outfile $output
        if($LASTEXITCODE-ne0){throw 'Focused pool module rejected a supported standard tier.'}
        $p=Get-Content -LiteralPath $output -Raw|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
        Assert-PoolSource ($p.parameters.tier.value-ceq$tier) 'Focused existing-registry module must accept each exact reviewed tier.'
    }
    $privateBindings="registryMode: 'PrivatePremium', name: 'fixturepool', agentSubnetResourceId: '/fixture/build', registryPrivateEndpointSubnetResourceId: '/fixture/pe'"
    foreach($invalid in @(
        "{ mode: 'Unknown' }",
        "{ mode: 'CreatePrivateS1', registryMode: 'PrivatePremium', name: 'fixturepool' }",
        "{ mode: 'Disabled', count: 1 }",
        "{ mode: 'CreatePrivateStandard', $privateBindings }",
        "{ mode: 'CreatePrivateStandard', tier: 'I6', $privateBindings }",
        "{ mode: 'IdlePrivateStandard', tier: 'Standard_D2ds_v7', $privateBindings }",
        "{ mode: 'CreatePrivateS1', tier: 'S2', $privateBindings }",
        "{ mode: 'CreatePrivateStandard', tier: 'S2', count: 2, $privateBindings }"
    )){
        $path=Join-Path $temp ('invalid-'+[guid]::NewGuid().ToString('N')+'.bicepparam')
        [IO.File]::WriteAllText($path,("using '../../../infra/modules/register-acr.bicep'`nparam envName = 'gov-test'`nparam suffix = 'abcdef'`nparam location = 'usgovvirginia'`nparam agentPoolConfig = $invalid`n"))
        $raw=& $BicepExecutable build-params $path --outfile (Join-Path $temp ([guid]::NewGuid().ToString('N')+'.json')) 2>&1
        Assert-PoolSource ($LASTEXITCODE-ne0) 'Invalid modes/missing private bindings/extra count must fail type checks, not silently allocate.'
    }
    foreach($file in @('main.bicep','production-register.bicep')){
        $output=Join-Path $temp ($file+'.json')
        & $BicepExecutable build (Join-Path $root ('infra\'+$file)) --outfile $output
        if($LASTEXITCODE-ne0){throw 'Existing ACR-creation entry point failed compile.'}
        $main=Get-Content -LiteralPath $output -Raw|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
        $param=if($file-ceq'main.bicep'){'sharedAcrAgentPool'}else{'agentPoolConfig'}
        Assert-PoolSource ($main.parameters[$param].defaultValue.mode-ceq'Disabled') 'Every environment creation path must opt out by default.'
    }
}finally{[IO.Directory]::Delete($temp,$true)}
Write-Host "Optional ACR pool Bicep/DEV-TEST-UAT checks passed: $script:checks. No deployments or network changes."
