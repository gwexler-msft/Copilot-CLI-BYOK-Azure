[CmdletBinding()]
param()

$localToolsRoot = Join-Path (Split-Path -Parent $PSScriptRoot) '.tools'
$localToolBins = @(
    (Join-Path $localToolsRoot 'azure-cli\bin')
    (Join-Path $localToolsRoot 'bicep')
    (Join-Path $localToolsRoot 'node')
    (Join-Path $localToolsRoot 'python')
)
$githubCliCandidates = @(
    (Join-Path $localToolsRoot 'github-cli\bin\gh.exe')
    (Join-Path $localToolsRoot 'gh\gh.exe')
)
$githubCli = $githubCliCandidates | Where-Object {
    Test-Path -LiteralPath $_ -PathType Leaf
} | Select-Object -First 1
if ($githubCli) {
    $localToolBins += Split-Path -Parent $githubCli
}
$localToolFiles = @(
    (Join-Path $localToolBins[0] 'az.cmd')
    (Join-Path $localToolBins[1] 'bicep.exe')
    (Join-Path $localToolBins[2] 'node.exe')
    (Join-Path $localToolBins[2] 'npm.cmd')
    (Join-Path $localToolBins[3] 'python.exe')
)

$missingLocalTools = @($localToolFiles | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf -ErrorAction Stop) })
if ($missingLocalTools.Count) {
    $pathTools = @('az','bicep','node','npm','python')
    $missingPathTools = @($pathTools | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
    if ($missingPathTools.Count) {
        throw "Required tools are unavailable. Missing local files: $($missingLocalTools -join ', '). Missing PATH tools: $($missingPathTools -join ', ')."
    }
    Write-Host 'Solution-local tool bundle is absent; using the verified PATH toolchain.' -ForegroundColor Cyan
    return
}

$otherPathEntries = @($env:PATH -split ';' | Where-Object { $_ -notin $localToolBins })
$env:PATH = ($localToolBins + $otherPathEntries) -join ';'
$env:AZURE_BICEP_USE_BINARY_FROM_PATH = 'true'

$enabledTools = if ($githubCli) {
    'Azure CLI, Bicep, Node.js, npm, Python, and GitHub CLI'
} else {
    'Azure CLI, Bicep, Node.js, npm, and Python'
}
Write-Host "Solution-local $enabledTools enabled for this terminal." -ForegroundColor Cyan
