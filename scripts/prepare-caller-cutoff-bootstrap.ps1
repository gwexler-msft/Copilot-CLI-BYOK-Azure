#requires -Version 7.0
[CmdletBinding()]
param(
    [string]$ParametersPath,
    [string]$ResourceGroup,
    [switch]$DefinitionsOnly
)

$ErrorActionPreference = 'Stop'

function Resolve-CallerCutoffBootstrap([bool]$ResourceGroupExists, [string[]]$ApimNames, [string[]]$StateNames) {
    if (-not $ResourceGroupExists -or $ApimNames.Count -eq 0) { return $true }
    if ($ApimNames.Count -gt 1) {
        throw 'Multiple APIM services exist in the deployment resource group; caller cutoff bootstrap is ambiguous.'
    }
    $requiredNames = @(
        'byok-group-monthly-caller-state',
        'byok-group-monthly-native-caller-state'
    )
    $hasJwtCallerState = $StateNames -contains $requiredNames[0]
    $hasNativeCallerState = $StateNames -contains $requiredNames[1]
    if ($hasJwtCallerState -xor $hasNativeCallerState) {
        throw "Caller cutoff state is partial; refusing to reset or continue with inconsistent named values in $($ApimNames[0])."
    }
    return -not ($hasJwtCallerState -and $hasNativeCallerState)
}

if ($DefinitionsOnly) { return }
if ([string]::IsNullOrWhiteSpace($ParametersPath) -or [string]::IsNullOrWhiteSpace($ResourceGroup)) {
    throw 'ParametersPath and ResourceGroup are required unless -DefinitionsOnly is used.'
}
if (-not (Test-Path -LiteralPath $ParametersPath -PathType Leaf)) {
    throw 'The staged deployment parameter file is required.'
}

$groupExists = az group exists --name $ResourceGroup 2>$null
if ($LASTEXITCODE -ne 0) { throw 'Cannot determine whether the deployment resource group exists.' }
$subscriptionId = az account show --query id -o tsv 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($subscriptionId)) {
    throw 'Cannot determine the active Azure subscription for caller cutoff bootstrap.'
}
$apimNames = @()
$existingNames = @()
if ($groupExists -ceq 'true') {
    $apimOutput = az apim list --resource-group $ResourceGroup --query '[].name' -o tsv 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect APIM resources for caller cutoff bootstrap.' }
    $apimNames = @($apimOutput | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($apimNames.Count -eq 1) {
        $stateUrl = "/subscriptions/$subscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.ApiManagement/service/$($apimNames[0])/namedValues?api-version=2024-05-01"
        $stateOutput = az rest --method get --url $stateUrl --query 'value[].name' -o tsv 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect APIM caller cutoff named values.' }
        $existingNames = @($stateOutput | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
}
$bootstrap = Resolve-CallerCutoffBootstrap ($groupExists -ceq 'true') $apimNames $existingNames

$document = Get-Content -LiteralPath $ParametersPath -Raw | ConvertFrom-Json
if ($document.parameters -isnot [pscustomobject]) { throw 'The staged deployment parameter document is invalid.' }
$document.parameters | Add-Member -NotePropertyName bootstrapCallerCutoffState -NotePropertyValue ([pscustomobject]@{ value = $bootstrap }) -Force
[IO.File]::WriteAllText((Resolve-Path -LiteralPath $ParametersPath), ($document | ConvertTo-Json -Depth 100), [Text.UTF8Encoding]::new($false))
Write-Host "[caller-cutoff-bootstrap] bootstrapCallerCutoffState=$($bootstrap.ToString().ToLowerInvariant())"
