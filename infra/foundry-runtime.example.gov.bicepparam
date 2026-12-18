using './modules/foundry-runtime.bicep'

var settings = loadJsonContent(readEnvironmentVariable('BYOK_FOUNDRY_RUNTIME_FILE', './foundry-runtime.example.json'))

param apimName = readEnvironmentVariable('APIM_NAME')
param foundryAccountName = readEnvironmentVariable('FOUNDRY_ACCOUNT')
param models = settings.models
param autoRouteSentinel = settings.autoRouteSentinel
param autoRouteMiniDeployment = settings.autoRouteMiniDeployment
param autoRouteFullDeployment = settings.autoRouteFullDeployment
param autoRouteLengthThreshold = settings.autoRouteLengthThreshold
param autoRouteAmbiguousBand = settings.autoRouteAmbiguousBand
param autoRouteClassifierEnabled = settings.autoRouteClassifierEnabled
param autoRouteClassifierDeployment = settings.autoRouteClassifierDeployment
param aoaiPinnedModels = settings.aoaiPinnedModels
param commercialModels = settings.commercialModels
param foundryModelTypes = settings.foundryModelTypes
