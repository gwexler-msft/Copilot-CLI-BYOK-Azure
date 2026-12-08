#requires -Version 7.0
<#
.SYNOPSIS
    Attended, phase-gated deployment of the BYOK POC onto existing APIM and VNet subnets.

.DESCRIPTION
    This script never creates or rotates caller keys. It reads the sanitized ARM parameter
    file, requires the APIM resource group, and stops after each externally visible phase.
    Secrets remain in environment variables or Key Vault.

    Recommended operator sequence:
      Preflight
      Preview
      Apply
      Dns
      FinalizeRegister
      Smoke

    Apply and FinalizeRegister require -Approve. Dns writes only a local handoff file.
#>
[CmdletBinding()]
param(
    [ValidateSet('Preflight','Preview','Apply','Dns','FinalizeRegister','Smoke')]
    [Parameter(Mandatory)]
    [string] $Mode,

    [Parameter(Mandatory)]
    [string] $ResourceGroup,

    [string] $SubscriptionId,
    [string] $ParameterFile = (Join-Path $PSScriptRoot '..\infra\poc-existing.parameters.json'),
    [string] $TemplateFile = (Join-Path $PSScriptRoot '..\infra\poc-existing.bicep'),
    [string] $DeploymentName = 'byok-existing-poc',
    [switch] $Approve,
    [switch] $AllowReplace
)

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$ParameterFile = [IO.Path]::GetFullPath($ParameterFile)
$TemplateFile = [IO.Path]::GetFullPath($TemplateFile)
$validationDir = Join-Path $root '.validation\poc-existing'
$dnsHandoffFile = Join-Path $validationDir 'dns-handoff.json'
$smokeFile = Join-Path $validationDir 'smoke.json'

function Write-Phase {
    param([string] $Message)
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Invoke-AzJson {
    param([string[]] $Arguments, [string] $FailureMessage)
    $output = & az @Arguments -o json 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "$FailureMessage`n$($output -join [Environment]::NewLine)"
    }
    return ($output -join [Environment]::NewLine) | ConvertFrom-Json -AsHashtable -Depth 100
}

function Get-ParameterValue {
    param([string] $Name, [object] $Default = $null, [switch] $Required)
    if (-not $script:parameters.ContainsKey($Name)) {
        if ($Required) { throw "Parameter '$Name' is missing from $ParameterFile." }
        return $Default
    }
    $entry = $script:parameters[$Name]
    if ($entry -isnot [Collections.IDictionary] -or -not $entry.ContainsKey('value')) {
        throw "Parameter '$Name' must be wrapped as { `"value`": ... }."
    }
    return $entry.value
}

function Get-Outputs {
    $raw = & az deployment group show -g $ResourceGroup -n $DeploymentName --query 'properties.outputs' -o json 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Deployment '$DeploymentName' was not found. Run Apply first.`n$($raw -join [Environment]::NewLine)" }
    return ($raw -join [Environment]::NewLine | ConvertFrom-Json -AsHashtable -Depth 100)
}

function Get-OutputValue {
    param($Outputs, [string] $Name)
    if (-not $Outputs.ContainsKey($Name) -or -not $Outputs[$Name].ContainsKey('value')) {
        throw "Deployment output '$Name' is unavailable."
    }
    return $Outputs[$Name].value
}

function Get-ArmResource {
    param([string] $ResourceId)
    return Invoke-AzJson -Arguments @('resource','show','--ids',$ResourceId) -FailureMessage "Could not read required resource $ResourceId."
}

function Assert-CloudAndParameters {
    if (-not (Test-Path -LiteralPath $ParameterFile -PathType Leaf)) {
        throw "Parameter file not found: $ParameterFile. Copy infra\poc-existing.parameters.example.json first."
    }
    if (-not (Test-Path -LiteralPath $TemplateFile -PathType Leaf)) {
        throw "Template file not found: $TemplateFile."
    }
    $raw = Get-Content -LiteralPath $ParameterFile -Raw
    if ($raw -match '<[A-Z0-9_]+>') {
        throw 'The POC parameter file still contains <PLACEHOLDER> values.'
    }
    $document = $raw | ConvertFrom-Json -AsHashtable -Depth 100
    if ($document.parameters -isnot [Collections.IDictionary]) {
        throw 'The POC parameter file must contain a parameters object.'
    }
    $script:parameters = $document.parameters

    $ctx = Invoke-AzJson -Arguments @('account','show') -FailureMessage 'Not logged in to Azure CLI. Select the customer cloud and subscription first.'
    $expectedCloud = [string](Get-ParameterValue 'cloudEnv' -Required)
    if ($ctx.environmentName -cne $expectedCloud) {
        throw "Active Azure CLI cloud is '$($ctx.environmentName)', but the parameter file requires '$expectedCloud'."
    }
    if ($SubscriptionId -and $ctx.id -cne $SubscriptionId) {
        throw "Active Azure CLI subscription is '$($ctx.id)', but -SubscriptionId is '$SubscriptionId'."
    }
    $rg = Invoke-AzJson -Arguments @('group','show','-n',$ResourceGroup,'--subscription',$ctx.id) -FailureMessage "Resource group '$ResourceGroup' was not found."
    if (-not $rg.id) { throw "Resource group '$ResourceGroup' did not return an id." }
    return $ctx
}

function Assert-Preflight {
    Write-Phase 'Read-only preflight'
    $ctx = Assert-CloudAndParameters
    $apimName = [string](Get-ParameterValue 'existingApimName' -Required)
    $peSubnetId = [string](Get-ParameterValue 'peSubnetResourceId' -Required)
    $deployRegister = [bool](Get-ParameterValue 'deployRegisterApp' $true)
    $registerSubnetId = [string](Get-ParameterValue 'registerInfrastructureSubnetResourceId' '')
    $logAnalyticsName = [string](Get-ParameterValue 'logAnalyticsName' -Required)

    $apim = Invoke-AzJson -Arguments @('apim','show','-g',$ResourceGroup,'-n',$apimName) -FailureMessage "Could not read existing APIM '$apimName'."
    if ($apim.provisioningState -ne 'Succeeded') { throw 'Existing APIM is not in Succeeded state.' }
    if ($apim.virtualNetworkType -ne 'Internal') { throw 'Existing APIM must already use Internal VNet mode for this POC path.' }
    if (-not $apim.identity.principalId) { throw 'Existing APIM must have a system-assigned managed identity.' }

    $peSubnet = Get-ArmResource $peSubnetId
    if ($peSubnet.type -ine 'microsoft.network/virtualnetworks/subnets') { throw 'peSubnetResourceId does not reference a VNet subnet.' }
    if ($deployRegister) {
        if (-not $registerSubnetId) { throw 'registerInfrastructureSubnetResourceId is required when deployRegisterApp=true.' }
        $infraSubnet = Get-ArmResource $registerSubnetId
        if ($infraSubnet.type -ine 'microsoft.network/virtualnetworks/subnets') { throw 'registerInfrastructureSubnetResourceId does not reference a VNet subnet.' }
        $delegations = @($infraSubnet.properties.delegations | ForEach-Object { $_.properties.serviceName })
        if ($delegations -notcontains 'Microsoft.App/environments') {
            throw 'The register infrastructure subnet must be delegated to Microsoft.App/environments before deployment.'
        }
    }

    $workspace = & az monitor log-analytics workspace show -g $ResourceGroup -n $logAnalyticsName -o json 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Log Analytics workspace '$logAnalyticsName' was not found in '$ResourceGroup'." }

    $apis = Invoke-AzJson -Arguments @('apim','api','list','-g',$ResourceGroup,'--service-name',$apimName) -FailureMessage 'Could not inventory existing APIM APIs.'
    $openaiOccupants = @($apis | Where-Object { $_.path -ceq 'openai' })
    if ($openaiOccupants.Count -and @($openaiOccupants | Where-Object { $_.name -ne 'copilot-byok-foundry' }).Count) {
        $occupants = ($openaiOccupants | ForEach-Object { $_.name }) -join ', '
        throw "APIM /openai is already owned by an unrelated API: $occupants. No changes were made."
    }

    & az bicep build --file $TemplateFile --stdout *> $null
    if ($LASTEXITCODE -ne 0) { throw 'Bicep compilation failed; no deployment was performed.' }

    $summary = [ordered]@{
        cloud = $ctx.environmentName
        subscriptionId = $ctx.id
        resourceGroup = $ResourceGroup
        apimName = $apimName
        apimGatewayUrl = $apim.gatewayUrl
        model = (Get-ParameterValue 'foundryExposedModelName' -Required)
        deployRegisterApp = $deployRegister
        centralDnsMode = $true
        openaiApiCollision = $openaiOccupants.Count -gt 0 ? 'owned' : 'free'
    }
    $summary | ConvertTo-Json -Depth 10 | Write-Host
    Write-Host 'PASS: read-only preflight completed. Review the resource identity and then run Preview.' -ForegroundColor Green
}

function Invoke-Preview {
    Write-Phase 'ARM what-if preview'
    Assert-CloudAndParameters | Out-Null
    New-Item -ItemType Directory -Path $validationDir -Force | Out-Null
    $previewFile = Join-Path $validationDir 'what-if.json'
    $previewErrorFile = Join-Path $validationDir 'what-if.stderr.log'
    & az deployment group what-if -g $ResourceGroup -n $DeploymentName `
        --template-file $TemplateFile --parameters "@$ParameterFile" --no-pretty-print -o json `
        1> $previewFile 2> $previewErrorFile
    if ($LASTEXITCODE -ne 0) {
        $errorText = Get-Content -LiteralPath $previewErrorFile -Raw -ErrorAction SilentlyContinue
        throw "What-if failed.`n$errorText"
    }
    $document = Get-Content -LiteralPath $previewFile -Raw | ConvertFrom-Json -AsHashtable -Depth 100
    $changeTypes = @($document.changes | ForEach-Object { $_.changeType })
    $forbiddenTypes = @('Delete','Unsupported')
    if (-not $AllowReplace) { $forbiddenTypes += 'Replace' }
    $forbidden = @($changeTypes | Where-Object { $_ -in $forbiddenTypes })
    if ($forbidden.Count) { throw "What-if contains disallowed changes: $($forbidden -join ', '). Stop and review $previewFile." }
    if (-not $AllowReplace -and $changeTypes -contains 'Modify' -and @($document.changes | Where-Object { $_.changeType -eq 'Modify' -and $_.delta -match 'virtualNetwork|subnet' }).Count) {
        throw "What-if appears to modify network configuration. Re-run only after reviewed approval."
    }
    Write-Host "Saved preview: $previewFile"
    Write-Host 'PASS: no destructive or unsupported changes detected. Review the file before Apply.' -ForegroundColor Green
}

function Invoke-Apply {
    if (-not $Approve) { throw 'Apply requires -Approve after reviewing the Preview output.' }
    Write-Phase 'Incremental ARM apply'
    Assert-CloudAndParameters | Out-Null
    & az deployment group create -g $ResourceGroup -n $DeploymentName `
        --template-file $TemplateFile --parameters "@$ParameterFile" -o none
    if ($LASTEXITCODE -ne 0) { throw 'Incremental deployment failed. Do not rerun automatically; inspect the exact failed deployment.' }
    Write-Host 'PASS: core and register placeholder resources deployed.' -ForegroundColor Green
    Write-Host 'Next: run Mode Dns to generate the central-DNS handoff. Do not finalize register until every record resolves.' -ForegroundColor Yellow
}

function Get-PrivateEndpointDnsEntries {
    param([string[]] $PrivateEndpointIds)
    $entries = foreach ($id in @($PrivateEndpointIds | Where-Object { $_ })) {
        $pe = Get-ArmResource $id
        foreach ($config in @($pe.properties.customDnsConfigs)) {
            foreach ($address in @($config.ipAddresses)) {
                [ordered]@{
                    privateEndpointId = $id
                    fqdn = $config.fqdn
                    recordType = 'A'
                    privateIp = $address
                }
            }
        }
    }
    if (-not @($entries).Count) { throw 'No private-endpoint DNS entries were returned. Do not guess the DNS records.' }
    return @($entries)
}

function New-DnsHandoff {
    Write-Phase 'Central DNS handoff'
    Assert-CloudAndParameters | Out-Null
    $outputs = Get-Outputs
    $ids = @(Get-OutputValue $outputs 'privateEndpointIds')
    $entries = @(Get-PrivateEndpointDnsEntries $ids)
    New-Item -ItemType Directory -Path $validationDir -Force | Out-Null
    $handoff = [ordered]@{
        generatedUtc = [DateTimeOffset]::UtcNow
        mode = 'central-dns'
        warning = 'Local operator handoff only. Do not commit; contains private endpoint IP addresses.'
        deployment = $DeploymentName
        records = $entries
    }
    $handoff | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $dnsHandoffFile -Encoding utf8NoBOM
    Write-Host "Created local handoff: $dnsHandoffFile"
    Write-Host "Create $($entries.Count) DNS A record(s), validate from the in-VNet runner, then run FinalizeRegister."
    $entries | ConvertTo-Json -Depth 10 | Write-Host
}

function Assert-CentralDns {
    $handoff = Get-Content -LiteralPath $dnsHandoffFile -Raw | ConvertFrom-Json -AsHashtable -Depth 100
    if (-not @($handoff.records).Count) { throw 'DNS handoff has no records.' }
    foreach ($record in $handoff.records) {
        $addresses = @([Net.Dns]::GetHostAddresses([string]$record.fqdn) | ForEach-Object { $_.ToString() })
        if ($addresses -notcontains [string]$record.privateIp) {
            throw "Central DNS is not ready for $($record.fqdn). Expected $($record.privateIp); resolved $($addresses -join ', ')."
        }
    }
    Write-Host 'PASS: all handoff FQDNs resolve to their expected private endpoint addresses.' -ForegroundColor Green
}

function Invoke-FinalizeRegister {
    if (-not $Approve) { throw 'FinalizeRegister requires -Approve after central DNS validation.' }
    Write-Phase 'Register app image, Easy Auth, and final apply'
    Assert-CloudAndParameters | Out-Null
    if (-not (Test-Path -LiteralPath $dnsHandoffFile -PathType Leaf)) { throw 'Run Mode Dns before FinalizeRegister.' }
    Assert-CentralDns

    $outputs = Get-Outputs
    $acrName = [string](Get-OutputValue $outputs 'registerAcrName')
    $appName = [string](Get-OutputValue $outputs 'registerAppName')
    $appFqdn = [string](Get-OutputValue $outputs 'registerAppFqdn')
    $vaultName = [string](Get-OutputValue $outputs 'registerKeyVaultName')
    $secretUri = [string](Get-OutputValue $outputs 'registerEasyAuthSecretUri')
    $envName = [string](Get-ParameterValue 'envName' -Required)
    if (@($acrName,$appName,$appFqdn,$vaultName,$secretUri) -contains '') {
        throw 'Register outputs are incomplete. Confirm deployRegisterApp=true in the parameter file.'
    }

    $tag = "poc-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))"
    $loginServer = & az acr show -n $acrName --query loginServer -o tsv
    if ($LASTEXITCODE -ne 0 -or -not $loginServer) { throw 'Could not resolve the register ACR login server.' }
    Push-Location (Join-Path $root 'app\register')
    try {
        & az acr build --registry $acrName --image "copilot-byok-register:$tag" --file Dockerfile .
    }
    finally {
        Pop-Location
    }
    if ($LASTEXITCODE -ne 0) { throw 'Register image build failed. The placeholder revision was left unchanged.' }

    $image = "$loginServer/copilot-byok-register:$tag"
    & az containerapp update -g $ResourceGroup -n $appName --image $image -o none
    if ($LASTEXITCODE -ne 0) { throw 'Register Container App image update failed.' }

    & (Join-Path $PSScriptRoot 'setup-register-entra.ps1') -AppFqdn $appFqdn -KeyVaultName $vaultName -EnvName $envName
    $appId = & az ad app list --display-name "copilot-byok-register-$envName" --query '[0].appId' -o tsv 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $appId) {
        throw 'Register Easy Auth was not configured. An Entra administrator must run scripts/setup-register-entra.ps1 with the displayed local arguments, then rerun FinalizeRegister.'
    }

    & az deployment group create -g $ResourceGroup -n $DeploymentName `
        --template-file $TemplateFile --parameters "@$ParameterFile" `
        registerImage=$image registerEasyAuthClientId=$appId registerEasyAuthSecretKeyVaultUri=$secretUri -o none
    if ($LASTEXITCODE -ne 0) { throw 'Easy Auth final apply failed. Review the exact deployment and avoid an automatic retry.' }
    Write-Host 'PASS: register image deployed and Easy Auth attached.' -ForegroundColor Green
    Write-Host 'Next: run Mode Smoke from the same in-VNet execution point.' -ForegroundColor Yellow
}

function Invoke-Probe {
    param([string] $Name, [string] $Method, [string] $Uri, [hashtable] $Headers, [object] $Body)
    $request = @{
        Method = $Method
        Uri = $Uri
        Headers = $Headers
        TimeoutSec = 60
        SkipHttpErrorCheck = $true
        MaximumRedirection = 0
        ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        $request.Body = ($Body | ConvertTo-Json -Depth 20 -Compress)
        $request.ContentType = 'application/json'
    }
    $response = Invoke-WebRequest @request
    $result = [ordered]@{ name = $Name; status = [int]$response.StatusCode }
    if ($Name -ceq 'models' -and [int]$response.StatusCode -eq 200) {
        $payload = [string]$response.Content | ConvertFrom-Json
        $result.models = @($payload.data | ForEach-Object { [string]$_.id })
    }
    return $result
}

function Invoke-Smoke {
    Write-Phase 'Private POC smoke'
    Assert-CloudAndParameters | Out-Null
    $outputs = Get-Outputs
    $gateway = [string](Get-OutputValue $outputs 'apimGatewayUrl').TrimEnd('/')
    $apimName = [string](Get-OutputValue $outputs 'apimName')
    $model = [string](Get-ParameterValue 'foundryExposedModelName' -Required)
    $registerUrl = [string](Get-OutputValue $outputs 'registerAppUrl')
    $ctx = Invoke-AzJson -Arguments @('account','show') -FailureMessage 'Cannot resolve active subscription for smoke.'
    $arm = (& az cloud show --query 'endpoints.resourceManager' -o tsv).TrimEnd('/')
    $smokeSubscriptions = @(Get-ParameterValue 'smokeSubscriptions' @())
    if (-not $smokeSubscriptions.Count -or -not $smokeSubscriptions[0].name) {
        throw 'At least one smokeSubscriptions entry is required for the control-plane smoke key.'
    }
    $smokeSubscriptionName = [string]$smokeSubscriptions[0].name
    $secretUri = "$arm/subscriptions/$($ctx.id)/resourceGroups/$ResourceGroup/providers/Microsoft.ApiManagement/service/$apimName/subscriptions/$smokeSubscriptionName/listSecrets?api-version=2024-05-01"
    $key = & az rest --method POST --url $secretUri --query primaryKey -o tsv 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $key) { throw "Could not obtain the '$smokeSubscriptionName' smoke key from the control plane." }
    $headers = @{ 'api-key' = $key }
    $results = @()
    $results += Invoke-Probe 'models' 'GET' "$gateway/openai/v1/models" $headers
    $results += Invoke-Probe 'chat' 'POST' "$gateway/openai/v1/chat/completions" $headers @{
        model = $model
        messages = @(@{ role = 'user'; content = 'Reply only: POC OK' })
        max_completion_tokens = 16
    }
    $results += Invoke-Probe 'responses' 'POST' "$gateway/openai/v1/responses" $headers @{
        model = $model
        input = 'Reply only: POC OK'
        max_output_tokens = 16
    }
    $results += Invoke-Probe 'missing-key' 'GET' "$gateway/openai/v1/models" @{}
    if ($registerUrl) {
        $results += Invoke-Probe 'register' 'GET' "$registerUrl/healthz" @{}
    }
    $required = @('models','chat','responses')
    foreach ($name in $required) {
        $result = @($results | Where-Object { $_.name -ceq $name }) | Select-Object -First 1
        if ([int]$result.status -ne 200) { throw "Smoke '$name' returned HTTP $($result.status)." }
    }
    $models = @($results | Where-Object { $_.name -ceq 'models' }) | Select-Object -First 1
    if ($models.models -notcontains $model) { throw "Smoke model discovery did not include '$model'." }
    $missing = @($results | Where-Object { $_.name -ceq 'missing-key' }) | Select-Object -First 1
    if ([int]$missing.status -ne 401) { throw "Missing-key smoke returned HTTP $($missing.status), expected 401." }
    if ($registerUrl) {
        $register = @($results | Where-Object { $_.name -ceq 'register' }) | Select-Object -First 1
        if ([int]$register.status -notin @(200,302,401,403)) { throw "Register health returned HTTP $($register.status)." }
    }
    New-Item -ItemType Directory -Path $validationDir -Force | Out-Null
    @($results) | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $smokeFile -Encoding utf8NoBOM
    $results | ConvertTo-Json -Depth 10 | Write-Host
    Write-Host "PASS: POC smoke completed. Evidence: $smokeFile" -ForegroundColor Green
}

switch ($Mode) {
    'Preflight' { Assert-Preflight }
    'Preview' { Invoke-Preview }
    'Apply' { Invoke-Apply }
    'Dns' { New-DnsHandoff }
    'FinalizeRegister' { Invoke-FinalizeRegister }
    'Smoke' { Invoke-Smoke }
}
