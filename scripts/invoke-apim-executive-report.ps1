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
    [Parameter(Mandatory)][string]$OutputDirectory,
    [Parameter(Mandatory)][ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,119}\z')][string]$OutputName,
    [string]$GeneratedAtUtc = ([DateTimeOffset]::UtcNow.ToString('o')),
    [switch]$Pdf,
    [string]$BrowserExecutable = ''
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$repositoryRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'apim-executive-report.ps1')

if ($Pdf -and -not $BrowserExecutable) {
    throw 'Choose an approved local Chromium or Microsoft Edge executable with -BrowserExecutable when -Pdf is requested. Omit -Pdf to retain the default external-inputs-only HTML workflow.'
}

$pdfBrowserPath = $null
if ($Pdf) {
    $pdfBrowserPath = (Resolve-Path -LiteralPath $BrowserExecutable -ErrorAction Stop).ProviderPath
    if (-not (Test-Path -LiteralPath $pdfBrowserPath -PathType Leaf)) {
        throw 'The -BrowserExecutable value must identify an existing local Chromium or Microsoft Edge executable.'
    }
}

$prepareScript = Join-Path $PSScriptRoot 'prepare-apim-executive-report.ps1'
$renderScript = Join-Path $PSScriptRoot 'render-apim-executive-report.js'
$verifyScript = Join-Path $PSScriptRoot 'verify-apim-executive-report.js'
$pdfRenderScript = Join-Path $PSScriptRoot 'render-apim-executive-pdf.js'
$localNode = Join-Path $repositoryRoot '.tools\node\node.exe'
$node = if (Test-Path -LiteralPath $localNode -PathType Leaf) {
    $localNode
} else {
    (Get-Command node -ErrorAction Stop).Source
}

$inputs = [ordered]@{
    QueryBundle = Assert-ApimExecutiveControlledInputPath $QueryBundlePath $repositoryRoot 'The rendered query bundle'
    CallerAttribution = Assert-ApimExecutiveControlledInputPath $CallerAttributionPath $repositoryRoot 'Caller attribution evidence'
    GroupModelAttribution = Assert-ApimExecutiveControlledInputPath $GroupModelAttributionPath $repositoryRoot 'Group/model attribution evidence'
    DailyModelAttribution = Assert-ApimExecutiveControlledInputPath $DailyModelAttributionPath $repositoryRoot 'Daily/model attribution evidence'
    HourlyDemand = Assert-ApimExecutiveControlledInputPath $HourlyDemandPath $repositoryRoot 'Hourly demand evidence'
    CostDetailed = Assert-ApimExecutiveControlledInputPath $CostDetailedPath $repositoryRoot 'Detailed Cost Management evidence'
    CostDaily = Assert-ApimExecutiveControlledInputPath $CostDailyPath $repositoryRoot 'Daily Cost Management evidence'
}

$outputRoot = (Resolve-Path -LiteralPath $OutputDirectory -ErrorAction Stop).ProviderPath
if (-not (Test-Path -LiteralPath $outputRoot -PathType Container)) {
    throw 'Choose an executive-report output in an existing directory.'
}
$finalPaths = [ordered]@{
    Bundle = Assert-ApimExecutiveOutputPath (Join-Path $outputRoot "$OutputName.bundle.json") $repositoryRoot
    Html = Assert-ApimExecutiveOutputPath (Join-Path $outputRoot "$OutputName.html") $repositoryRoot
    Audit = Assert-ApimExecutiveOutputPath (Join-Path $outputRoot "$OutputName.audit.json") $repositoryRoot
    Manifest = Assert-ApimExecutiveOutputPath (Join-Path $outputRoot "$OutputName.manifest.json") $repositoryRoot
}
if ($Pdf) {
    $finalPaths.Pdf = Assert-ApimExecutiveOutputPath (Join-Path $outputRoot "$OutputName.pdf") $repositoryRoot
}

$stagingRoot = Join-Path $outputRoot ('.' + $OutputName + '.staging-' + [guid]::NewGuid().ToString('N'))
$stagedPaths = [ordered]@{
    Bundle = Join-Path $stagingRoot ([IO.Path]::GetFileName($finalPaths.Bundle))
    Html = Join-Path $stagingRoot ([IO.Path]::GetFileName($finalPaths.Html))
    Audit = Join-Path $stagingRoot ([IO.Path]::GetFileName($finalPaths.Audit))
    Manifest = Join-Path $stagingRoot ([IO.Path]::GetFileName($finalPaths.Manifest))
}
if ($Pdf) {
    $stagedPaths.Pdf = Join-Path $stagingRoot ([IO.Path]::GetFileName($finalPaths.Pdf))
}
$committedPaths = [Collections.Generic.List[string]]::new()

function Invoke-ExecutiveReportNode {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$PassOutput
    )
    $output = & $node @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "Node.js exited with code $exitCode`: $($output | Out-String)"
    }
    if ($PassOutput) { return $output }
}

function Write-ExecutiveReportManifest {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Value
    )
    $json = ConvertTo-Json -InputObject $Value -Depth 100
    $stream = $null
    $writer = $null
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
        $writer.WriteLine($json)
        $writer.Flush()
        $stream.Flush($true)
    } catch {
        if ($writer) { $writer.Dispose() }
        if ($stream) { $stream.Dispose() }
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        throw
    } finally {
        if ($writer) { $writer.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

try {
    $null = New-Item -ItemType Directory -Path $stagingRoot

    $null = & $prepareScript `
        -QueryBundlePath $inputs.QueryBundle `
        -CallerAttributionPath $inputs.CallerAttribution `
        -GroupModelAttributionPath $inputs.GroupModelAttribution `
        -DailyModelAttributionPath $inputs.DailyModelAttribution `
        -HourlyDemandPath $inputs.HourlyDemand `
        -CostDetailedPath $inputs.CostDetailed `
        -CostDailyPath $inputs.CostDaily `
        -ReportTitle $ReportTitle `
        -ClassificationNotice $ClassificationNotice `
        -GeneratedAtUtc $GeneratedAtUtc `
        -OutputPath $stagedPaths.Bundle

    Invoke-ExecutiveReportNode @($renderScript, $stagedPaths.Bundle, $stagedPaths.Html)
    Invoke-ExecutiveReportNode @($verifyScript, $stagedPaths.Bundle, $stagedPaths.Html, $stagedPaths.Audit)

    $audit = Get-Content -LiteralPath $stagedPaths.Audit -Raw | ConvertFrom-Json -Depth 100
    if (-not $audit.passed) {
        throw "Executive report verification failed: $($audit.failed -join ', ')"
    }

    $pdfMetadata = $null
    if ($Pdf) {
        $pdfMetadataJson = @(Invoke-ExecutiveReportNode -PassOutput -Arguments @(
            $pdfRenderScript,
            '--browser-executable', $pdfBrowserPath,
            '--html', $stagedPaths.Html,
            '--output', $stagedPaths.Pdf
        )) -join [Environment]::NewLine
        $pdfMetadata = $pdfMetadataJson | ConvertFrom-Json -Depth 100
        if ($pdfMetadata.schemaVersion -ne 1 -or $pdfMetadata.networkRequests -ne 0 -or
            $pdfMetadata.pages.pageCount -lt 1 -or -not $pdfMetadata.pages.sha256) {
            throw 'The deterministic PDF renderer did not return valid page, network, and hash metadata.'
        }
    }

    $preparedBundle = Get-Content -LiteralPath $stagedPaths.Bundle -Raw | ConvertFrom-Json -Depth 100
    $coverageRows = @($preparedBundle.callerAttribution) + @($preparedBundle.groupModelAttribution) + @($preparedBundle.dailyModelAttribution)
    $incompleteCoverageRows = @($coverageRows | Where-Object { [string]$_.Coverage -cnotmatch '\A(?:Allocated actual|Attributed actual) complete\z' })
    $invalidHourlyValues = @($preparedBundle.hourlyDemand | Measure-Object -Property InvalidValues -Sum).Sum
    $evidenceComplete = $incompleteCoverageRows.Count -eq 0 -and ([decimal]$invalidHourlyValues -eq 0)
    $manifestStatus = if ($evidenceComplete) { 'completed' } else { 'completed-with-limitations' }

    $manifest = [ordered]@{
        schemaVersion = 1
        completedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
        status = $manifestStatus
        workflow = [ordered]@{
            evidenceMode = 'external-inputs-only'
            azureQueriesInvoked = $false
            prepare = 'prepare-apim-executive-report.ps1'
            render = 'render-apim-executive-report.js'
            verify = 'verify-apim-executive-report.js'
            pdf = if ($Pdf) { 'render-apim-executive-pdf.js' } else { 'not-requested' }
        }
        verification = [ordered]@{
            passed = $true
            dataComplete = $evidenceComplete
            incompleteCoverageRows = $incompleteCoverageRows.Count
            invalidHourlyValues = [long]$invalidHourlyValues
            failedChecks = @()
            verifiedAtUtc = $audit.verifiedAtUtc
        }
        outputs = @(
            [ordered]@{
                type = 'prepared-bundle'
                fileName = [IO.Path]::GetFileName($finalPaths.Bundle)
                sha256 = (Get-FileHash -LiteralPath $stagedPaths.Bundle -Algorithm SHA256).Hash.ToLowerInvariant()
            },
            [ordered]@{
                type = 'rendered-html'
                fileName = [IO.Path]::GetFileName($finalPaths.Html)
                sha256 = (Get-FileHash -LiteralPath $stagedPaths.Html -Algorithm SHA256).Hash.ToLowerInvariant()
            },
            [ordered]@{
                type = 'verification-audit'
                fileName = [IO.Path]::GetFileName($finalPaths.Audit)
                sha256 = (Get-FileHash -LiteralPath $stagedPaths.Audit -Algorithm SHA256).Hash.ToLowerInvariant()
            }
        )
    }
    if ($Pdf) {
        $manifest.pdf = [ordered]@{
            renderer = $pdfMetadata.renderer
            browserVersion = $pdfMetadata.browser.product
            protocolVersion = $pdfMetadata.browser.protocolVersion
            browserRevision = $pdfMetadata.browser.revision
            printOptions = $pdfMetadata.printOptions
            pageCount = $pdfMetadata.pages.pageCount
            pageMediaBoxes = $pdfMetadata.pages.mediaBoxes
            pageGeometry = 'Letter landscape (11 x 8.5 in) with 0.35 in margins'
            layout = $pdfMetadata.layout
            networkRequests = $pdfMetadata.networkRequests
            sha256 = $pdfMetadata.pages.sha256
        }
        $manifest.outputs += [ordered]@{
            type = 'rendered-pdf'
            fileName = [IO.Path]::GetFileName($finalPaths.Pdf)
            sha256 = (Get-FileHash -LiteralPath $stagedPaths.Pdf -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
    Write-ExecutiveReportManifest -Path $stagedPaths.Manifest -Value $manifest

    $commitOrder = if ($Pdf) { @('Bundle', 'Html', 'Audit', 'Pdf', 'Manifest') } else { @('Bundle', 'Html', 'Audit', 'Manifest') }
    foreach ($name in $commitOrder) {
        [IO.File]::Move($stagedPaths[$name], $finalPaths[$name])
        $committedPaths.Add($finalPaths[$name])
    }
    Write-Output $finalPaths.Manifest
} catch {
    foreach ($path in @($committedPaths)) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    throw
} finally {
    if (Test-Path -LiteralPath $stagingRoot) {
        Remove-Item -LiteralPath $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
