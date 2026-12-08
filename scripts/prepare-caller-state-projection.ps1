#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$StorageAccountName,
    [string]$UsageSnapshotPath,
    [string]$OutputPath,
    [ValidateRange(1,75)][int]$MaxBlockedCallers = 75,
    [switch]$SimulateEnabled
)

$ErrorActionPreference = 'Stop'

function Get-LatestUsageSnapshot {
    $month = [DateTimeOffset]::UtcNow.ToString('yyyy-MM')
    $blobs = @(az storage blob list --account-name $StorageAccountName --container-name caller-usage --prefix "$month/" --auth-mode login -o json | ConvertFrom-Json)
    if ($LASTEXITCODE -ne 0 -or -not $blobs.Count) { throw 'No current caller-usage snapshot was found.' }
    $latest = $blobs | Sort-Object { [DateTimeOffset]$_.properties.lastModified } -Descending | Select-Object -First 1
    $path = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + '.json')
    az storage blob download --account-name $StorageAccountName --container-name caller-usage --name $latest.name --file $path --auth-mode login --only-show-errors -o none
    if ($LASTEXITCODE -ne 0) { throw 'Failed to download the latest caller-usage snapshot.' }
    try { return @{ Name = $latest.name; Value = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -Depth 100 } }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

$snapshot = if ($UsageSnapshotPath) {
    @{ Name = $UsageSnapshotPath; Value = Get-Content -LiteralPath $UsageSnapshotPath -Raw | ConvertFrom-Json -Depth 100 }
} else {
    Get-LatestUsageSnapshot
}
$rows = @($snapshot.Value.rows | ForEach-Object { ($_[0] | ConvertFrom-Json -Depth 100) } | Where-Object { $_.kind -eq 'caller' })
if (-not $rows.Count) { throw 'Caller snapshot has no caller rows.' }
$incomplete = @($rows | Where-Object { $_.coverage -ne 'Allocated actual complete' })
$candidates = @($rows | Where-Object { $_.coverage -eq 'Allocated actual complete' -and $_.would_block -eq $true })
$jwtKeys = @($candidates | Where-Object { $_.auth_method -in @('entraJwt','oktaJwt') } | ForEach-Object { [string]$_.caller_key } | Sort-Object -Unique)
$nativeKeys = @($candidates | Where-Object { $_.auth_method -eq 'subscriptionKey' } | ForEach-Object { [string]$_.caller_key } | Sort-Object -Unique)

if ($jwtKeys.Count -gt $MaxBlockedCallers -or $nativeKeys.Count -gt $MaxBlockedCallers) { throw 'Projection exceeds the bounded APIM caller-state size.' }
foreach ($key in @($jwtKeys + $nativeKeys)) {
    if ([string]::IsNullOrWhiteSpace($key) -or $key -notmatch '^[A-Za-z0-9_.:@+-]{1,128}$') { throw 'Projection contains an invalid caller key.' }
}

$jwtState = @{ version = 1; period = 'disabled'; blocked = @() }
$nativeState = @{ version = 1; period = 'disabled'; blocked = @() }
$simulationJwtState = if ($SimulateEnabled) { @{ version = 1; period = [DateTimeOffset]::UtcNow.ToString('yyyy-MM'); blocked = @($jwtKeys); observed_blocked_count = $jwtKeys.Count } } else { $null }
$simulationNativeState = if ($SimulateEnabled) { @{ version = 1; period = [DateTimeOffset]::UtcNow.ToString('yyyy-MM'); blocked = @($nativeKeys); observed_blocked_count = $nativeKeys.Count } } else { $null }
$artifact = [ordered]@{
    schemaVersion = 1
    sourceSnapshot = $snapshot.Name
    generatedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
    enforcementEnabled = $false
    callerRows = $rows.Count
    incompleteRows = $incomplete.Count
    observedJwtCandidates = $jwtKeys.Count
    observedNativeCandidates = $nativeKeys.Count
    jwtStateBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($jwtState | ConvertTo-Json -Compress)))
    nativeStateBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($nativeState | ConvertTo-Json -Compress)))
    jwtState = $jwtState
    nativeState = $nativeState
    simulation = if ($SimulateEnabled) { [ordered]@{
        enforcementEnabled = $true
        jwtState = $simulationJwtState
        nativeState = $simulationNativeState
        apimWriteAuthorized = $false
    } } else { $null }
}
if (-not $OutputPath) { $OutputPath = Join-Path ([IO.Path]::GetTempPath()) ('caller-state-projection-' + [guid]::NewGuid().ToString('N') + '.json') }
$artifact | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $OutputPath -Encoding utf8NoBOM
$artifact | ConvertTo-Json -Depth 10 -Compress
Write-Warning 'Projection is observation-only: both production states remain disabled and empty. This script never writes APIM.'
