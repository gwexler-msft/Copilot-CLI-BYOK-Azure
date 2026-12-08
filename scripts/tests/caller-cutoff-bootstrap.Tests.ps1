#requires -Version 7.4
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '../..'
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('byok-cutoff-bootstrap-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temporary

try {
    $script = Join-Path $root 'scripts\prepare-caller-cutoff-bootstrap.ps1'
    . $script -DefinitionsOnly
    $powerShellSource = Get-Content -LiteralPath $script -Raw
    $bashSource = Get-Content -LiteralPath (Join-Path $root 'scripts\prepare-caller-cutoff-bootstrap.sh') -Raw
    if (-not $powerShellSource.Contains('az rest --method get') -or -not $bashSource.Contains('az rest --method get') -or
        $powerShellSource.Contains('az apim nv list') -or $bashSource.Contains('az apim nv list')) {
        throw 'Internal-VNet APIM named values must be read through ARM control plane, never APIM management data plane.'
    }

    foreach ($case in @(
        @{ name = 'missing-group'; group = $false; apims = @(); states = @(); expected = $true },
        @{ name = 'missing-apim'; group = $true; apims = @(); states = @(); expected = $true },
        @{ name = 'missing-state'; group = $true; apims = @('apim'); states = @(); expected = $true },
        @{ name = 'existing-state'; group = $true; apims = @('apim'); states = @('byok-group-monthly-caller-state','byok-group-monthly-native-caller-state'); expected = $false }
    )) {
        $value = Resolve-CallerCutoffBootstrap $case.group $case.apims $case.states
        if ($value -ne $case.expected) { throw "$($case.name) resolved the wrong caller cutoff bootstrap value." }
    }

    $rejected = $false
    try { $null = Resolve-CallerCutoffBootstrap $true @('apim') @('byok-group-monthly-caller-state') } catch { $rejected = $true }
    if (-not $rejected) { throw 'Partial caller cutoff state must fail closed.' }
    Write-Output 'PASS: caller cutoff bootstrap is first-install-only, preserves complete state, and rejects partial state.'
} finally {
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
