#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$StorageAccountName,
    [Parameter(Mandatory)][string]$ApprovedRatePath,
    [string]$RateCandidatePath,
    [string]$UsageSnapshotPath,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$WorkspaceResourceId,
    [Parameter(Mandatory)][string]$ApplicationInsightsResourceId,
    [Parameter(Mandatory)][string]$AppRoleName,
    [ValidateRange(1,31)][int]$AllocationSnapshotMaxAgeDays = 3,
    [string]$DeploymentName = "caller-rate-workbook-$(Get-Date -Format 'yyyyMMddHHmmss')",
    [switch]$Promote
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$workbookTemplate = Join-Path $root 'infra\group-usage-workbook.bicep'
$prepareScript = Join-Path $PSScriptRoot 'prepare-caller-rate-promotion.ps1'
$temporary = [IO.Directory]::CreateTempSubdirectory('caller-rate-workbook-').FullName
$promoted = $false
$previousApproved = Join-Path $temporary 'previous-approved-rates.json'
$candidatePath = Join-Path $temporary 'approved-candidate.json'
$paramsPath = Join-Path $temporary 'workbook-parameters.json'

try {
    if ($Promote) {
        az storage blob download --account-name $StorageAccountName --container-name rates-approved --name current.json --file $previousApproved --auth-mode login --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) { throw 'Cannot back up the current approved rate blob; no promotion was attempted.' }
    }

    $prepareArgs = @{
        StorageAccountName = $StorageAccountName
        ApprovedRatePath = $ApprovedRatePath
        RateCandidatePath = $RateCandidatePath
        UsageSnapshotPath = $UsageSnapshotPath
        OutputPath = $candidatePath
    }
    $candidateResult = & $prepareScript @prepareArgs | ConvertFrom-Json -Depth 100
    $candidate = Get-Content -LiteralPath $candidatePath -Raw | ConvertFrom-Json -Depth 100
    $candidateHash = (Get-FileHash -LiteralPath $candidatePath -Algorithm SHA256).Hash

    $parameters = @{
        workspaceResourceId = @{ value = $WorkspaceResourceId }
        applicationInsightsResourceId = @{ value = $ApplicationInsightsResourceId }
        appRoleName = @{ value = $AppRoleName }
        workbookEnabled = @{ value = $true }
        effectiveModelRates = @{ value = $candidate.models }
        effectiveModelRatesAsOfDate = @{ value = $candidate.asOfDateUtc }
        allocationSnapshotMaxAgeDays = @{ value = $AllocationSnapshotMaxAgeDays }
        callerMonthlyOverrides = @{ value = @() }
    }
    @{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = $parameters
    } | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $paramsPath -Encoding utf8NoBOM

    if (-not $Promote) {
        bicep build $workbookTemplate --outfile (Join-Path $temporary 'workbook-template.json')
        if ($LASTEXITCODE -ne 0) { throw 'Workbook template validation failed during dry run.' }
        [ordered]@{
            Action = 'DryRunOnly'
            CandidateAgeHours = $candidateResult.CandidateAgeHours
            CandidateHashSha256 = $candidateHash
            Models = $candidateResult.Models
            ApprovedBlobChanged = $false
            WorkbookDeployed = $false
        } | ConvertTo-Json -Depth 10
        Write-Warning 'Dry run only. No approved blob or Workbook was changed.'
        return
    }

    try {
        az storage blob upload --account-name $StorageAccountName --container-name rates-approved --name current.json --file $candidatePath --auth-mode login --overwrite true --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) { throw 'Approved-rate promotion failed.' }
        $promoted = $true

        $readbackPath = Join-Path $temporary 'approved-readback.json'
        az storage blob download --account-name $StorageAccountName --container-name rates-approved --name current.json --file $readbackPath --auth-mode login --only-show-errors -o none
        if ($LASTEXITCODE -ne 0 -or (Get-FileHash -LiteralPath $readbackPath -Algorithm SHA256).Hash -cne $candidateHash) {
            throw 'Approved-rate readback did not match the validated candidate hash.'
        }

        $deployment = az deployment group create -g $ResourceGroupName --name $DeploymentName --template-file $workbookTemplate --parameters "@$paramsPath" --only-show-errors -o json | ConvertFrom-Json -Depth 100
        if ($LASTEXITCODE -ne 0 -or $deployment.properties.provisioningState -cne 'Succeeded') { throw 'Workbook deployment did not succeed.' }

        [ordered]@{
            Action = 'PromotedAndWorkbookRefreshed'
            CandidateAgeHours = $candidateResult.CandidateAgeHours
            CandidateHashSha256 = $candidateHash
            ApprovedSnapshotAsOf = $candidate.asOfDateUtc
            WorkbookDeployment = $DeploymentName
            WorkbookResourceId = $deployment.properties.outputs.workbookResourceId.value
            ApprovedBlobChanged = $true
            WorkbookDeployed = $true
            CallerCutoffChanged = $false
        } | ConvertTo-Json -Depth 10
    } catch {
        if ($promoted -and (Test-Path -LiteralPath $previousApproved)) {
            az storage blob upload --account-name $StorageAccountName --container-name rates-approved --name current.json --file $previousApproved --auth-mode login --overwrite true --only-show-errors -o none
        }
        throw
    }
} finally {
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
