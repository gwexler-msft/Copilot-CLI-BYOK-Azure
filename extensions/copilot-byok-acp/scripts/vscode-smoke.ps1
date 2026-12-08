#requires -Version 7.0
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$repository = Split-Path -Parent (Split-Path -Parent $root)
$code = Join-Path $env:LOCALAPPDATA 'Programs\Microsoft VS Code\bin\code.cmd'
if (-not (Test-Path -LiteralPath $code -PathType Leaf)) {
  throw 'Install VS Code for the extension-host smoke test.'
}
& npm run build
if ($LASTEXITCODE -ne 0) { throw "Extension build failed with exit $LASTEXITCODE." }

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('copilot-byok-vscode-smoke-' + [guid]::NewGuid().ToString('N'))
$result = Join-Path $temporary 'result.txt'
$logs = Join-Path $temporary 'logs'
$workspace = Join-Path $temporary 'workspace'
$userData = Join-Path $temporary 'user-data'
$userSettings = Join-Path $userData 'User\settings.json'
try {
  $null = New-Item -ItemType Directory -Path $logs,$workspace,(Split-Path -Parent $userSettings) -Force
  @{
    'security.workspace.trust.enabled' = $false
    'security.workspace.trust.startupPrompt' = 'never'
  } | ConvertTo-Json | Set-Content -LiteralPath $userSettings -Encoding utf8
  $env:ACP_TEST_CLI = (Resolve-Path -LiteralPath (
    Join-Path $repository '.tools\copilot-cli-1.0.106-8\node_modules\@github\copilot-win32-x64\copilot.exe'
  ) -ErrorAction Stop).Path
  $env:ACP_TEST_SDK = (Resolve-Path -LiteralPath (
    Join-Path $repository '.tools\copilot-sdk-1.0.34\node_modules\@github\copilot-sdk'
  ) -ErrorAction Stop).Path
  $env:ACP_VSCODE_SMOKE_RESULT = $result
  & $code `
    --user-data-dir $userData `
    --extensions-dir (Join-Path $temporary 'extensions') `
    --disable-extensions `
    --extensionDevelopmentPath $root `
    --extensionTestsPath (Join-Path $root 'tests\vscode-smoke.cjs') `
    --skip-release-notes `
    --skip-welcome `
    --wait `
    --verbose `
    --new-window `
    $workspace `
    --logsPath $logs
  if ($LASTEXITCODE -ne 0) { throw "VS Code extension-host smoke failed with exit $LASTEXITCODE." }
  if (-not (Test-Path -LiteralPath $result -PathType Leaf) -or
      (Get-Content -LiteralPath $result -Raw).Trim() -ne 'passed') {
    $details = if (Test-Path -LiteralPath $result) { Get-Content -LiteralPath $result -Raw } else { 'No result file.' }
    Get-ChildItem -LiteralPath $logs -Recurse -File -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 20 | ForEach-Object {
        Write-Output "Log: $($_.FullName)"
        Get-Content -LiteralPath $_.FullName -Tail 40 -ErrorAction SilentlyContinue
      }
    throw "VS Code extension-host smoke did not pass: $details"
  }
  Write-Output 'PASS: native VS Code Chat sent first and follow-up prompts through one real CLI session.'
} finally {
  Remove-Item Env:ACP_VSCODE_SMOKE_RESULT -ErrorAction SilentlyContinue
  Remove-Item Env:ACP_TEST_CLI -ErrorAction SilentlyContinue
  Remove-Item Env:ACP_TEST_SDK -ErrorAction SilentlyContinue
  if (Test-Path -LiteralPath $temporary) {
    $cleanupFailure = $null
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
      try {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction Stop
        $cleanupFailure = $null
        break
      } catch [System.IO.IOException] {
        $cleanupFailure = $_
        Start-Sleep -Milliseconds 250
      }
    }
    if ($cleanupFailure) { throw $cleanupFailure }
  }
}
