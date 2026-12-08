#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$QueryBundlePath,
    [Parameter(Mandatory)][string]$CallerAttributionPath,
    [Parameter(Mandatory)][string]$GroupModelAttributionPath,
    [Parameter(Mandatory)][string]$DailyModelAttributionPath,
    [Parameter(Mandatory)][string]$HourlyDemandPath,
    [Parameter(Mandatory)][string]$CostDetailedPath,
    [Parameter(Mandatory)][string]$CostDailyPath,
    [Parameter(Mandatory)][ValidateLength(1, 200)][string]$ReportTitle,
    [Parameter(Mandatory)][ValidateLength(1, 500)][string]$ClassificationNotice,
    [Parameter(Mandatory)][string]$OutputPath,
    [string]$GeneratedAtUtc = ([DateTimeOffset]::UtcNow.ToString('o'))
)

$ErrorActionPreference = 'Stop'
$repositoryRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'apim-executive-report.ps1')

$destination = Assert-ApimExecutiveOutputPath -Path $OutputPath -RepositoryRoot $repositoryRoot
$generatedAt = ConvertTo-ApimExecutiveUtc $GeneratedAtUtc
$controlledPaths = [ordered]@{
    queryBundle = (Assert-ApimExecutiveControlledInputPath $QueryBundlePath $repositoryRoot 'The rendered query bundle')
    callerAttribution = (Assert-ApimExecutiveControlledInputPath $CallerAttributionPath $repositoryRoot 'Caller attribution evidence')
    groupModelAttribution = (Assert-ApimExecutiveControlledInputPath $GroupModelAttributionPath $repositoryRoot 'Group/model attribution evidence')
    dailyModelAttribution = (Assert-ApimExecutiveControlledInputPath $DailyModelAttributionPath $repositoryRoot 'Daily/model attribution evidence')
    hourlyDemand = (Assert-ApimExecutiveControlledInputPath $HourlyDemandPath $repositoryRoot 'Hourly demand evidence')
    costDetailed = (Assert-ApimExecutiveControlledInputPath $CostDetailedPath $repositoryRoot 'Detailed Cost Management evidence')
    costDaily = (Assert-ApimExecutiveControlledInputPath $CostDailyPath $repositoryRoot 'Daily Cost Management evidence')
}
$queryPath = $controlledPaths.queryBundle
$queryBytes = [IO.File]::ReadAllBytes($queryPath)
$queryBundle = [Text.Encoding]::UTF8.GetString($queryBytes).TrimStart([char]0xfeff) | ConvertFrom-Json -Depth 100
if ($queryBundle.schemaVersion -ne 1 -or $queryBundle.period.month -cnotmatch '^\d{4}-(?:0[1-9]|1[0-2])$' -or
    $null -eq $queryBundle.logAnalytics -or $null -eq $queryBundle.costManagement -or
    $queryBundle.queryMetadata.defaultMonthlyUsdTarget -le 0 -or
    $queryBundle.queryMetadata.rateSnapshotSha256 -cnotmatch '^[0-9a-fA-F]{64}$') {
    throw 'The query bundle is missing required schema, period, query, target or reviewed-rate metadata.'
}
if ((ConvertTo-Json -InputObject $queryBundle -Depth 100 -Compress) -cmatch '__BYOK_[A-Z0-9_]+__') {
    throw 'The query bundle contains unresolved placeholders.'
}

$inputs = [ordered]@{
    callerAttribution = (Read-ApimExecutiveEvidenceRows $controlledPaths.callerAttribution)
    groupModelAttribution = (Read-ApimExecutiveEvidenceRows $controlledPaths.groupModelAttribution)
    dailyModelAttribution = (Read-ApimExecutiveEvidenceRows $controlledPaths.dailyModelAttribution)
    hourlyDemand = (Read-ApimExecutiveEvidenceRows $controlledPaths.hourlyDemand)
    costDetailed = (Read-ApimExecutiveEvidenceRows $controlledPaths.costDetailed)
    costDaily = (Read-ApimExecutiveEvidenceRows $controlledPaths.costDaily)
}
Assert-ApimExecutiveEvidenceColumns 'Caller attribution' $inputs.callerAttribution.rows @(
    'Tier', 'Surface', 'CallerName', 'CallerId', 'TotalTokens', 'ReferenceEquivalentUsd',
    'AllocatedActualUsd', 'Coverage', 'MonthlyUsdTarget'
)
Assert-ApimExecutiveEvidenceColumns 'Group/model attribution' $inputs.groupModelAttribution.rows @(
    'Tier', 'Model', 'TotalTokens', 'ReferenceEquivalentUsd', 'AllocatedActualUsd', 'Coverage'
)
Assert-ApimExecutiveEvidenceColumns 'Daily/model attribution' $inputs.dailyModelAttribution.rows @(
    'DayUtc', 'Model', 'TotalTokens', 'ReferenceEquivalentUsd', 'AttributedActualUsd', 'Coverage'
)
Assert-ApimExecutiveEvidenceColumns 'Hourly demand' $inputs.hourlyDemand.rows @(
    'LocalDate', 'LocalDayOfWeek', 'LocalHour', 'TotalTokens', 'InvalidValues'
)
Assert-ApimExecutiveEvidenceColumns 'Detailed Cost Management' $inputs.costDetailed.rows @('PreTaxCost')
Assert-ApimExecutiveEvidenceColumns 'Daily Cost Management' $inputs.costDaily.rows @('UsageDate', 'PreTaxCost')

$sources = [Collections.Generic.List[object]]::new()
$sources.Add([ordered]@{
    name = 'queryBundle'
    fileName = [IO.Path]::GetFileName($queryPath)
    sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($queryBytes)).ToLowerInvariant()
})
foreach ($entry in $inputs.GetEnumerator()) {
    $sources.Add([ordered]@{ name = $entry.Key; fileName = $entry.Value.fileName; sha256 = $entry.Value.sha256 })
}

$bundle = [ordered]@{
    schemaVersion = 1
    metadata = [ordered]@{
        reportTitle = $ReportTitle
        classificationNotice = $ClassificationNotice
        reportingMonth = $queryBundle.period.month
        fromUtc = $queryBundle.period.fromUtc
        untilUtcExclusive = $queryBundle.period.untilUtcExclusive
        generatedAtUtc = $generatedAt.ToString('o')
        localTimeZone = $queryBundle.queryMetadata.localTimeZone
        monthlyTargetPerCaller = $queryBundle.queryMetadata.defaultMonthlyUsdTarget
        allocationSnapshotAsOf = $queryBundle.queryMetadata.allocationSnapshotAsOf
        maximumAllocationFreshnessDays = $queryBundle.queryMetadata.maximumAllocationFreshnessDays
        rateSnapshot = [ordered]@{ sha256 = ([string]$queryBundle.queryMetadata.rateSnapshotSha256).ToLowerInvariant() }
        sources = @($sources)
    }
    callerAttribution = @($inputs.callerAttribution.rows)
    groupModelAttribution = @($inputs.groupModelAttribution.rows)
    dailyModelAttribution = @($inputs.dailyModelAttribution.rows)
    hourlyDemand = @($inputs.hourlyDemand.rows)
    costDetailed = @($inputs.costDetailed.rows)
    costDaily = @($inputs.costDaily.rows)
}

$json = ConvertTo-Json -InputObject $bundle -Depth 100
$completed = $false
$created = $false
$stream = $null
try {
    $stream = [IO.File]::Open($destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $created = $true
    $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
    try { $writer.Write($json) } finally { $writer.Dispose() }
    $completed = $true
} finally {
    if ($stream) { $stream.Dispose() }
    if (-not $completed -and $created) { Remove-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue }
}
Write-Output $destination
