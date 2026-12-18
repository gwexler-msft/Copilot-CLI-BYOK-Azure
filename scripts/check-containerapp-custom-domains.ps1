#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ParameterFile,
    [Parameter(Mandatory)][string]$ParameterName,
    [string]$EnabledParameterName = '',
    [string]$ResourceGroup = '',
    [string]$AppName = '',
    [string]$ServiceTag = '',
    [switch]$AllowMissingResourceGroup
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($AppName) -and [string]::IsNullOrWhiteSpace($ServiceTag)) {
    throw 'Specify either AppName or ServiceTag.'
}
if (-not (Test-Path -LiteralPath $ParameterFile -PathType Leaf)) {
    throw 'The deployment parameter file is required.'
}

$document = Get-Content -Raw -LiteralPath $ParameterFile | ConvertFrom-Json
$params = $document.parameters
if ($params -isnot [pscustomobject]) { throw 'The deployment parameter document is invalid.' }

function Resolve-Value([string]$Name, $Default) {
    if ($params.PSObject.Properties.Name -cnotcontains $Name) { return $Default }
    $value = $params.$Name.value
    if ($value -is [string] -and $value -match '^\$\{([A-Za-z_][A-Za-z0-9_]*)\}$') {
        return [Environment]::GetEnvironmentVariable($Matches[1])
    }
    return $value
}

if ($EnabledParameterName) {
    $enabled = Resolve-Value $EnabledParameterName $false
    if ($enabled -isnot [bool]) { throw "$EnabledParameterName must be a JSON boolean." }
    if (-not $enabled) { return }
}
$desired = @(Resolve-Value $ParameterName @())
$desiredCanonical = @()
$seenNames = @{}
foreach ($domain in $desired) {
    if ($domain -isnot [pscustomobject] -or
        $domain.name -isnot [string] -or [string]::IsNullOrWhiteSpace($domain.name) -or
        $domain.certificateId -isnot [string] -or [string]::IsNullOrWhiteSpace($domain.certificateId) -or
        $domain.bindingType -isnot [string] -or $domain.bindingType -cnotin @('SniEnabled', 'Disabled')) {
        throw "$ParameterName entries require name, certificateId and bindingType (SniEnabled or Disabled)."
    }
    $name = $domain.name.Trim().ToLowerInvariant()
    if ($seenNames.ContainsKey($name)) { throw "$ParameterName contains duplicate domain names." }
    $seenNames[$name] = $true
    $desiredCanonical += [pscustomobject]@{
        name = $name
        certificateId = $domain.certificateId.Trim().ToLowerInvariant()
        bindingType = $domain.bindingType.ToLowerInvariant()
    }
}

if ([string]::IsNullOrWhiteSpace($ResourceGroup)) {
    if ($AllowMissingResourceGroup) {
        Write-Host '[custom-domains] Resource group is not available yet; first-time provision has no existing Container App to preserve.'
        return
    }
    throw 'ResourceGroup is required for a custom-domain-preserving full provision.'
}

$appsJson = az containerapp list --resource-group $ResourceGroup --output json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect Container App custom domains; refusing the full provision.' }
$apps = @($appsJson | ConvertFrom-Json)
$matching = @($apps | Where-Object {
    if ($AppName) { $_.name -ceq $AppName }
    else { $_.tags.'azd-service-name' -ceq $ServiceTag }
})
if ($matching.Count -gt 1) { throw 'Multiple matching Container Apps were found; refusing an ambiguous full provision.' }
if ($matching.Count -eq 0) {
    Write-Host '[custom-domains] No existing matching Container App; full provision is allowed.'
    return
}

$live = @($matching[0].properties.configuration.ingress.customDomains)
if ($live.Count -eq 0) {
    Write-Host '[custom-domains] Existing Container App has no custom domains; full provision is allowed.'
    return
}
$liveCanonical = @($live | ForEach-Object {
    [pscustomobject]@{
        name = ([string]$_.name).Trim().ToLowerInvariant()
        certificateId = ([string]$_.certificateId).Trim().ToLowerInvariant()
        bindingType = ([string]$_.bindingType).ToLowerInvariant()
    }
})
$desiredJson = $desiredCanonical | Sort-Object name, certificateId, bindingType | ConvertTo-Json -Depth 5 -Compress
$liveJson = $liveCanonical | Sort-Object name, certificateId, bindingType | ConvertTo-Json -Depth 5 -Compress
if ($desiredJson -cne $liveJson) {
    throw "$ParameterName does not fully represent the existing Container App custom-domain bindings. Supply the approved live bindings or use a targeted ingress-omitting update; refusing the full provision."
}
Write-Host '[custom-domains] Existing custom-domain bindings exactly match approved deployment inputs.'
