#requires -Version 7.6
[CmdletBinding()]
param([string]$BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$environmentNames = @(
    'APIM_NAME','FOUNDRY_ACCOUNT','ENTRA_TENANT_ID','BYOK_CALLER_AUTH_PREPARATION',
    'BYOK_CALLER_JWT_TIERING','BYOK_CALLER_LIMITS_ONLY',
    'BYOK_CALLER_MONTHLY_GROUP_QUOTAS_ENABLED','BYOK_GATEWAY_API_APP_ID',
    'BYOK_FOUNDRY_RUNTIME_FILE'
)
$original = @{}
foreach ($name in $environmentNames) {
    $original[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$directory = Join-Path $root ('.validation\example-profiles\' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $directory -Force | Out-Null

function Assert-Example([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Compile-Example([string]$RelativePath, [string]$Name, [switch]$Parameters) {
    $output = Join-Path $directory ($Name + '.json')
    $operation = if ($Parameters) { 'build-params' } else { 'build' }
    $diagnostics = & $BicepExecutable $operation (Join-Path $root $RelativePath) --outfile $output 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Synthetic example compilation failed for ${RelativePath}: $($diagnostics -join [Environment]::NewLine)" }
    if (-not (Test-Path -LiteralPath $output -PathType Leaf)) { throw 'The compiler did not produce the expected example JSON.' }
    Get-Content -LiteralPath $output -Raw | ConvertFrom-Json -AsHashtable -Depth 100
}

function Template-Resources($Template) {
    if ($Template.resources -is [Collections.IDictionary]) {
        @($Template.resources.Values)
    } else {
        @($Template.resources)
    }
}

try {
    $env:APIM_NAME = 'fixture-apim'
    $env:FOUNDRY_ACCOUNT = 'fixture-foundry'
    $env:ENTRA_TENANT_ID = '11111111-1111-4111-8111-111111111111'
    $env:BYOK_GATEWAY_API_APP_ID = '22222222-2222-4222-8222-222222222222'
    $env:BYOK_CALLER_JWT_TIERING = $null
    $env:BYOK_CALLER_LIMITS_ONLY = $null
    $env:BYOK_CALLER_MONTHLY_GROUP_QUOTAS_ENABLED = $null
    $env:BYOK_FOUNDRY_RUNTIME_FILE = './foundry-runtime.example.json'
    $env:BYOK_CALLER_AUTH_PREPARATION = @{
        enabled=$true;keyEnabled=$true;entraEnabled=$true
        entraClientIds=@('33333333-3333-4333-8333-333333333333')
        oktaTrust=@{
            enabled=$true;issuer='https://identity.example.invalid/oauth2/fixture'
            openIdConfigUrl='https://identity.example.invalid/oauth2/fixture/.well-known/openid-configuration'
            audience='api://synthetic-gateway';requiredScope='cli.invoke'
            clientIds=@('synthetic-public-client')
        }
    } | ConvertTo-Json -Depth 10 -Compress

    $catalog = Get-Content -LiteralPath (Join-Path $root 'infra\apim-tier-catalog.example.json') -Raw |
        ConvertFrom-Json -AsHashtable
    $expectedNamed = @(
        'byok-group-one-std','byok-group-one-pw',
        'byok-group-two-std','byok-group-two-pw'
    )
    Assert-Example ($catalog.Count -eq 7) 'Synthetic catalog must contain three legacy and four named examples.'
    $named = @($catalog | Where-Object { $_.name -like 'byok-group-*' })
    Assert-Example ($named.Count -eq 4 -and
        (($named.name | Sort-Object) -join ',') -ceq (($expectedNamed | Sort-Object) -join ',')) 'Named example IDs are incomplete or duplicated.'
    foreach ($tier in $named) {
        Assert-Example ($tier.displayName.ToLowerInvariant() -ceq $tier.name -and
            $tier.monthlyGroupTokenQuota -eq 4000000) 'Synthetic named pools must retain canonical labels and the explicit example allowance.'
    }

    $caller = (Compile-Example 'infra\apim-caller-auth.example.gov.bicepparam' caller -Parameters).parameters
    $products = (Compile-Example 'infra\apim-products.example.gov.bicepparam' products -Parameters).parameters
    $policies = (Compile-Example 'infra\apim-product-policies.example.gov.bicepparam' policies -Parameters).parameters
    $roles = (Compile-Example 'infra\entra-group-tiers.example.gov.bicepparam' roles -Parameters).parameters
    $runtime = (Compile-Example 'infra\foundry-runtime.example.gov.bicepparam' runtime -Parameters).parameters

    foreach ($profile in @($caller,$products,$policies,$runtime)) {
        Assert-Example ($profile.apimName.value -ceq 'fixture-apim') 'Example profiles must bind their explicit target input.'
    }
    Assert-Example ($products.productTiers.value.Count -eq 7) 'Native product example must include the native-only Agentic tier.'
    $expectedMonthly = @('byok-standard','byok-power') + $expectedNamed
    Assert-Example ($policies.Count -eq 2 -and $policies.productTiers.value.Count -eq 6 -and
        (($policies.productTiers.value.name | Sort-Object) -join ',') -ceq (($expectedMonthly | Sort-Object) -join ',')) 'Policy-only example must target only configured supported monthly pools.'
    Assert-Example ($caller.tierCatalog.value.Count -eq 6 -and
        (($caller.tierCatalog.value.name | Sort-Object) -join ',') -ceq (($expectedMonthly | Sort-Object) -join ',')) 'JWT example must not introduce native-only Agentic admission.'
    Assert-Example ($roles.targetApplicationId.value -ceq $env:BYOK_GATEWAY_API_APP_ID -and
        $roles.tierRoles.value.Count -eq 4) 'Role examples must bind the explicit application and exactly the named examples.'
    $roleIds = @($roles.tierRoles.value | ForEach-Object { $_.role.id })
    Assert-Example (@($roleIds | Sort-Object -Unique).Count -eq 4 -and
        @($roleIds | Where-Object { [guid]$_ -eq [guid]::Empty }).Count -eq 0) 'Derived example roles must retain distinct nonempty identities.'

    Assert-Example ($runtime.models.value.Count -eq 2 -and
        $runtime.foundryAccountName.value -ceq 'fixture-foundry') 'Runtime example must bind explicit target inputs and only its two sample models.'
    foreach ($model in $runtime.models.value) {
        Assert-Example ($model.capacity -eq 1 -and $model.currentCapacity -eq 1 -and
            $model.versionUpgradeOption -ceq 'NoAutoUpgrade') 'Sample models must not inherit an operational capacity or upgrade setting.'
    }
    Assert-Example ($runtime.autoRouteSentinel.value -ceq '__none__' -and
        $runtime.autoRouteClassifierEnabled.value -eq $false) 'Example routing must remain explicitly disabled.'

    $template = Compile-Example 'infra\modules\foundry-runtime.bicep' runtime-template
    $resources = Template-Resources $template
    $deployments = @($resources | Where-Object { $_.type -ceq 'Microsoft.CognitiveServices/accounts/deployments' })
    Assert-Example ($deployments.Count -eq 1 -and $deployments[0].copy.mode -ceq 'serial' -and
        $deployments[0].copy.batchSize -eq 1) 'Runtime deployment ordering must remain serial.'
    Assert-Example ($deployments[0].properties.currentCapacity -ceq
        "[parameters('models')[copyIndex()].currentCapacity]") 'Runtime current-capacity input must remain explicit.'

    $register = Compile-Example 'infra\modules\register-app.bicep' register-template
    Assert-Example ($register.parameters.intelliJProxyUrl.defaultValue -ceq '') 'Registration must not guess a proxy URL.'
    $apps = @(Template-Resources $register | Where-Object { $_.type -ceq 'Microsoft.App/containerApps' })
    Assert-Example ($apps.Count -eq 1) 'Registration example must keep one app resource.'
    $environment = ConvertTo-Json -InputObject $apps[0].properties.template.containers[0].env -Depth 20 -Compress
    Assert-Example ($environment.Contains('Byok__IntelliJProxyUrl') -and $environment.Contains('intelliJProxyUrl')) 'Proxy URL configuration must reach the application.'
    Write-Output 'PASS: synthetic parameter profiles, isolated native/JWT scopes, role identities, runtime ordering and explicit proxy binding.'
} finally {
    foreach ($name in $environmentNames) {
        [Environment]::SetEnvironmentVariable($name, $original[$name], 'Process')
    }
}
