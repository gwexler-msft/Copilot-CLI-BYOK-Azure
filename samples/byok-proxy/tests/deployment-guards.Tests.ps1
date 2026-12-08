#!/usr/bin/env pwsh
$ErrorActionPreference = 'Stop'
$helper = Join-Path $PSScriptRoot '../deploy-containerapp.ps1'
$passed = 0
$mockState = @{}
$previousKey = $env:FOUNDRY_API_KEY
$previousOwnerKey = $env:BYOK_RESPONSE_OWNER_KEY
$previousOwnerPreviousKey = $env:BYOK_RESPONSE_OWNER_PREVIOUS_KEY
$previousExitCode = $global:LASTEXITCODE

function Test-Path {
  param([string]$LiteralPath)
  if ($LiteralPath -eq 'mock-parameters.json') { return $true }
  return Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
}

function Get-Content {
  param([string]$LiteralPath, [switch]$Raw)
  if ($LiteralPath -ne 'mock-parameters.json') { throw 'Unexpected file read in deployment test.' }
  return ($mockState.fixture | ConvertTo-Json -Depth 20)
}

function az {
  $command = $args -join ' '
  $mockState.commands.Add($command)
  $global:LASTEXITCODE = 0
  if ($mockState.failCommand -and $command -like $mockState.failCommand) {
    $global:LASTEXITCODE = 1
    return '{}'
  }
  switch -Wildcard ($command) {
    'account show *' { return '{}' }
    'group show *' { return '{}' }
    'resource show *Microsoft.App/managedEnvironments*' { return ($mockState.environment | ConvertTo-Json -Depth 10) }
    'resource show *Microsoft.Insights/components*' { return '{}' }
    'acr show *' { return ($mockState.acr | ConvertTo-Json -Depth 10) }
    'identity show *' { return ($mockState.pullIdentity | ConvertTo-Json -Depth 10) }
    'role assignment list *' { return (ConvertTo-Json -InputObject $mockState.pullRoles -Depth 10) }
    'apim api show *' {
      if ($command -notlike "*--api-id $($mockState.existingApiName) *") { throw 'Preflight must read the selected API.' }
      return ($mockState.api | ConvertTo-Json -Depth 10)
    }
    'apim product show *' { return '{}' }
    'apim show *' { return ($mockState.apim | ConvertTo-Json -Depth 10) }
    'containerapp list *' { return (ConvertTo-Json -InputObject $mockState.containerApps -Depth 10) }
    'cloud show *' { return '{"name":"AzureUSGovernment","endpoints":{"resourceManager":"https://management.example.test/"}}' }
    'rest --method get *policies/policy*' {
      if ($command -notlike "*/apis/$($mockState.existingApiName)/policies/policy?*") { throw 'Preflight must read the selected API policy.' }
      return (@{properties=@{value=$mockState.callerPolicy}}|ConvertTo-Json -Depth 5)
    }
    'rest --method get *backends/*' { return '{"properties":{"url":"https://backend.example.test/"}}' }
    'rest --method get *' { return '{}' }
    'deployment sub what-if *' { return '{}' }
    'deployment sub create *' { return 'https://proxy.example.test/proxy/v1' }
    default { throw "Unexpected Azure command in test: $command" }
  }
}

function Invoke-Case {
  param(
    [string]$Name,
    [scriptblock]$Arrange = {},
    [string[]]$Options = @('-ValidateOnly'),
    [string]$ExpectedError = '',
    [string]$ExpectedOperation = ''
  )
  $script:fixture = @{ parameters = @{} }
  foreach ($parameterName in @('location', 'proxyResourceGroup', 'environmentName', 'environmentResourceGroup', 'apimResourceGroup', 'apimName')) {
    $script:fixture.parameters[$parameterName] = @{ value = 'test' }
  }
  $script:fixture.parameters.proxyImage = @{ value = 'nginx:test' }
  $script:fixture.parameters.apimPrivateIp = @{ value = '192.0.2.1' }
  $script:fixture.parameters.apimGatewayHost = @{ value = 'gateway.example.test' }
  $script:fixture.parameters.configureApim = @{ value = $false }
  $script:environment = @{
    location = 'test'
    properties = @{
      provisioningState = 'Succeeded'
      vnetConfiguration = @{ internal = $true; infrastructureSubnetId = '/mock/subnet' }
    }
  }
  $script:apim = @{
    id = '/mock/apim'
    sku = @{name='Developer'}
    virtualNetworkType = 'Internal'
    privateIpAddresses = @('192.0.2.1')
    gatewayUrl = 'https://gateway.example.test'
    hostnameConfigurations = @()
  }
  $script:api = @{ path = 'proxy'; subscriptionRequired = $true; subscriptionKeyParameterNames = @{ header = 'api-key' } }
  $script:containerApps = @()
  $script:acr = @{ id = '/mock/acr'; loginServer = 'registry.example.test'; roleAssignmentMode = 'LegacyRegistryPermissions' }
  $script:pullIdentity = @{ principalId = '00000000-0000-0000-0000-000000000001' }
  $script:pullRoles = @(@{
    principalId = $script:pullIdentity.principalId
    scope = $script:acr.id
    roleDefinitionId = '/mock/roleDefinitions/7f951dda-4ed3-4680-a7ca-43fe172d538d'
  })
  $script:failCommand = ''
  $script:callerPolicy = '<policies><inbound><include-fragment fragment-id="proxy-byok-authenticate" /><include-fragment fragment-id="proxy-byok-apply-caller-limits" /></inbound></policies>'
  $script:commands = [System.Collections.Generic.List[string]]::new()
  & $Arrange
  $mockState.fixture = $script:fixture
  $mockState.environment = $script:environment
  $mockState.apim = $script:apim
  $mockState.containerApps = $script:containerApps
  $mockState.api = $script:api
  $mockState.acr = $script:acr
  $mockState.pullIdentity = $script:pullIdentity
  $mockState.pullRoles = $script:pullRoles
  $mockState.existingApiName = if ($script:fixture.parameters.Contains('existingApiName')) { $script:fixture.parameters.existingApiName.value } else { 'byok-proxy' }
  $mockState.failCommand = $script:failCommand
  $mockState.callerPolicy = $script:callerPolicy
  $mockState.commands = $script:commands
  $caught = ''
  $switches = @{}
  foreach ($option in $Options) { $switches[$option.TrimStart('-')] = $true }
  try { & $helper -ParametersFile 'mock-parameters.json' @switches 6>$null | Out-Null }
  catch { $caught = $_.Exception.Message }
  if ($ExpectedError) {
    if ($caught -notlike "*$ExpectedError*") { throw "${Name}: expected '$ExpectedError', got '$caught'." }
  } elseif ($caught) { throw "${Name}: unexpected failure: $caught" }
  $deployments = @($script:commands | Where-Object { $_ -like 'deployment *' })
  if ($ExpectedOperation) {
    if ($deployments.Count -ne 1 -or $deployments[0] -notlike "deployment sub $ExpectedOperation *") {
      throw "${Name}: expected one $ExpectedOperation invocation."
    }
  } elseif ($deployments.Count) { throw "${Name}: validation/rejection reached a deployment command." }
  $script:passed++
  Write-Output "PASS: $Name"
}

function Set-PrivateEndpointFixture {
  $script:fixture.parameters.environmentIngressMode = @{ value = 'privateEndpoint' }
  $script:environment.properties.vnetConfiguration.internal = $false
  $script:environment.properties.publicNetworkAccess = 'Disabled'
  $script:environment.properties.privateEndpointConnections = @(@{
    properties = @{
      privateLinkServiceConnectionState = @{ status = 'Approved' }
      provisioningState = 'Succeeded'
    }
  })
}

function Set-PrivateRegistryFixture {
  $script:fixture.parameters.acrName = @{ value = 'proxyregistry' }
  $script:fixture.parameters.proxyImage.value = 'registry.example.test/byok-proxy:fixture'
}

function Set-SharedCallerFixture {
  $script:fixture.parameters.callerAuthRollout = @{value='coexistence'}
  $script:fixture.parameters.existingBackendOrigin = @{value='https://backend.example.test'}
  $script:fixture.parameters.foundryAuthMode = @{value='managedIdentity'}
  $script:fixture.parameters.entraTenantId = @{value=[guid]::NewGuid().ToString()}
  $script:fixture.parameters.apiAudience = @{value=[guid]::NewGuid().ToString()}
  $script:fixture.parameters.callerAuthPreparation = @{value=@{
    enabled=$true;keyEnabled=$true;entraEnabled=$true;entraClientIds=@();jwtProductId='proxy-jwt'
    oktaTrust=@{enabled=$false;issuer='';openIdConfigUrl='';audience='';requiredScope='';clientIds=@()}
  }}
}

function Set-TierCallerFixture {
  Set-SharedCallerFixture
  $script:fixture.parameters.configureApim.value=$true
  foreach($name in @('existingBackendName','appInsightsName','appInsightsResourceGroup')){$script:fixture.parameters[$name]=@{value='test'}}
  $script:fixture.parameters.callerJwtTiering=@{value=@{
    entra=@{enabled=$true;mappings=@(@{claimValue='Byok.Standard';tier='byok-standard'})}
    okta=@{enabled=$false;claimName='byok_tier';mappings=@()}
  }}
  $script:fixture.parameters.productTiers=@{value=@(@{name='byok-standard';callsPerMinute=60;tokensPerMinute=100000;monthlyCallQuota=50000})}
}

try {
  $env:FOUNDRY_API_KEY = ''
  $env:BYOK_RESPONSE_OWNER_KEY = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
  $env:BYOK_RESPONSE_OWNER_PREVIOUS_KEY = '__none__'
  Invoke-Case 'valid private topology with omitted proxy API path'
  Invoke-Case 'valid custom proxy API path' {
    $script:fixture.parameters.proxyApiPath = @{ value = 'ide' }
    $script:api.path = 'ide'
  }
  Invoke-Case 'reuse an existing OpenAI API without changing it' {
    $script:fixture.parameters.existingApiName = @{ value = 'copilot-byok-foundry' }
    $script:fixture.parameters.proxyApiPath = @{ value = 'openai' }
    $script:api.path = 'openai'
  }
  Invoke-Case 'existing API path mismatch rejected' {
    $script:fixture.parameters.existingApiName = @{ value = 'copilot-byok-foundry' }
    $script:api.path = 'openai'
  } -ExpectedError 'Existing copilot-byok-foundry API'
  Invoke-Case 'unsafe existing API identifier rejected' { $script:fixture.parameters.existingApiName = @{ value = 'api/other' } } -ExpectedError 'single safe API identifier'
  Invoke-Case 'nonstring existing API identifier rejected' { $script:fixture.parameters.existingApiName = @{ value = 123 } } -ExpectedError 'single safe API identifier'
  Invoke-Case 'existing API selection cannot configure a different API' {
    $script:fixture.parameters.existingApiName = @{ value = 'copilot-byok-foundry' }
    $script:fixture.parameters.configureApim.value = $true
  } -ExpectedError 'selects a reused API only'
  Invoke-Case 'private ACR uses a dedicated pull identity' { Set-PrivateRegistryFixture }
  Invoke-Case 'private ACR may be in a different resource group' {
    Set-PrivateRegistryFixture
    $script:fixture.parameters.acrResourceGroup = @{ value = 'images' }
  }
  if (@($script:commands | Where-Object { $_ -like 'acr show --resource-group images --name proxyregistry *' }).Count -ne 1) { throw 'Registry preflight did not use the selected registry resource group.' }
  Invoke-Case 'private ACR image hostname mismatch rejected' { Set-PrivateRegistryFixture; $script:fixture.parameters.proxyImage.value = 'other.example.test/byok-proxy:fixture' } -ExpectedError 'selected ACR login server'
  Invoke-Case 'private ACR ABAC mode rejected without changing it' { Set-PrivateRegistryFixture; $script:acr.roleAssignmentMode = 'AbacRepositoryPermissions' } -ExpectedError 'LegacyRegistryPermissions'
  Invoke-Case 'unsafe registry name rejected' { $script:fixture.parameters.acrName = @{ value = 'bad/name' } } -ExpectedError 'valid ACR name'
  Invoke-Case 'nonstring registry name rejected' { $script:fixture.parameters.acrName = @{ value = 123 } } -ExpectedError 'valid ACR name'
  Invoke-Case 'empty registry resource group rejected' { Set-PrivateRegistryFixture; $script:fixture.parameters.acrResourceGroup = @{ value = '' } } -ExpectedError 'non-placeholder acrResourceGroup'
  Invoke-Case 'unsafe pull identity name rejected' { Set-PrivateRegistryFixture; $script:fixture.parameters.imagePullIdentityName = @{ value = 'bad/name' } } -ExpectedError 'safe identity name'
  Invoke-Case 'nonstring pull identity name rejected' { Set-PrivateRegistryFixture; $script:fixture.parameters.imagePullIdentityName = @{ value = $true } } -ExpectedError 'safe identity name'
  Invoke-Case 'failed registry read rejected' { Set-PrivateRegistryFixture; $script:failCommand = 'acr show *' } -ExpectedError 'Azure preflight read failed'
  Invoke-Case 'administrator-pregranted pull role avoids RBAC writes' { Set-PrivateRegistryFixture; $script:fixture.parameters.configureAcrPullRole = @{ value = $false } }
  Invoke-Case 'pull role flag requires a boolean' { $script:fixture.parameters.configureAcrPullRole = @{ value = 'false' } } -ExpectedError 'JSON boolean'
  Invoke-Case 'pregranted pull role must exist' { Set-PrivateRegistryFixture; $script:fixture.parameters.configureAcrPullRole = @{ value = $false }; $script:pullRoles = @() } -ExpectedError 'registry-scoped AcrPull'
  Invoke-Case 'pregranted pull role must match the registry' { Set-PrivateRegistryFixture; $script:fixture.parameters.configureAcrPullRole = @{ value = $false }; $script:pullRoles[0].scope = '/mock/other' } -ExpectedError 'registry-scoped AcrPull'
  Invoke-Case 'pregranted pull role must match the dedicated identity' { Set-PrivateRegistryFixture; $script:fixture.parameters.configureAcrPullRole = @{ value = $false }; $script:pullRoles[0].principalId = '00000000-0000-0000-0000-000000000002' } -ExpectedError 'registry-scoped AcrPull'
  Invoke-Case 'failed dedicated identity read rejected' { Set-PrivateRegistryFixture; $script:fixture.parameters.configureAcrPullRole = @{ value = $false }; $script:failCommand = 'identity show *' } -ExpectedError 'Azure preflight read failed'
  Invoke-Case 'valid private endpoint topology' { Set-PrivateEndpointFixture }
  Invoke-Case 'private endpoint requires explicit mode' { Set-PrivateEndpointFixture; $script:fixture.parameters.Remove('environmentIngressMode') } -ExpectedError 'INTERNAL VNet-integrated'
  Invoke-Case 'private endpoint rejects public access' { Set-PrivateEndpointFixture; $script:environment.properties.publicNetworkAccess = 'Enabled' } -ExpectedError 'public access Disabled'
  Invoke-Case 'private endpoint rejects unspecified public access' { Set-PrivateEndpointFixture; $script:environment.properties.Remove('publicNetworkAccess') } -ExpectedError 'public access Disabled'
  Invoke-Case 'private endpoint rejects missing connection' { Set-PrivateEndpointFixture; $script:environment.properties.privateEndpointConnections = @() } -ExpectedError 'approved, provisioned'
  Invoke-Case 'private endpoint rejects pending connection' { Set-PrivateEndpointFixture; $script:environment.properties.privateEndpointConnections[0].properties.privateLinkServiceConnectionState.status = 'Pending' } -ExpectedError 'approved, provisioned'
  Invoke-Case 'private endpoint rejects failed connection' { Set-PrivateEndpointFixture; $script:environment.properties.privateEndpointConnections[0].properties.provisioningState = 'Failed' } -ExpectedError 'approved, provisioned'
  Invoke-Case 'private endpoint rejects missing subnet' { Set-PrivateEndpointFixture; $script:environment.properties.vnetConfiguration.infrastructureSubnetId = '' } -ExpectedError 'VNet-integrated'
  Invoke-Case 'private endpoint rejects internal topology' { Set-PrivateEndpointFixture; $script:environment.properties.vnetConfiguration.internal = $true } -ExpectedError 'external VNet-integrated'
  Invoke-Case 'private endpoint rejects internal DNS option' { Set-PrivateEndpointFixture; $script:fixture.parameters.configurePrivateDns = @{ value = $true } } -ExpectedError 'reuse existing PE DNS'
  Invoke-Case 'unknown ingress mode rejected' { $script:fixture.parameters.environmentIngressMode = @{ value = 'public' } } -ExpectedError 'environmentIngressMode'
  Invoke-Case 'DNS string boolean rejected' { $script:fixture.parameters.configurePrivateDns = @{ value = 'false' } } -ExpectedError 'JSON boolean'
  Invoke-Case 'existing custom domains require complete approved bindings' {
    $script:containerApps = @(@{ name = 'ca-byok-proxy'; properties = @{ configuration = @{ ingress = @{ customDomains = @(@{
      name = 'proxy.example.test'; certificateId = '/mock/certificates/proxy'; bindingType = 'SniEnabled'
    }) } } } })
  } -ExpectedError 'does not fully represent'
  Invoke-Case 'existing custom domains accept exact approved bindings' {
    $domain = @{ name = 'proxy.example.test'; certificateId = '/mock/certificates/proxy'; bindingType = 'SniEnabled' }
    $script:fixture.parameters.customDomains = @{ value = @($domain) }
    $script:containerApps = @(@{ name = 'ca-byok-proxy'; properties = @{ configuration = @{ ingress = @{ customDomains = @($domain) } } } })
  }
  Invoke-Case 'custom domain requires certificate reference and binding type' {
    $script:fixture.parameters.customDomains = @{ value = @(@{ name = 'proxy.example.test' }) }
  } -ExpectedError 'require name, certificateId and bindingType'
  Invoke-Case 'what-if by default' -Options @() -ExpectedOperation 'what-if'
  Invoke-Case 'explicit approved deploy' -Options @('-Deploy', '-NetworkValidated') -ExpectedOperation 'create'
  Invoke-Case 'deploy requires network gate' -Options @('-Deploy') -ExpectedError 'requires -NetworkValidated'
  Invoke-Case 'mutually exclusive modes' -Options @('-Deploy', '-ValidateOnly') -ExpectedError 'not both'
  Invoke-Case 'public environment rejected' { $script:environment.properties.vnetConfiguration.internal = $false } -ExpectedError 'INTERNAL VNet-integrated'
  Invoke-Case 'missing subnet rejected' { $script:environment.properties.vnetConfiguration.infrastructureSubnetId = '' } -ExpectedError 'INTERNAL VNet-integrated'
  Invoke-Case 'missing VNet configuration rejected' { $script:environment.properties.Remove('vnetConfiguration') } -ExpectedError 'INTERNAL VNet-integrated'
  Invoke-Case 'unready environment rejected' { $script:environment.properties.provisioningState = 'Failed' } -ExpectedError 'not ready'
  Invoke-Case 'wrong region rejected' { $script:environment.location = 'other' } -ExpectedError 'location must match'
  Invoke-Case 'region display name accepted' {
    $script:fixture.parameters.location.value = 'usgovvirginia'
    $script:environment.location = 'USGov Virginia'
  }
  Invoke-Case 'public APIM rejected' { $script:apim.virtualNetworkType = 'External' } -ExpectedError 'requires Internal APIM'
  Invoke-Case 'wrong APIM IP rejected' { $script:apim.privateIpAddresses = @('192.0.2.2') } -ExpectedError 'current private VIPs'
  Invoke-Case 'wrong gateway hostname rejected' { $script:apim.gatewayUrl = 'https://other.example.test' } -ExpectedError 'does not match'
  Invoke-Case 'custom gateway hostname accepted' {
    $script:apim.gatewayUrl = 'https://other.example.test'
    $script:apim.hostnameConfigurations = @(@{ type = 'Proxy'; hostName = 'gateway.example.test' })
  }
  Invoke-Case 'wrong API path rejected' { $script:api.path = 'other' } -ExpectedError 'Existing byok-proxy API'
  Invoke-Case 'missing subscription auth rejected' { $script:api.subscriptionRequired = $false } -ExpectedError 'native api-key'
  Invoke-Case 'wrong subscription header rejected' { $script:api.subscriptionKeyParameterNames.header = 'other' } -ExpectedError 'native api-key'
  Invoke-Case 'image placeholder rejected' { $script:fixture.parameters.proxyImage.value = '<image>' } -ExpectedError 'non-placeholder'
  Invoke-Case 'string boolean rejected' { $script:fixture.parameters.configureApim.value = 'false' } -ExpectedError 'JSON boolean'
  Invoke-Case 'nginx path injection rejected' { $script:fixture.parameters.proxyApiPath = @{ value = 'intellij/;return 200;' } } -ExpectedError 'safe path segment'
  Invoke-Case 'nginx host injection rejected' { $script:fixture.parameters.apimGatewayHost.value = 'gateway.example.test;return 200;' } -ExpectedError 'must be a hostname'
  Invoke-Case 'noncanonical IP rejected' { $script:fixture.parameters.apimPrivateIp.value = '192.0.2.01' } -ExpectedError 'canonical IPv4'
  Invoke-Case 'parameter credential rejected' { $script:fixture.parameters.foundryApiKey = @{ value = 'not-a-real-key' } } -ExpectedError 'FOUNDRY_API_KEY'
  Invoke-Case 'failed environment read rejected' { $script:failCommand = 'resource show *Microsoft.App/managedEnvironments*' } -ExpectedError 'Azure preflight read failed'
  Invoke-Case 'failed API read rejected' { $script:failCommand = 'apim api show *' } -ExpectedError 'Azure preflight read failed'
  Invoke-Case 'new API requires backend settings' { $script:fixture.parameters.configureApim.value = $true } -ExpectedError 'requires existingBackendName'
  Invoke-Case 'new API uses active cloud ARM endpoint' {
    $script:fixture.parameters.configureApim.value = $true
    foreach ($name in @('existingBackendName', 'appInsightsName', 'appInsightsResourceGroup', 'existingProductName')) {
      $script:fixture.parameters[$name] = @{ value = 'test' }
    }
    $script:fixture.parameters.additionalProductNames = @{ value = @('test', 'other') }
  }
  if (@($script:commands | Where-Object { $_ -like 'rest --method get --url https://management.example.test/mock/apim/backends/test?api-version=2024-05-01 *' }).Count -ne 1) {
    throw 'Backend preflight did not use the active cloud ARM endpoint.'
  }
  if (@($script:commands | Where-Object { $_ -like 'apim product show *' }).Count -ne 2) { throw 'Product reads must be deduplicated.' }
  Invoke-Case 'shared coexistence existing API' { Set-SharedCallerFixture }
  Invoke-Case 'shared JWT-only existing API' {
    Set-SharedCallerFixture
    $script:fixture.parameters.callerAuthRollout.value='shared'
    $script:fixture.parameters.callerAuthPreparation.value.keyEnabled=$false
    $script:api.subscriptionRequired=$false
  }
  Invoke-Case 'shared missing policy rejected' { Set-SharedCallerFixture; $script:callerPolicy='<policies />' } -ExpectedError 'already contain'
  Invoke-Case 'shared wrong native admission rejected' { Set-SharedCallerFixture; $script:api.subscriptionRequired=$false } -ExpectedError 'native api-key'
  Invoke-Case 'shared colliding JWT product rejected' { Set-SharedCallerFixture; $script:fixture.parameters.existingProductName=@{value='proxy-jwt'} } -ExpectedError 'caller-auth preflight failed'
  Invoke-Case 'shared owner key in file rejected' { Set-SharedCallerFixture; $script:fixture.parameters.responseOwnerKey=@{value='forbidden'} } -ExpectedError 'caller-auth preflight failed'
  Invoke-Case 'shared backend credential missing rejected' { Set-SharedCallerFixture; $script:fixture.parameters.foundryAuthMode.value='apiKey' } -ExpectedError 'caller-auth preflight failed'
  Invoke-Case 'shared backend origin mismatch rejected' {
    Set-SharedCallerFixture
    $script:fixture.parameters.configureApim.value=$true
    foreach($name in @('existingBackendName','appInsightsName','appInsightsResourceGroup')){$script:fixture.parameters[$name]=@{value='test'}}
    $script:fixture.parameters.existingBackendOrigin.value='https://other.example.test'
  } -ExpectedError 'must match the selected backend'
  Invoke-Case 'shared prepared installation validates' {
    Set-SharedCallerFixture
    $script:fixture.parameters.configureApim.value=$true
    foreach($name in @('existingBackendName','appInsightsName','appInsightsResourceGroup')){$script:fixture.parameters[$name]=@{value='test'}}
  }
  Invoke-Case 'tiered prepared installation validates' { Set-TierCallerFixture }
  Invoke-Case 'tiered v2 target rejected' { Set-TierCallerFixture; $script:apim.sku.name='StandardV2' } -ExpectedError 'classic Developer or Premium'
  Invoke-Case 'tiered reuse without configuration rejected' { Set-TierCallerFixture; $script:fixture.parameters.configureApim.value=$false } -ExpectedError 'caller-auth preflight failed'
  Invoke-Case 'tier-only legacy input rejected' { Set-TierCallerFixture; $script:fixture.parameters.Remove('callerAuthPreparation'); $script:fixture.parameters.Remove('callerAuthRollout') } -ExpectedError 'caller-auth preflight failed'
  Invoke-Case 'tiered catalog missing rejected' { Set-TierCallerFixture; $script:fixture.parameters.Remove('productTiers') } -ExpectedError 'caller-auth preflight failed'
  Write-Output "$passed deployment guard tests passed; Azure commands were mocked."
} finally {
  $env:FOUNDRY_API_KEY = $previousKey
  $env:BYOK_RESPONSE_OWNER_KEY = $previousOwnerKey
  $env:BYOK_RESPONSE_OWNER_PREVIOUS_KEY = $previousOwnerPreviousKey
  $global:LASTEXITCODE = $previousExitCode
}
