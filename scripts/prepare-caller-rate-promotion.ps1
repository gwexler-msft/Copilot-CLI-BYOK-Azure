#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$StorageAccountName,
    [Parameter(Mandatory)][string]$ApprovedRatePath,
    [string]$RateCandidatePath,
    [string]$UsageSnapshotPath,
    [string]$OutputPath,
    [switch]$Promote
)

$ErrorActionPreference = 'Stop'

function Get-LatestBlob([string]$Container, [string]$Prefix) {
    $blobs = @(az storage blob list --account-name $StorageAccountName --container-name $Container --prefix $Prefix --auth-mode login -o json | ConvertFrom-Json)
    if ($LASTEXITCODE -ne 0 -or -not $blobs.Count) { throw "No candidate blobs found in $Container/$Prefix." }
    $latest = $blobs | Sort-Object { [DateTimeOffset]$_.properties.lastModified } -Descending | Select-Object -First 1
    $path = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + '.json')
    az storage blob download --account-name $StorageAccountName --container-name $Container --name $latest.name --file $path --auth-mode login --only-show-errors -o none
    if ($LASTEXITCODE -ne 0) { throw "Failed to download $Container/$($latest.name)." }
    try { return @{ Name = $latest.name; Value = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -Depth 100 } }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

function Test-MeterModel([string]$Meter) {
    if ($Meter -match '^5\.6 sol ') { return 'gpt-5.6-sol' }
    if ($Meter -match '^5\.6 luna ') { return 'gpt-5.6-luna' }
    if ($Meter -match '^5\.6 terra ') { return 'gpt-5.6-terra' }
    if ($Meter -match '^GPT 5\.1 ') { return 'gpt-5.1' }
    throw "Unmapped Cost Management meter: $Meter"
}

$approved = Get-Content -LiteralPath $ApprovedRatePath -Raw | ConvertFrom-Json -Depth 100
$month = [DateTimeOffset]::UtcNow.ToString('yyyy-MM')
$rateCandidate = if ($RateCandidatePath) {
    @{ Name = $RateCandidatePath; Value = Get-Content -LiteralPath $RateCandidatePath -Raw | ConvertFrom-Json -Depth 100 }
} else {
    Get-LatestBlob 'rates-candidates' "$month/"
}
$usageSnapshot = if ($UsageSnapshotPath) {
    @{ Name = $UsageSnapshotPath; Value = Get-Content -LiteralPath $UsageSnapshotPath -Raw | ConvertFrom-Json -Depth 100 }
} else {
    Get-LatestBlob 'caller-usage' "$month/"
}

if ($rateCandidate.Value.approval_required -ne $true) { throw 'Candidate is not explicitly marked approval-required.' }
if ($rateCandidate.Value.approved_snapshot_unchanged -ne $true) { throw 'Candidate does not prove approved controls remained unchanged.' }
$candidateAgeHours = ([DateTimeOffset]::UtcNow - [DateTimeOffset]$rateCandidate.Value.as_of_utc).TotalHours
if ($candidateAgeHours -lt 0 -or $candidateAgeHours -gt 24) { throw "Candidate is outside the 24-hour promotion window: $candidateAgeHours hours." }

$usageRows = @($usageSnapshot.Value.rows | ForEach-Object { ($_[0] | ConvertFrom-Json -Depth 100) })
$modelRows = @($usageRows | Where-Object { $_.kind -eq 'model' })
if ($modelRows.Count -ne $approved.models.Count) { throw "Expected $($approved.models.Count) model reference rows, found $($modelRows.Count)." }

$columns = @($rateCandidate.Value.columns.name)
$requiredColumns = @('PreTaxCost','UsageQuantity','Meter','ResourceId','Currency')
foreach ($column in $requiredColumns) {
    if ($columns -notcontains $column) { throw "Cost candidate is missing column $column." }
}
$actualByModel = @{}
foreach ($row in @($rateCandidate.Value.rows)) {
    $values = @($row)
    $meter = [string]$values[[array]::IndexOf($columns, 'Meter')]
    $currency = [string]$values[[array]::IndexOf($columns, 'Currency')]
    $cost = [decimal]$values[[array]::IndexOf($columns, 'PreTaxCost')]
    if ($currency -cne 'USD' -or $cost -lt 0) { throw "Invalid Cost Management row for meter $meter." }
    $model = Test-MeterModel $meter
    if (-not $actualByModel.ContainsKey($model)) { $actualByModel[$model] = [decimal]0 }
    $actualByModel[$model] += $cost
}

$promoted = $approved | ConvertTo-Json -Depth 100 | ConvertFrom-Json -Depth 100
$promoted.observedMonth = $month
$promoted.asOfDateUtc = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-dd')
foreach ($model in $promoted.models) {
    $reference = @($modelRows | Where-Object { @($_.models).Count -eq 1 -and [string]@($_.models)[0] -ceq $model.model })
    if ($reference.Count -ne 1 -or $reference[0].coverage -cne 'Model reference complete') { throw "Model reference is incomplete for $($model.model)." }
    if (-not $actualByModel.ContainsKey($model.model)) { throw "Cost Management actual is missing for $($model.model)." }
    $actual = [decimal]$actualByModel[$model.model]
    $referenceCost = [decimal]$reference[0].reference_equivalent_usd
    if ($actual -lt 0 -or $referenceCost -le 0) { throw "Invalid actual/reference values for $($model.model)." }
    $factor = $actual / $referenceCost
    if ($factor -le 0 -or $factor -gt 10) { throw "Allocation factor outside reviewed safety range for $($model.model): $factor" }
    $model.costManagementActualUsdMonthToDate = $actual.ToString([Globalization.CultureInfo]::InvariantCulture)
    $model.referenceUsdMonthToDate = $referenceCost.ToString([Globalization.CultureInfo]::InvariantCulture)
    $model.costManagementAllocationFactor = [Math]::Round([double]$factor, 8).ToString([Globalization.CultureInfo]::InvariantCulture)
}

if (-not $OutputPath) { $OutputPath = Join-Path ([IO.Path]::GetTempPath()) "approved-rates-$($promoted.asOfDateUtc).json" }
$promoted | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $OutputPath -Encoding utf8NoBOM
$result = [ordered]@{ OutputPath = $OutputPath; RateCandidate = $rateCandidate.Name; UsageSnapshot = $usageSnapshot.Name; CandidateAgeHours = [Math]::Round($candidateAgeHours, 2); Models = @($promoted.models | Select-Object model,costManagementActualUsdMonthToDate,referenceUsdMonthToDate,costManagementAllocationFactor); Promoted = $false }
if ($Promote) {
    az storage blob upload --account-name $StorageAccountName --container-name rates-approved --name current.json --file $OutputPath --auth-mode login --overwrite true --only-show-errors -o none
    if ($LASTEXITCODE -ne 0) { throw 'Explicit approved-rate promotion failed.' }
    $result.Promoted = $true
}
$result | ConvertTo-Json -Depth 10
if (-not $Promote) { Write-Warning 'Dry run only. Approved controls were not changed; use -Promote only after explicit approval.' }
