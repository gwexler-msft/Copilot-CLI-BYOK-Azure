#requires -Version 7.4
[CmdletBinding()]
param(
    [ValidateSet('Resources','Validation','Activate')][string]$Phase = 'Resources',
    [string]$SubscriptionId,
    [string]$Location = '',
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName = 'AzureUSGovernment',
    [Parameter(Mandatory)][string]$ParametersPath,
    [string]$DeploymentName,
    [string]$BicepExecutable = 'bicep',
    [switch]$WhatIf,
    [switch]$Deploy
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
& (Join-Path $root 'scripts\Use-LocalTools.ps1')
if ($WhatIf -and $Deploy) { throw 'Choose either -WhatIf or -Deploy; they cannot be combined.' }
if ($WhatIf -and $Phase -ne 'Resources') { throw 'Azure what-if is allowed only for the disabled Resources phase.' }
if (($WhatIf -or $Deploy) -and [string]::IsNullOrWhiteSpace($SubscriptionId)) { throw 'An explicit -SubscriptionId is required for Azure what-if or deployment.' }
if ([string]::IsNullOrWhiteSpace($Location)) { $Location = if ($CloudName -ceq 'AzureUSGovernment') { 'usgovvirginia' } else { 'eastus2' } }
$subscriptionArgs = if ($SubscriptionId) { @('--subscription', $SubscriptionId) } else { @() }

$sourceParameters = (Resolve-Path -LiteralPath (Join-Path $root $ParametersPath)).Path
$template = Join-Path $root 'infra\cost-anomaly-detector.bicep'
$rendered = Join-Path ([IO.Path]::GetTempPath()) ('cost-anomaly-' + [guid]::NewGuid().ToString('N') + '.json')
if (-not $DeploymentName) { $DeploymentName = "cost-anomaly-$($Phase.ToLowerInvariant())-$(Get-Date -Format yyyyMMddHHmmss)" }

try {
    & $BicepExecutable build-params $sourceParameters --outfile $rendered
    if ($LASTEXITCODE -ne 0) { throw 'Failed to compile the cost anomaly detector parameters.' }
    $parameters = Get-Content -LiteralPath $rendered -Raw | ConvertFrom-Json -Depth 100
    $parameters.parameters.workflowEnabled.value = $Phase -ne 'Resources'
    $parameters.parameters.alertEnabled.value = $Phase -ceq 'Activate'
    $armAudience = if ($CloudName -ceq 'AzureUSGovernment') { 'https://management.usgovcloudapi.net' } else { 'https://management.azure.com' }
    $monitorAudience = if ($CloudName -ceq 'AzureUSGovernment') { 'https://monitor.azure.us' } else { 'https://monitor.azure.com' }
    $parameters.parameters | Add-Member -NotePropertyName armAudience -NotePropertyValue ([pscustomobject]@{ value = $armAudience }) -Force
    $parameters.parameters | Add-Member -NotePropertyName monitorAudience -NotePropertyValue ([pscustomobject]@{ value = $monitorAudience }) -Force
    $parameters | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $rendered -Encoding utf8NoBOM

    $plan = [ordered]@{
        phase = $Phase
        deploymentName = $DeploymentName
        location = $Location
        template = $template
        parameters = $rendered
        resourceGroupName = $parameters.parameters.resourceGroupName.value
        workspaceResourceId = $parameters.parameters.workspaceResourceId.value
        workflowEnabled = $parameters.parameters.workflowEnabled.value
        alertEnabled = $parameters.parameters.alertEnabled.value
        whatIfRequested = [bool]$WhatIf
        deployRequested = [bool]$Deploy
    }
    $plan | ConvertTo-Json -Depth 10

    if ($WhatIf) {
        az deployment sub what-if @subscriptionArgs --name $DeploymentName --location $Location --template-file $template --parameters $rendered --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw 'Cost anomaly detector Azure what-if failed.' }
    }
    elseif ($Deploy) {
        az deployment sub create @subscriptionArgs --name $DeploymentName --location $Location --template-file $template --parameters $rendered --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw "Cost anomaly detector $Phase deployment failed." }
        if ($Phase -ceq 'Validation') {
            Write-Warning 'Validation phase enabled the workflow and kept the alert disabled. Run the controlled trigger once, verify two summary rows, then redeploy Phase Resources to disable recurrence before RBAC/activation review.'
        }
        elseif ($Phase -ceq 'Activate') {
            Write-Warning 'Activation phase enabled both the daily workflow and scheduled alert. This must follow reviewed one-run evidence and explicit activation approval.'
        }
    }
    else {
        Write-Warning 'Dry run only. No Azure deployment or what-if was performed; use -WhatIf for read-only ARM validation or -Deploy only for the reviewed phase.'
    }
}
finally {
    Remove-Item -LiteralPath $rendered -Force -ErrorAction SilentlyContinue
}
