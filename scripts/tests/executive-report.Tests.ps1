#requires -Version 7.4
[CmdletBinding()]
param(
    [string]$NodeExecutable = '',
    [string]$BrowserExecutable = ''
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
function Assert-Executive([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-ExecutiveFailure([scriptblock]$Action, [string]$Pattern) {
    $message = $null
    try { & $Action } catch { $message = $_.Exception.Message }
    if (-not $message -or $message -notmatch $Pattern) { throw "Expected failure '$Pattern'; actual failure: $message" }
}
function Write-TestJson([string]$Path, $Value) {
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 100), [Text.UTF8Encoding]::new($false))
}
function ConvertTo-TestTable($Rows) {
    $items = @($Rows)
    $names = @($items[0].PSObject.Properties.Name)
    [ordered]@{
        tables = @([ordered]@{
            name = 'PrimaryResult'
            columns = @($names | ForEach-Object { [ordered]@{ name = $_; type = 'dynamic' } })
            rows = @(
                foreach ($item in $items) {
                    $cells = [object[]]::new($names.Count)
                    for ($index = 0; $index -lt $names.Count; $index++) {
                        $value = $item.($names[$index])
                        $cells[$index] = if ($names[$index] -ceq 'Models') { ConvertTo-Json -InputObject @($value) -Compress } else { $value }
                    }
                    ,$cells
                }
            )
        })
    }
}
function ConvertTo-TestCostResult($Rows) {
    $items = @($Rows)
    $names = @($items[0].PSObject.Properties.Name)
    [ordered]@{
        properties = [ordered]@{
            columns = @($names | ForEach-Object { [ordered]@{ name = $_; type = 'String' } })
            rows = @(
                foreach ($item in $items) {
                    $cells = [object[]]::new($names.Count)
                    for ($index = 0; $index -lt $names.Count; $index++) { $cells[$index] = $item.($names[$index]) }
                    ,$cells
                }
            )
        }
    }
}
function Invoke-TestNode([string[]]$Arguments) {
    $output = & $script:node @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Node.js exited with code $LASTEXITCODE`: $($output | Out-String)" }
}
function Assert-TestNodeFailure([string[]]$Arguments, [string]$Pattern) {
    $output = & $script:node @Arguments 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    if ($exitCode -eq 0 -or $output -notmatch $Pattern) {
        throw "Expected Node.js failure '$Pattern'; exit code $exitCode; output: $output"
    }
    $global:LASTEXITCODE = 0
}

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$localNode = Join-Path $root '.tools\node\node.exe'
$node = if ($NodeExecutable) {
    (Get-Command $NodeExecutable -ErrorAction Stop).Source
} elseif (Test-Path -LiteralPath $localNode -PathType Leaf) {
    $localNode
} else {
    (Get-Command node -ErrorAction Stop).Source
}
$modulePath = Join-Path $root 'scripts\apim-executive-report.ps1'
$queryScript = Join-Path $root 'scripts\prepare-apim-executive-report-queries.ps1'
$prepareScript = Join-Path $root 'scripts\prepare-apim-executive-report.ps1'
$orchestratorScript = Join-Path $root 'scripts\invoke-apim-executive-report.ps1'
$renderScript = Join-Path $root 'scripts\render-apim-executive-report.js'
$verifyScript = Join-Path $root 'scripts\verify-apim-executive-report.js'
$pdfRenderScript = Join-Path $root 'scripts\render-apim-executive-pdf.js'
$fixtureDirectory = Join-Path $PSScriptRoot 'fixtures'
$ratePath = Join-Path $fixtureDirectory 'executive-report-rate-snapshot.synthetic.json'
$evidenceFixturePath = Join-Path $fixtureDirectory 'executive-report-evidence.synthetic.json'

$parseErrors = $null
[Management.Automation.Language.Parser]::ParseFile($modulePath, [ref]$null, [ref]$parseErrors) | Out-Null
Assert-Executive ($parseErrors.Count -eq 0) 'The executive-report PowerShell module must parse.'
foreach ($path in @($queryScript, $prepareScript, $orchestratorScript)) {
    $errors = $null
    [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors) | Out-Null
    Assert-Executive ($errors.Count -eq 0) "$(Split-Path -Leaf $path) must parse."
}
$orchestratorSource = Get-Content -LiteralPath $orchestratorScript -Raw
Assert-Executive ($orchestratorSource -notmatch 'prepare-apim-executive-report-queries|(?:^|[\s;&|])az(?:\.exe)?\s') 'The orchestrator must not prepare or invoke Azure queries.'
Invoke-TestNode @('--check', $renderScript)
Invoke-TestNode @('--check', $verifyScript)
Invoke-TestNode @('--check', $pdfRenderScript)

. $modulePath
$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('byok-executive-report-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temporaryRoot
try {
    $reviewedRatePath = Join-Path $temporaryRoot 'reviewed-rates.json'
    Copy-Item -LiteralPath $ratePath -Destination $reviewedRatePath
    $subscriptionId = [guid]'11111111-1111-1111-1111-111111111111'
    $insightsId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-synthetic/providers/Microsoft.Insights/components/appi-synthetic'
    $costId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-synthetic/providers/Microsoft.CognitiveServices/accounts/aoai-synthetic'
    $queryPath = Join-Path $temporaryRoot 'queries.json'
    $null = & $queryScript -Month '2026-11' -AsOfUtc '2026-11-03T00:00:00Z' -SubscriptionId $subscriptionId `
        -AppInsightsResourceId $insightsId -GatewayRole 'gateway-synthetic' -CostResourceId $costId `
        -DefaultMonthlyUsdTarget 160 -RateSnapshotPath $reviewedRatePath -OutputPath $queryPath
    $queryBundle = Get-Content -LiteralPath $queryPath -Raw | ConvertFrom-Json -Depth 100
    $queryJson = ConvertTo-Json -InputObject $queryBundle -Depth 100 -Compress
    Assert-Executive ($queryBundle.schemaVersion -eq 1 -and     ([DateTimeOffset]$queryBundle.period.fromUtc).ToUniversalTime() -eq [DateTimeOffset]'2026-11-01T00:00:00Z' -and
            ([DateTimeOffset]$queryBundle.period.untilUtcExclusive).ToUniversalTime() -eq [DateTimeOffset]'2026-11-03T00:00:00Z') 'The query bundle period must render exactly in UTC.'
    Assert-Executive ($queryJson -notmatch '__BYOK_[A-Z0-9_]+__') 'Every KQL placeholder must resolve.'
    Assert-Executive ($queryBundle.logAnalytics.callerAttribution.Contains($insightsId) -and $queryBundle.logAnalytics.callerAttribution.Contains('model-a')) 'The caller query must contain the synthetic scope and reviewed rates.'
    Assert-Executive ($queryBundle.costManagement.detailedActual.type -ceq 'ActualCost' -and $queryBundle.costManagement.detailedActual.dataset.filter.dimensions.values[0] -ceq $costId) 'The detailed ActualCost query must preserve its resource filter.'
    Assert-Executive ($queryBundle.costManagement.dailyActual.dataset.granularity -ceq 'Daily') 'The daily ActualCost query must use daily granularity.'

    $capped = New-ApimExecutiveReportQueryBundle -Month '2026-11' -AsOfUtc '2026-12-05T00:00:00Z' `
        -SubscriptionId $subscriptionId -AppInsightsResourceId $insightsId -GatewayRole 'gateway-synthetic' `
        -CostResourceId $costId -DefaultMonthlyUsdTarget 160 -RateSnapshotPath $reviewedRatePath
    Assert-Executive (([DateTimeOffset]$capped.period.untilUtcExclusive).ToUniversalTime() -eq [DateTimeOffset]'2026-12-01T00:00:00Z') 'A query interval must stop at the selected month boundary.'

    $fixture = Get-Content -LiteralPath $evidenceFixturePath -Raw | ConvertFrom-Json -Depth 100
    $paths = @{}
    foreach ($name in @('callerAttribution', 'groupModelAttribution', 'dailyModelAttribution', 'hourlyDemand', 'costDetailed', 'costDaily')) {
        $paths[$name] = Join-Path $temporaryRoot "$name.json"
        $value = switch ($name) {
            'callerAttribution' { ConvertTo-TestTable $fixture.$name }
            'costDetailed' { ConvertTo-TestCostResult $fixture.$name }
            default { @($fixture.$name) }
        }
        Write-TestJson $paths[$name] $value
    }

    $bundlePath = Join-Path $temporaryRoot 'report-bundle.json'
    $null = & $prepareScript -QueryBundlePath $queryPath -CallerAttributionPath $paths.callerAttribution `
        -GroupModelAttributionPath $paths.groupModelAttribution -DailyModelAttributionPath $paths.dailyModelAttribution `
        -HourlyDemandPath $paths.hourlyDemand -CostDetailedPath $paths.costDetailed -CostDailyPath $paths.costDaily `
        -ReportTitle 'Synthetic <Executive> Usage Report' -ClassificationNotice 'SYNTHETIC TEST DATA - INTERNAL VALIDATION ONLY' `
        -GeneratedAtUtc '2026-11-03T01:00:00Z' -OutputPath $bundlePath
    $bundle = Get-Content -LiteralPath $bundlePath -Raw | ConvertFrom-Json -Depth 100
    Assert-Executive ($bundle.callerAttribution.Count -eq 3 -and $bundle.metadata.sources.Count -eq 7) 'Preparation must preserve all rows and source hashes.'
    Assert-Executive ($bundle.metadata.PSObject.Properties.Name -cnotcontains 'resourceId') 'The prepared report bundle must not copy query resource identifiers into report metadata.'

    $htmlPath = Join-Path $temporaryRoot 'report.html'
    Invoke-TestNode @($renderScript, $bundlePath, $htmlPath)
    $auditPath = Join-Path $temporaryRoot 'audit.json'
    Invoke-TestNode @($verifyScript, $bundlePath, $htmlPath, $auditPath)
    $audit = Get-Content -LiteralPath $auditPath -Raw | ConvertFrom-Json -Depth 100
    Assert-Executive ($audit.passed -and @($audit.checks.PSObject.Properties.Value | Where-Object { -not $_ }).Count -eq 0) 'Every dynamic report verification must pass.'
    Assert-Executive ($audit.metrics.distinctCallerCount -eq 2 -and $audit.metrics.callerMembershipRows -eq 3 -and $audit.metrics.multiGroupCallerCount -eq 1) 'Distinct callers and overlapping memberships must remain separate.'
    Assert-Executive ($audit.metrics.globalTargetUsd -eq 320 -and $audit.metrics.nonAdditiveMembershipTargetUsd -eq 480) 'Global and non-additive membership target math must remain exact.'
    Assert-Executive ($audit.metrics.costManagementActualUsd -eq 110 -and $audit.metrics.attributedActualUsd -eq 100 -and $audit.metrics.referenceEquivalentUsd -eq 200) 'Cost, attributed actual and diagnostic reference totals must remain distinct.'
    Assert-Executive ($audit.metrics.projectedAttributedUsd -eq 1500 -and $audit.metrics.projectedTargetUtilizationPercent -eq 468.75 -and
            [Math]::Abs($audit.metrics.costAttributionAlignmentPercent - (10000 / 110)) -lt 0.0000001 -and
            $audit.metrics.unattributedActualUsd -eq 10) 'Projected landing and Cost Management attribution alignment must derive from supplied MTD evidence.'
    Assert-Executive ($audit.metrics.leadingModel -ceq 'model-a' -and $audit.metrics.leadingModelAttributedSharePercent -eq 60 -and
            $audit.metrics.weekdayBusinessHoursTokens -eq 1000 -and $audit.metrics.weekdayBusinessHoursTokenSharePercent -eq 50) 'Model concentration and weekday 08:00-17:59 token share must use source rows and inclusive hour boundaries.'
    Assert-Executive ($audit.metrics.peakAttributedDay.dayUtc -ceq '2026-11-01' -and $audit.metrics.peakAttributedDay.valueUsd -eq 50 -and
            $audit.metrics.peakCostManagementDay.dayUtc -ceq '2026-11-01' -and $audit.metrics.peakCostManagementDay.valueUsd -eq 55 -and
            $audit.metrics.elapsedDays -eq 2 -and $audit.metrics.monthDays -eq 30 -and
            [Math]::Abs($audit.metrics.elapsedMonthPercent - (20 / 3)) -lt 0.0000001) 'Runway peaks and month elapsed must preserve the source grain and source ordering.'
    $html = Get-Content -LiteralPath $htmlPath -Raw
    Assert-Executive ($html.Contains('alex.synthetic@example.invalid') -and $html.Contains('00000000-0000-0000-0000-000000000001')) 'The controlled report must retain the supplied identity fields.'
    Assert-Executive ($html.Contains('Synthetic &lt;Executive&gt; Usage Report') -and -not $html.Contains('<Executive>')) 'Report-controlled text must be HTML-escaped.'

    $nullableVariants = @(
        [pscustomobject]@{ Name = 'partial'; Kind = 'partial'; ExpectedTotal = 60; ExpectedProjection = 900 },
        [pscustomobject]@{ Name = 'numeric-partial-coverage'; Kind = 'coverage'; ExpectedTotal = 100; ExpectedProjection = 1500 },
        [pscustomobject]@{ Name = 'fractional-cutoff'; Kind = 'fractional'; ExpectedTotal = 100; ExpectedProjection = 1200 },
        [pscustomobject]@{ Name = 'day-without-observations'; Kind = 'no-observations'; ExpectedTotal = 50; ExpectedProjection = 750 },
        [pscustomobject]@{ Name = 'all-null'; Kind = 'all-null'; ExpectedTotal = $null; ExpectedProjection = $null }
    )
    foreach ($variant in $nullableVariants) {
        $nullableBundle = ConvertFrom-Json (ConvertTo-Json -InputObject $bundle -Depth 100) -Depth 100
        if ($variant.Kind -eq 'no-observations') {
            $callerAllocated = @(30, 0, 20)
            $callerReference = @(60, 0, 40)
            $callerTokens = @(600, 0, 400)
            for ($index = 0; $index -lt $nullableBundle.callerAttribution.Count; $index += 1) {
                $nullableBundle.callerAttribution[$index].AllocatedActualUsd = $callerAllocated[$index]
                $nullableBundle.callerAttribution[$index].ReferenceEquivalentUsd = $callerReference[$index]
                $nullableBundle.callerAttribution[$index].TotalTokens = $callerTokens[$index]
            }
            for ($index = 0; $index -lt $nullableBundle.groupModelAttribution.Count; $index += 1) {
                $nullableBundle.groupModelAttribution[$index].AllocatedActualUsd = $callerAllocated[$index]
                $nullableBundle.groupModelAttribution[$index].ReferenceEquivalentUsd = $callerReference[$index]
                $nullableBundle.groupModelAttribution[$index].TotalTokens = $callerTokens[$index]
            }
            $nullableBundle.dailyModelAttribution = @($nullableBundle.dailyModelAttribution | Where-Object { ([DateTimeOffset]$_.DayUtc).UtcDateTime.Day -eq 1 })
            $nullableBundle.hourlyDemand = @($nullableBundle.hourlyDemand | Where-Object { $_.LocalDate -ceq '2026-11-01' })
        } elseif ($variant.Kind -eq 'coverage') {
            $nullableBundle.dailyModelAttribution[0].Coverage = 'Attributed actual partial - numeric value with incomplete coverage'
        } elseif ($variant.Kind -eq 'fractional') {
            $nullableBundle.metadata.untilUtcExclusive = '2026-11-03T12:00:00Z'
            $nullableBundle.metadata.generatedAtUtc = '2026-11-03T13:00:00Z'
            $nullableBundle.dailyModelAttribution | Where-Object { ([DateTimeOffset]$_.DayUtc).UtcDateTime.Day -eq 2 } | ForEach-Object { $_.DayUtc = '2026-11-03T00:00:00Z' }
        } else {
            $allNull = $variant.Kind -eq 'all-null'
            foreach ($row in $nullableBundle.callerAttribution) {
                if ($allNull -or $row.Models -contains 'model-b') { $row.AllocatedActualUsd = $null }
                if ($allNull -or $row.Models -contains 'model-b') { $row.Coverage = 'Allocated actual partial - synthetic nullable attribution' }
            }
            foreach ($row in $nullableBundle.groupModelAttribution) {
                if ($allNull -or $row.Model -ceq 'model-b') { $row.AllocatedActualUsd = $null }
                if ($allNull -or $row.Model -ceq 'model-b') { $row.Coverage = 'Allocated actual partial - synthetic nullable attribution' }
            }
            foreach ($row in $nullableBundle.dailyModelAttribution) {
                if ($allNull -or $row.Model -ceq 'model-b') { $row.AttributedActualUsd = $null }
                if ($allNull -or $row.Model -ceq 'model-b') { $row.Coverage = 'Attributed actual partial - synthetic nullable attribution' }
            }
        }
        $nullableBundlePath = Join-Path $temporaryRoot "$($variant.Name)-nullable-bundle.json"
        $nullableHtmlPath = Join-Path $temporaryRoot "$($variant.Name)-nullable.html"
        $nullableAuditPath = Join-Path $temporaryRoot "$($variant.Name)-nullable-audit.json"
        Write-TestJson $nullableBundlePath $nullableBundle
        Invoke-TestNode @($renderScript, $nullableBundlePath, $nullableHtmlPath)
        Invoke-TestNode @($verifyScript, $nullableBundlePath, $nullableHtmlPath, $nullableAuditPath)
        $nullableAudit = Get-Content -LiteralPath $nullableAuditPath -Raw | ConvertFrom-Json -Depth 100
        $nullableHtml = Get-Content -LiteralPath $nullableHtmlPath -Raw
        Assert-Executive ($nullableAudit.passed -and $nullableHtml -notmatch 'Not available%' -and
            $nullableHtml -notmatch 'Not available% now' -and $nullableHtml -notmatch 'Not available% projected') "The $($variant.Name) attribution report must verify without malformed nullable percent text."
        Assert-Executive (($nullableHtml -match 'data-value-kind="directional-not-forecast"') -and
            $nullableHtml -match 'Attribution unavailable; resource-level difference cannot be calculated|remains resource-level actual outside caller attribution') "The $($variant.Name) attribution report must preserve actual, attributed and projection qualification."
        if ($variant.Kind -eq 'all-null') {
            Assert-Executive ($null -eq $nullableAudit.metrics.attributedActualUsd -and $null -eq $nullableAudit.metrics.projectedAttributedUsd -and
                    $null -eq $nullableAudit.metrics.currentTargetUtilizationPercent -and $null -eq $nullableAudit.metrics.costAttributionAlignmentPercent -and
                    $null -eq $nullableAudit.metrics.leadingModel -and $nullableHtml -match 'data-value-usd=""' -and
                    $nullableHtml -match 'data-attributed-total=""' -and $nullableHtml -match 'data-current-cumulative-attributed-usd=""' -and
                    $nullableHtml -match 'data-attributed-evidence-state="unavailable"') 'All-null attribution must remain null in metrics, attributes and visible states.'
            Assert-Executive (-not [regex]::IsMatch($nullableHtml, 'class="attributed-projection"') -and
                -not [regex]::IsMatch($nullableHtml, 'class="daily-attributed"')) 'All-null daily attribution must omit projection and daily bars without inventing zeros.'
        } else {
            Assert-Executive ($nullableAudit.metrics.attributedActualUsd -eq $variant.ExpectedTotal -and
                    $nullableAudit.metrics.projectedAttributedUsd -eq $variant.ExpectedProjection -and
                    $nullableHtml -match 'class="attributed-projection"' -and $nullableHtml -match 'class="attributed-dot"' -and
                    $nullableHtml -match 'data-attributed-evidence-state="partial"' -and
                    $nullableHtml -match 'partial evidence; missing values are excluded, not zero-filled; not a forecast') "The $($variant.Name) report must retain its available aggregate, graph endpoint, and directional projection with partial-evidence qualification."
            Assert-Executive ([regex]::IsMatch($nullableHtml, 'class="daily-attributed"')) 'Available non-null daily values must remain plotted for partial evidence.'
            if ($variant.Kind -eq 'no-observations') {
                Assert-Executive ($nullableHtml -match 'data-day="20261102"[^>]*data-attributed=""[^>]*data-attributed-evidence-state="unavailable"[^>]*data-cumulative-attributed-usd="50"[^>]*data-cumulative-attributed-evidence-state="partial"') 'A day without observations must stay unavailable while the cumulative trajectory continues at the prior available aggregate and is marked partial.'
            }
        }
    }

    Assert-Executive ($html.Contains('MTD TOTALS · NOT AVERAGES') -and $html -match 'not the data cutoff' -and $html -match 'non-additive') 'The report must qualify heatmap and membership semantics.'
    Assert-Executive (($html -match 'data-insight="projected-attributed-landing"' -and $html -match 'data-insight="cost-management-attribution-alignment"' -and
            $html -match 'data-insight="leading-model-concentration"' -and $html -match 'data-insight="weekday-business-hours-token-share"') -and
            ([regex]::Matches($html, 'class="insight-card"')).Count -eq 4 -and ([regex]::Matches($html, 'class="runway-item"')).Count -eq 4) 'The monthly section must retain all four insight cards and all four runway items.'
    Assert-Executive ($html -match 'data-window-start-hour="8"' -and $html -match 'data-window-end-hour="17"' -and
            $html -match 'directional; not a forecast' -and $html -match 'share of attributed actual, not token or reference volume' -and
            $html -match 'resource-level actual outside caller attribution') 'The renderer must preserve KPI windows and actual, attributed, reference, and forecast qualifications.'
    Assert-Executive ($html.Contains('.insight-ribbon{display:grid;grid-template-columns:repeat(4,minmax(0,1fr))') -and
            $html.Contains('.runway-strip{display:grid;grid-template-columns:repeat(4,minmax(0,1fr))')) 'Insight and runway grids must remain print-compact and width-bounded.'
    Assert-Executive ($html.Contains('<meta name="report-donut-layout" content="left-chart-centered-copy-dimensional">') -and
        ([regex]::Matches($html, 'class="donut-visual"')).Count -eq 2 -and
        ([regex]::Matches($html, 'class="donut-copy"')).Count -eq 2 -and
        ([regex]::Matches($html, 'donut-ground-shadow')).Count -ge 2) 'Donut cards must retain the reviewed left-chart, centered-copy, dimensional layout.'
    Assert-Executive ($html -notmatch '(?:src|href)=["''](?:https?:)?//') 'The report must not load external resources.'
    Assert-Executive ($html.Contains('<meta name="report-print-layout" content="letter-landscape-fixed-table">') -and
        $html.Contains('@page{size:Letter landscape;margin:.35in}') -and $html.Contains('table-layout:fixed') -and
        $html.Contains('display:table-header-group') -and $html.Contains('break-inside:avoid') -and
        ([regex]::Matches($html, '<colgroup>')).Count -eq 2) 'The HTML must contain deterministic Letter landscape print geometry and fixed table structure.'

    $repeatHtmlPath = Join-Path $temporaryRoot 'report-repeat.html'
    Invoke-TestNode @($renderScript, $bundlePath, $repeatHtmlPath)
    Assert-Executive ((Get-FileHash -LiteralPath $htmlPath -Algorithm SHA256).Hash -ceq
        (Get-FileHash -LiteralPath $repeatHtmlPath -Algorithm SHA256).Hash) 'Repeated synthetic HTML renders must be structurally byte-identical.'

    Assert-ExecutiveFailure {
        & $queryScript -Month '2026-11' -AsOfUtc '2026-11-03T00:00:00Z' -SubscriptionId $subscriptionId `
            -AppInsightsResourceId $insightsId -GatewayRole 'gateway-synthetic' -CostResourceId $costId `
            -DefaultMonthlyUsdTarget 160 -RateSnapshotPath $reviewedRatePath -OutputPath (Join-Path $root 'unsafe-query-output.json')
    } 'outside the source checkout'
    Assert-ExecutiveFailure {
        & $queryScript -Month '2026-11' -AsOfUtc '2026-11-03T00:00:00Z' -SubscriptionId $subscriptionId `
            -AppInsightsResourceId $insightsId -GatewayRole 'gateway-synthetic' -CostResourceId $costId `
            -DefaultMonthlyUsdTarget 160 -RateSnapshotPath $ratePath -OutputPath (Join-Path $temporaryRoot 'unsafe-source-query.json')
    } 'must remain outside the source checkout'
    Assert-TestNodeFailure @($renderScript, $bundlePath, (Join-Path $root 'unsafe-report.html')) 'outside the repository'
    Assert-TestNodeFailure @($renderScript, $bundlePath, $htmlPath) 'already exists|new filename'

    $tamperedHtmlPath = Join-Path $temporaryRoot 'tampered.html'
    $tamperedHtml = $html.Replace('data-cost-total="110', 'data-cost-total="999')
    Assert-Executive ($tamperedHtml -cne $html) 'The synthetic tamper operation must alter a rendered source value.'
    [IO.File]::WriteAllText($tamperedHtmlPath, $tamperedHtml, [Text.UTF8Encoding]::new($false))
    Assert-TestNodeFailure @($verifyScript, $bundlePath, $tamperedHtmlPath, (Join-Path $temporaryRoot 'tampered-audit.json')) 'verification failed'

    $tamperedInsightPath = Join-Path $temporaryRoot 'tampered-insight.html'
    $tamperedInsight = [regex]::Replace($html,
        '(<article class="insight-card" data-insight="weekday-business-hours-token-share"[^>]* data-tokens=")1000(")', '${1}999${2}')
    Assert-Executive ($tamperedInsight -cne $html) 'The synthetic KPI tamper operation must alter a rendered source value.'
    [IO.File]::WriteAllText($tamperedInsightPath, $tamperedInsight, [Text.UTF8Encoding]::new($false))
    Assert-TestNodeFailure @($verifyScript, $bundlePath, $tamperedInsightPath, (Join-Path $temporaryRoot 'tampered-insight-audit.json')) 'verification failed'

    $tamperedVisibleValuePath = Join-Path $temporaryRoot 'tampered-visible-value.html'
    $tamperedVisibleValue = [regex]::Replace($html,
        '(<article class="insight-card" data-insight="weekday-business-hours-token-share"[^>]*>[\s\S]*?<b>)50%(<\/b>)', '${1}49%${2}')
    Assert-Executive ($tamperedVisibleValue -cne $html -and $tamperedVisibleValue -cmatch 'data-tokens="1000"' -and
            $tamperedVisibleValue -cmatch 'data-value-percent="50"') 'The visible-value tamper must leave KPI attributes unchanged.'
    [IO.File]::WriteAllText($tamperedVisibleValuePath, $tamperedVisibleValue, [Text.UTF8Encoding]::new($false))
    Assert-TestNodeFailure @($verifyScript, $bundlePath, $tamperedVisibleValuePath, (Join-Path $temporaryRoot 'tampered-visible-value-audit.json')) 'verification failed'

    $tamperedExecutiveKpiPath = Join-Path $temporaryRoot 'tampered-executive-kpi.html'
    $tamperedExecutiveKpi = [regex]::Replace($html,
        '(<article class="kpi" data-kpi="reference-diagnostic" data-value-usd="200"[^>]*>[\s\S]*?<b>)\$200\.00(<\/b>)', '${1}$$199.00${2}')
    Assert-Executive ($tamperedExecutiveKpi -cne $html -and $tamperedExecutiveKpi -cmatch 'data-kpi="reference-diagnostic" data-value-usd="200"') 'The executive KPI visible-value tamper must leave source attributes unchanged.'
    [IO.File]::WriteAllText($tamperedExecutiveKpiPath, $tamperedExecutiveKpi, [Text.UTF8Encoding]::new($false))
    Assert-TestNodeFailure @($verifyScript, $bundlePath, $tamperedExecutiveKpiPath, (Join-Path $temporaryRoot 'tampered-executive-kpi-audit.json')) 'verification failed'

    $tamperedQualifierPath = Join-Path $temporaryRoot 'tampered-qualifier.html'
    $tamperedQualifier = [regex]::Replace($html,
        '(<article class="insight-card" data-insight="projected-attributed-landing"[^>]*>[\s\S]*?<small>[^<]*?)not a forecast(<\/small>)', '${1}financial forecast${2}')
    Assert-Executive ($tamperedQualifier -cne $html -and $tamperedQualifier -cmatch 'data-value-usd="1500"' -and
            $tamperedQualifier -cmatch 'data-value-kind="directional-not-forecast"') 'The qualifier tamper must leave projection attributes unchanged.'
    [IO.File]::WriteAllText($tamperedQualifierPath, $tamperedQualifier, [Text.UTF8Encoding]::new($false))
    Assert-TestNodeFailure @($verifyScript, $bundlePath, $tamperedQualifierPath, (Join-Path $temporaryRoot 'tampered-qualifier-audit.json')) 'verification failed'

    $orchestratorArguments = @{
        QueryBundlePath = $queryPath
        CallerAttributionPath = $paths.callerAttribution
        GroupModelAttributionPath = $paths.groupModelAttribution
        DailyModelAttributionPath = $paths.dailyModelAttribution
        HourlyDemandPath = $paths.hourlyDemand
        CostDetailedPath = $paths.costDetailed
        CostDailyPath = $paths.costDaily
        ReportTitle = 'Synthetic orchestrated usage report'
        ClassificationNotice = 'SYNTHETIC TEST DATA - INTERNAL VALIDATION ONLY'
        GeneratedAtUtc = '2026-11-03T02:00:00Z'
        OutputDirectory = $temporaryRoot
        OutputName = 'orchestrated-report'
    }
    $manifestPath = & $orchestratorScript @orchestratorArguments
    $orchestratedBundlePath = Join-Path $temporaryRoot 'orchestrated-report.bundle.json'
    $orchestratedHtmlPath = Join-Path $temporaryRoot 'orchestrated-report.html'
    $orchestratedAuditPath = Join-Path $temporaryRoot 'orchestrated-report.audit.json'
    Assert-Executive ($manifestPath -ceq (Join-Path $temporaryRoot 'orchestrated-report.manifest.json')) 'The orchestrator must report its completion manifest.'
    Assert-Executive (@($orchestratedBundlePath, $orchestratedHtmlPath, $orchestratedAuditPath, $manifestPath |
        Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) }).Count -eq 0) 'The orchestrator must commit every immutable output.'
    $orchestratedAudit = Get-Content -LiteralPath $orchestratedAuditPath -Raw | ConvertFrom-Json -Depth 100
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -Depth 100
    Assert-Executive ($manifest.status -ceq 'completed' -and $manifest.workflow.evidenceMode -ceq 'external-inputs-only' -and
        $manifest.workflow.azureQueriesInvoked -eq $false -and $manifest.workflow.pdf -ceq 'not-requested' -and
        $manifest.verification.passed -and $manifest.verification.dataComplete -and
        $manifest.verification.incompleteCoverageRows -eq 0 -and $manifest.verification.invalidHourlyValues -eq 0 -and
        $orchestratedAudit.passed) 'The completion manifest must record the read-only, data-complete verified workflow.'
    foreach ($output in @($manifest.outputs)) {
        $outputPath = Join-Path $temporaryRoot $output.fileName
        Assert-Executive (Test-Path -LiteralPath $outputPath -PathType Leaf) "Manifest output '$($output.fileName)' must exist."
        Assert-Executive (((Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash.ToLowerInvariant()) -ceq $output.sha256) "Manifest hash for '$($output.fileName)' must match."
    }
    Assert-Executive (@($manifest.outputs).Count -eq 3) 'The completion manifest must cover the bundle, HTML and audit.'

    $partialFixture = ConvertFrom-Json (ConvertTo-Json -InputObject $fixture -Depth 100) -Depth 100
    $partialFixture.callerAttribution[0].Coverage = 'Allocated actual partial - synthetic missing factor'
    $partialCallerPath = Join-Path $temporaryRoot 'partial-caller-attribution.json'
    Write-TestJson $partialCallerPath (ConvertTo-TestTable $partialFixture.callerAttribution)
    $partialArguments = $orchestratorArguments.Clone()
    $partialArguments.CallerAttributionPath = $partialCallerPath
    $partialArguments.OutputName = 'partial-orchestrated-report'
    $partialManifestPath = & $orchestratorScript @partialArguments
    $partialManifest = Get-Content -LiteralPath $partialManifestPath -Raw | ConvertFrom-Json -Depth 100
    Assert-Executive ($partialManifest.status -ceq 'completed-with-limitations' -and
        $partialManifest.verification.passed -and -not $partialManifest.verification.dataComplete -and
        $partialManifest.verification.incompleteCoverageRows -eq 1) 'Verified partial evidence must never be labeled as data-complete in the completion manifest.'

    Assert-ExecutiveFailure { & $orchestratorScript @orchestratorArguments } 'immutable|new filename|already exists'

    $repositoryArguments = $orchestratorArguments.Clone()
    $repositoryArguments.OutputDirectory = $root
    $repositoryArguments.OutputName = 'unsafe-orchestrated-report'
    Assert-ExecutiveFailure { & $orchestratorScript @repositoryArguments } 'outside the source checkout'

    $pdfArguments = $orchestratorArguments.Clone()
    $pdfArguments.OutputName = 'missing-browser-pdf-report'
    $pdfArguments.Pdf = $true
    Assert-ExecutiveFailure { & $orchestratorScript @pdfArguments } 'approved local Chromium or Microsoft Edge executable.*BrowserExecutable'
    Assert-Executive (-not (Test-Path -LiteralPath (Join-Path $temporaryRoot 'missing-browser-pdf-report.manifest.json'))) 'PDF export without an explicit browser must fail before creating output.'

    $edgePath = if ($BrowserExecutable) { $BrowserExecutable } else {
        @(
            "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
            "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
        ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
    }
    if ($edgePath -and (Test-Path -LiteralPath $edgePath -PathType Leaf)) {
        $pdfOnePath = Join-Path $temporaryRoot 'synthetic-render-one.pdf'
        $pdfTwoPath = Join-Path $temporaryRoot 'synthetic-render-two.pdf'
        $metadataOneJson = & $script:node $pdfRenderScript '--browser-executable' $edgePath '--html' $htmlPath '--output' $pdfOnePath 2>&1
        Assert-Executive ($LASTEXITCODE -eq 0) "First PDF render failed: $($metadataOneJson | Out-String)"
        $metadataTwoJson = & $script:node $pdfRenderScript '--browser-executable' $edgePath '--html' $repeatHtmlPath '--output' $pdfTwoPath 2>&1
        Assert-Executive ($LASTEXITCODE -eq 0) "Second PDF render failed: $($metadataTwoJson | Out-String)"
        $metadataOne = $metadataOneJson | Out-String | ConvertFrom-Json -Depth 100
        $metadataTwo = $metadataTwoJson | Out-String | ConvertFrom-Json -Depth 100
        Assert-Executive ($metadataOne.networkRequests -eq 0 -and $metadataTwo.networkRequests -eq 0 -and
            $metadataOne.browser.product -and $metadataOne.pages.pageCount -gt 0 -and
            $metadataOne.pages.pageCount -eq $metadataTwo.pages.pageCount) 'PDF metadata must record browser version, page count, and zero network requests.'
        $layoutOne = $metadataOne.layout | ConvertTo-Json -Depth 100 -Compress
        $layoutTwo = $metadataTwo.layout | ConvertTo-Json -Depth 100 -Compress
        Assert-Executive ($layoutOne -ceq $layoutTwo -and $metadataOne.layout.overflowingCellCount -eq 0 -and
            $metadataOne.layout.hierarchy.tableLayout -ceq 'fixed' -and
            $metadataOne.layout.hierarchy.headerDisplay -ceq 'table-header-group') 'Repeated PDF renders must preserve deterministic non-clipping table layout and repeated headers.'
        foreach ($pdfPath in @($pdfOnePath, $pdfTwoPath)) {
            $bytes = [IO.File]::ReadAllBytes($pdfPath)
            $header = [Text.Encoding]::ASCII.GetString($bytes, 0, [Math]::Min(8, $bytes.Length))
            $tail = [Text.Encoding]::ASCII.GetString($bytes, [Math]::Max(0, $bytes.Length - 2048), [Math]::Min(2048, $bytes.Length))
            $pages = ([regex]::Matches([Text.Encoding]::ASCII.GetString($bytes), '/Type\s*/Page(?!s)\b')).Count
            Assert-Executive ($header.StartsWith('%PDF-') -and $tail.Contains('%%EOF') -and $pages -gt 0) 'PDF output must have valid header, EOF, and page objects.'
        }
        Assert-Executive ($metadataOne.pages.sha256 -ceq (Get-FileHash -LiteralPath $pdfOnePath -Algorithm SHA256).Hash.ToLowerInvariant()) 'PDF metadata hash must match the rendered file.'

        $pdfArguments.OutputName = 'orchestrated-pdf-report'
        $pdfArguments.BrowserExecutable = $edgePath
        $pdfManifestPath = & $orchestratorScript @pdfArguments
        $pdfManifest = Get-Content -LiteralPath $pdfManifestPath -Raw | ConvertFrom-Json -Depth 100
        Assert-Executive ($pdfManifest.workflow.pdf -ceq 'render-apim-executive-pdf.js' -and
            $pdfManifest.pdf.browserVersion -and $pdfManifest.pdf.pageCount -gt 0 -and
            $pdfManifest.pdf.pageMediaBoxes.Count -gt 0 -and $pdfManifest.pdf.networkRequests -eq 0 -and
            @($pdfManifest.outputs).Count -eq 4) 'The orchestrated PDF manifest must record browser, page, network, and hash metadata.'
        $pdfOutput = @($pdfManifest.outputs) | Where-Object type -eq 'rendered-pdf'
        Assert-Executive ($pdfOutput.Count -eq 1 -and $pdfOutput.sha256 -ceq $pdfManifest.pdf.sha256 -and
            (Test-Path -LiteralPath (Join-Path $temporaryRoot $pdfOutput.fileName) -PathType Leaf)) 'The PDF manifest hash must identify the committed immutable PDF output.'
    } else {
        Write-Output 'SKIP: local Microsoft Edge not found; dependency-free PDF renderer syntax and guards were still validated.'
    }

    Write-Output 'PASS: parameterized executive query, preparation, orchestration, deterministic HTML/PDF rendering and dynamic verification use only synthetic evidence.'
} finally {
    Remove-Item -LiteralPath $temporaryRoot -Recurse -Force -ErrorAction SilentlyContinue
}
