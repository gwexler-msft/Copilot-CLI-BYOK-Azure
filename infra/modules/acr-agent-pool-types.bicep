@export()
type acrAgentPoolTier = 'S1' | 'S2' | 'S3'

@sealed()
type disabledPoolConfig = {
  mode: 'Disabled'
}

@sealed()
type createPoolConfig = {
  mode: 'CreatePrivateS1'
  registryMode: 'PrivatePremium'
  @minLength(5)
  @maxLength(20)
  name: string
  @minLength(1)
  agentSubnetResourceId: string
  @minLength(1)
  registryPrivateEndpointSubnetResourceId: string
}

@sealed()
type idlePoolConfig = {
  mode: 'IdlePrivateS1'
  registryMode: 'PrivatePremium'
  @minLength(5)
  @maxLength(20)
  name: string
  @minLength(1)
  agentSubnetResourceId: string
  @minLength(1)
  registryPrivateEndpointSubnetResourceId: string
}

@sealed()
type createStandardPoolConfig = {
  mode: 'CreatePrivateStandard'
  registryMode: 'PrivatePremium'
  tier: acrAgentPoolTier
  @minLength(5)
  @maxLength(20)
  name: string
  @minLength(1)
  agentSubnetResourceId: string
  @minLength(1)
  registryPrivateEndpointSubnetResourceId: string
}

@sealed()
type idleStandardPoolConfig = {
  mode: 'IdlePrivateStandard'
  registryMode: 'PrivatePremium'
  tier: acrAgentPoolTier
  @minLength(5)
  @maxLength(20)
  name: string
  @minLength(1)
  agentSubnetResourceId: string
  @minLength(1)
  registryPrivateEndpointSubnetResourceId: string
}

@export()
@discriminator('mode')
type acrAgentPoolConfig = disabledPoolConfig | createPoolConfig | idlePoolConfig | createStandardPoolConfig | idleStandardPoolConfig
