#requires -Version 7.4
[CmdletBinding()]
param()

function ConvertTo-ApimExecutiveUtc {
    param([Parameter(Mandatory)]$Value)
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) {
        return ([DateTimeOffset]$Value).ToUniversalTime()
    }
    if ($Value -isnot [string] -or $Value -cnotmatch '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z') {
        throw 'Executive-report timestamps require an explicit UTC offset.'
    }
    [DateTimeOffset]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
}

function ConvertTo-ApimExecutiveInvariantDecimal {
    param(
        [Parameter(Mandatory)]$Value,
        [Parameter(Mandatory)][string]$Name,
        [switch]$AllowZero
    )
    $number = [decimal]0
    if ($Value -is [bool] -or -not [decimal]::TryParse(
        [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture),
        [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$number
    ) -or $number -lt 0 -or (-not $AllowZero -and $number -eq 0)) {
        throw "$Name must be a finite invariant $(if ($AllowZero) {'nonnegative'} else {'positive'}) number."
    }
    $number
}

function Assert-ApimExecutiveOutputPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$RepositoryRoot
    )
    $fullPath = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetFullPath($RepositoryRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if ($fullPath.StartsWith($root, $comparison)) {
        throw 'Generated executive reports, bundles and audits must be written outside the source checkout.'
    }
    $parent = Split-Path -Parent $fullPath
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        throw 'Choose an executive-report output in an existing directory.'
    }
    if (Test-Path -LiteralPath $fullPath) {
        throw 'Executive-report outputs are immutable; choose a new filename.'
    }
    $fullPath
}

function Assert-ApimExecutiveControlledInputPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][string]$Name
    )
    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $root = [IO.Path]::GetFullPath($RepositoryRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if ($resolved.Equals($root, $comparison) -or $resolved.StartsWith($root + [IO.Path]::DirectorySeparatorChar, $comparison)) {
        throw "$Name contains controlled or environment-specific report material and must remain outside the source checkout."
    }
    $resolved
}

function Read-ApimExecutiveRateSnapshot {
    param([Parameter(Mandatory)][string]$Path)
    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $snapshot = Get-Content -LiteralPath $resolved -Raw -ErrorAction Stop | ConvertFrom-Json -Depth 100
    if (($snapshot.schemaVersion -isnot [int] -and $snapshot.schemaVersion -isnot [long]) -or $snapshot.schemaVersion -ne 1 -or
        $snapshot.currency -cne 'USD' -or $snapshot.asOfDateUtc -isnot [string] -or
        $snapshot.asOfDateUtc -cnotmatch '\A\d{4}-\d{2}-\d{2}\z' -or -not @($snapshot.models).Count) {
        throw 'The reviewed rate snapshot requires schema version 1, USD currency, an as-of date and model rows.'
    }
    $asOfDate = [DateTime]::MinValue
    if (-not [DateTime]::TryParseExact($snapshot.asOfDateUtc, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::None, [ref]$asOfDate)) {
        throw 'The reviewed rate snapshot as-of date is not a valid calendar date.'
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $models = foreach ($model in @($snapshot.models)) {
        if ($model.model -isnot [string] -or $model.model -cnotmatch '\A[a-z0-9][a-z0-9.-]{0,79}\z' -or -not $names.Add($model.model)) {
            throw 'Rate snapshots require unique lowercase model identifiers.'
        }
        [ordered]@{
            model = $model.model
            uncachedInputUsdPerMillion = ConvertTo-ApimExecutiveInvariantDecimal $model.uncachedInputUsdPerMillion 'uncached input rate' -AllowZero
            cachedInputUsdPerMillion = ConvertTo-ApimExecutiveInvariantDecimal $model.cachedInputUsdPerMillion 'cached input rate' -AllowZero
            outputUsdPerMillion = ConvertTo-ApimExecutiveInvariantDecimal $model.outputUsdPerMillion 'output rate' -AllowZero
            costManagementAllocationFactor = ConvertTo-ApimExecutiveInvariantDecimal $model.costManagementAllocationFactor 'allocation factor'
        }
    }
    [ordered]@{
        path = $resolved
        asOfDateUtc = $snapshot.asOfDateUtc
        models = @($models)
        sha256 = (Get-FileHash -LiteralPath $resolved -Algorithm SHA256).Hash
    }
}

function ConvertTo-ApimExecutiveRateRows {
    param([Parameter(Mandatory)]$RateSnapshot)
    @($RateSnapshot.models | ForEach-Object {
        $values = @(
            (ConvertTo-Json -InputObject $_.model -Compress),
            $_.uncachedInputUsdPerMillion.ToString([Globalization.CultureInfo]::InvariantCulture),
            $_.cachedInputUsdPerMillion.ToString([Globalization.CultureInfo]::InvariantCulture),
            $_.outputUsdPerMillion.ToString([Globalization.CultureInfo]::InvariantCulture),
            $_.costManagementAllocationFactor.ToString([Globalization.CultureInfo]::InvariantCulture)
        )
        '  ' + ($values -join ', ')
    }) -join ",`n"
}

function Expand-ApimExecutiveQueryTemplate {
    param(
        [Parameter(Mandatory)][string]$TemplatePath,
        [Parameter(Mandatory)][hashtable]$Substitutions
    )
    $template = Get-Content -LiteralPath $TemplatePath -Raw -ErrorAction Stop
    foreach ($key in $Substitutions.Keys) {
        $matches = [regex]::Matches($template, [regex]::Escape($key)).Count
        if ($matches -ne 1) { throw "Executive query template must contain exactly one $key placeholder." }
        $template = $template.Replace($key, [string]$Substitutions[$key])
    }
    if ($template -cmatch '__BYOK_[A-Z0-9_]+__') { throw 'Executive query template contains unresolved placeholders.' }
    $template
}

function New-ApimExecutiveCostQuery {
    param(
        [Parameter(Mandatory)][DateTimeOffset]$FromUtc,
        [Parameter(Mandatory)][DateTimeOffset]$UntilUtc,
        [Parameter(Mandatory)][string]$CostResourceId,
        [ValidateSet('None', 'Daily')][string]$Granularity,
        [switch]$GroupByMeter
    )
    $dataset = [ordered]@{
        granularity = $Granularity
        aggregation = [ordered]@{ totalCost = [ordered]@{ name = 'PreTaxCost'; function = 'Sum' } }
        filter = [ordered]@{ dimensions = [ordered]@{ name = 'ResourceId'; operator = 'In'; values = @($CostResourceId) } }
    }
    if ($GroupByMeter) {
        $dataset.grouping = @(
            [ordered]@{ type = 'Dimension'; name = 'Meter' },
            [ordered]@{ type = 'Dimension'; name = 'ResourceId' }
        )
    }
    [ordered]@{
        type = 'ActualCost'
        timeframe = 'Custom'
        timePeriod = [ordered]@{ from = $FromUtc.ToString('o'); to = $UntilUtc.ToString('o') }
        dataset = $dataset
    }
}

function New-ApimExecutiveReportQueryBundle {
    param(
        [Parameter(Mandatory)][string]$Month,
        [Parameter(Mandatory)]$AsOfUtc,
        [Parameter(Mandatory)][guid]$SubscriptionId,
        [Parameter(Mandatory)][string]$AppInsightsResourceId,
        [Parameter(Mandatory)][string]$GatewayRole,
        [Parameter(Mandatory)][string]$CostResourceId,
        [Parameter(Mandatory)][decimal]$DefaultMonthlyUsdTarget,
        [Parameter(Mandatory)][string]$RateSnapshotPath,
        [ValidateRange(0,31)][int]$MaximumAllocationFreshnessDays = 3,
        [ValidateLength(1,128)][string]$LocalTimeZone = 'America/New_York',
        [string]$TemplateDirectory = (Join-Path $PSScriptRoot '..\monitoring\kql')
    )
    if ($Month -cnotmatch '\A\d{4}-(?:0[1-9]|1[0-2])\z' -or $SubscriptionId -eq [guid]::Empty -or
        $AppInsightsResourceId -cnotmatch '\A/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/[Mm]icrosoft\.[Ii]nsights/components/[A-Za-z0-9._()-]+\z' -or
        $CostResourceId -cnotmatch '\A/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/[A-Za-z0-9.]+(?:/[A-Za-z0-9._()-]+/[A-Za-z0-9._()-]+)+\z' -or
        [string]::IsNullOrWhiteSpace($GatewayRole) -or $GatewayRole.Length -gt 256 -or $GatewayRole -match '[\x00-\x1f]' -or
        $LocalTimeZone -notmatch '\A[A-Za-z_+-]+(?:/[A-Za-z_+-]+)+\z') {
        throw 'Set a valid UTC month, subscription-scoped resources, telemetry role and IANA local time zone.'
    }
    $subscriptionPrefix = '/subscriptions/' + $SubscriptionId.ToString() + '/'
    if (-not $AppInsightsResourceId.StartsWith($subscriptionPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        -not $CostResourceId.StartsWith($subscriptionPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Executive-report resources must belong to the selected subscription.'
    }
    $target = ConvertTo-ApimExecutiveInvariantDecimal $DefaultMonthlyUsdTarget 'default monthly target'
    $from = [DateTimeOffset]::ParseExact(
        $Month + '-01T00:00:00+00:00',
        "yyyy-MM-dd'T'HH:mm:sszzz",
        [Globalization.CultureInfo]::InvariantCulture
    )
    $until = ConvertTo-ApimExecutiveUtc $AsOfUtc
    if ($until -le $from) { throw 'The requested month has no historical executive-report interval.' }
    if ($until -gt $from.AddMonths(1)) { $until = $from.AddMonths(1) }
    $rates = Read-ApimExecutiveRateSnapshot $RateSnapshotPath
    $allocationAsOf = $rates.asOfDateUtc + 'T00:00:00.0000000Z'
    $common = @{
        __BYOK_FROM_UTC__ = $from.UtcDateTime.ToString('o')
        __BYOK_UNTIL_UTC__ = $until.UtcDateTime.ToString('o')
        __BYOK_INSIGHTS_ID__ = (ConvertTo-Json -InputObject $AppInsightsResourceId -Compress)
        __BYOK_GATEWAY_ROLE__ = (ConvertTo-Json -InputObject $GatewayRole -Compress)
        __BYOK_ALLOCATION_AS_OF__ = $allocationAsOf
        __BYOK_MAX_FRESHNESS_DAYS__ = $MaximumAllocationFreshnessDays.ToString([Globalization.CultureInfo]::InvariantCulture)
        __BYOK_RATE_ROWS__ = ConvertTo-ApimExecutiveRateRows $rates
    }
    $targetSubstitutions = @{} + $common
    $targetSubstitutions.__BYOK_MONTHLY_TARGET__ = $target.ToString([Globalization.CultureInfo]::InvariantCulture)
    $hourlySubstitutions = @{
        __BYOK_FROM_UTC__ = $common.__BYOK_FROM_UTC__
        __BYOK_UNTIL_UTC__ = $common.__BYOK_UNTIL_UTC__
        __BYOK_INSIGHTS_ID__ = $common.__BYOK_INSIGHTS_ID__
        __BYOK_GATEWAY_ROLE__ = $common.__BYOK_GATEWAY_ROLE__
        __BYOK_LOCAL_TIME_ZONE__ = (ConvertTo-Json -InputObject $LocalTimeZone -Compress)
    }
    $templates = [ordered]@{
        callerAttribution = 'executive-caller-attribution.kql'
        groupModelAttribution = 'executive-group-model-attribution.kql'
        dailyModelAttribution = 'executive-daily-model-attribution.kql'
        hourlyDemand = 'executive-hourly-demand.kql'
    }
    $queries = [ordered]@{}
    $queries.callerAttribution = Expand-ApimExecutiveQueryTemplate (Join-Path $TemplateDirectory $templates.callerAttribution) $targetSubstitutions
    $queries.groupModelAttribution = Expand-ApimExecutiveQueryTemplate (Join-Path $TemplateDirectory $templates.groupModelAttribution) $common
    $queries.dailyModelAttribution = Expand-ApimExecutiveQueryTemplate (Join-Path $TemplateDirectory $templates.dailyModelAttribution) $common
    $queries.hourlyDemand = Expand-ApimExecutiveQueryTemplate (Join-Path $TemplateDirectory $templates.hourlyDemand) $hourlySubstitutions
    [ordered]@{
        schemaVersion = 1
        period = [ordered]@{ month = $Month; fromUtc = $from.ToString('o'); untilUtcExclusive = $until.ToString('o') }
        queryMetadata = [ordered]@{
            localTimeZone = $LocalTimeZone
            defaultMonthlyUsdTarget = $target
            allocationSnapshotAsOf = $rates.asOfDateUtc
            maximumAllocationFreshnessDays = $MaximumAllocationFreshnessDays
            rateSnapshotSha256 = $rates.sha256.ToLowerInvariant()
        }
        logAnalytics = $queries
        costManagement = [ordered]@{
            detailedActual = (New-ApimExecutiveCostQuery $from $until $CostResourceId -Granularity None -GroupByMeter)
            dailyActual = (New-ApimExecutiveCostQuery $from $until $CostResourceId -Granularity Daily)
        }
    }
}

function Read-ApimExecutiveEvidenceRows {
    param([Parameter(Mandatory)][string]$Path)

    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $content = Get-Content -LiteralPath $resolved -Raw -ErrorAction Stop
    $document = $content | ConvertFrom-Json -Depth 100
    $isDirectArray = $content.TrimStart([char]0xfeff, [char]0x20, [char]0x09, [char]0x0d, [char]0x0a).StartsWith('[')
    $table = $null
    if (-not $isDirectArray) {
        if ($null -ne $document.tables) {
            if (@($document.tables).Count -ne 1) { throw "Evidence '$Path' must contain exactly one result table." }
            $table = @($document.tables)[0]
        } elseif ($null -ne $document.properties -and $null -ne $document.properties.columns -and $null -ne $document.properties.rows) {
            $table = $document.properties
        } elseif ($null -ne $document.columns -and $null -ne $document.rows) {
            $table = $document
        }
    }

    if ($isDirectArray) {
        $rows = @($document)
    } elseif ($null -ne $table) {
        $columnDefinitions = @($table.columns)
        $columns = @($columnDefinitions | ForEach-Object {
            if ($_ -is [string]) { $_ } else { [string]$_.name }
        })
        $columnTypes = @($columnDefinitions | ForEach-Object {
            if ($_ -is [string]) { '' } else { [string]$_.type }
        })
        if (-not $columns.Count -or @($columns | Where-Object { [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1).Count) {
            throw "Evidence '$Path' has invalid result columns."
        }
        $unique = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        if (@($columns | Where-Object { -not $unique.Add($_) }).Count) {
            throw "Evidence '$Path' has duplicate result columns."
        }
        $rows = @(
            foreach ($values in @($table.rows)) {
                $cells = @($values)
                if ($cells.Count -ne $columns.Count) { throw "Evidence '$Path' has a row whose width does not match its columns." }
                $row = [ordered]@{}
                for ($index = 0; $index -lt $columns.Count; $index++) {
                    $value = $cells[$index]
                    if ($columnTypes[$index] -ceq 'dynamic' -and $value -is [string] -and $value.TrimStart() -match '^[\[{]') {
                        try {
                            $value = if ($value.TrimStart().StartsWith('[')) {
                                $value | ConvertFrom-Json -Depth 100 -NoEnumerate -ErrorAction Stop
                            } else {
                                $value | ConvertFrom-Json -Depth 100 -ErrorAction Stop
                            }
                        } catch { throw "Evidence '$Path' contains invalid dynamic JSON in column '$($columns[$index])'." }
                    }
                    $row[$columns[$index]] = $value
                }
                [pscustomobject]$row
            }
        )
    } else {
        throw "Evidence '$Path' must be a JSON object array or a supported tabular query response."
    }

    [pscustomobject][ordered]@{
        fileName = [IO.Path]::GetFileName($resolved)
        sha256 = (Get-FileHash -LiteralPath $resolved -Algorithm SHA256).Hash.ToLowerInvariant()
        rows = @($rows)
    }
}

function Assert-ApimExecutiveEvidenceColumns {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowEmptyCollection()][Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][string[]]$RequiredColumns
    )
    foreach ($row in $Rows) {
        foreach ($column in $RequiredColumns) {
            if ($row.PSObject.Properties.Name -cnotcontains $column) {
                throw "$Name evidence is missing required column '$column'."
            }
        }
    }
}
