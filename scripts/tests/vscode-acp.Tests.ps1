#requires -Version 7.0
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$launcher = Join-Path $repo 'scripts\start-vscode-acp.ps1'
$wrapper = Join-Path $repo 'scripts\copilot-cli-byok.ps1'
$vsix = Join-Path $repo 'extensions\copilot-byok-acp\artifacts\copilot-byok-acp-0.1.0.vsix'
if (-not (Test-Path -LiteralPath $vsix -PathType Leaf)) {
  throw 'Build the ACP extension before running launcher regressions.'
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('byok-acp-launcher-' + [guid]::NewGuid().ToString('N'))
$saved = @{}
foreach ($name in @('CODE_TRACE', 'COPILOT_HOME', 'FOUNDRY_ACP_AUTO_START', 'EXPECTED_ACP_SDK_DIST', 'EXPECTED_ACP_SDK_ROOT',
    'COPILOT_PROVIDER_API_KEY_COMMAND', 'COPILOT_PROVIDER_API_KEY',
    'AZURE_CONFIG_DIR', 'APIM_SUBSCRIPTION_KEY', 'GH_TOKEN', 'GITHUB_TOKEN')) {
  $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$oldExit = $global:LASTEXITCODE
try {
  $null = New-Item -ItemType Directory -Path $temporary -Force
  $env:CODE_TRACE = Join-Path $temporary 'code-trace.jsonl'
  $env:COPILOT_HOME = Join-Path $temporary 'copilot-home'
  $env:FOUNDRY_ACP_AUTO_START = 'previous'
  $env:COPILOT_PROVIDER_API_KEY_COMMAND = 'pinned fixture helper'
  $env:COPILOT_PROVIDER_API_KEY = $null
  $env:AZURE_CONFIG_DIR = 'fixture cache'
  $env:GH_TOKEN = 'fixture-github-token'

  $code = Join-Path $temporary 'code fixture.ps1'
  @'
$forbidden = @(Get-ChildItem Env: | Where-Object {
  $_.Name -match '^(COPILOT_|FOUNDRY_ACP_|AZURE_|BYOK_)' -or
  $_.Name -in @('APIM_SUBSCRIPTION_KEY','GH_TOKEN','GITHUB_TOKEN')
})
[IO.File]::AppendAllText($env:CODE_TRACE, (ConvertTo-Json -InputObject @{
  arguments = @($args)
  forbidden = @($forbidden.Name)
} -Compress) + "`n")
if ($forbidden.Count) { exit 91 }
if ($args -contains '--version') { '1.140.0' }
exit 0
'@ | Set-Content -LiteralPath $code -Encoding utf8

  $copilot = Join-Path $temporary 'copilot fixture.ps1'
  $sdk = Join-Path $temporary 'copilot-sdk'
  $sdkDist = Join-Path $sdk 'dist'
  $null = New-Item -ItemType Directory -Path $sdkDist -Force
  'fixture' | Set-Content -LiteralPath (Join-Path $sdkDist 'extension.js') -Encoding utf8
  @'
$global:LASTEXITCODE = 0
if (($args -join ' ') -eq '--version') { 'GitHub Copilot CLI 1.0.106-8.'; return }
if (($args -join ' ') -eq 'help providers') { 'COPILOT_PROVIDER_API_KEY_COMMAND'; return }
if ($args.Count) { throw "Unexpected Copilot setup arguments: $($args -join ' ')" }
if ($env:COPILOT_PROVIDER_API_KEY_COMMAND -cne 'pinned fixture helper') {
  throw 'The provider credential command changed.'
}
foreach ($file in @('extension.mjs','bridge.cjs','bridgeFiles.cjs')) {
  if (-not (Test-Path -LiteralPath (Join-Path $env:COPILOT_HOME "extensions\foundry-acp-live\$file"))) {
    throw 'The companion was not installed before CLI startup.'
  }
}
'@ | Set-Content -LiteralPath $copilot -Encoding utf8

  $node = Join-Path $temporary 'node fixture.ps1'
  @'
$global:LASTEXITCODE = 0
$owner = $args[0]
$arguments = @($args | Select-Object -Skip 1)
if ($owner -notlike '*start-vscode-acp-owner.mjs') { throw 'Owner script was not selected.' }
if ($arguments.Count -ne 8 -or $arguments[0] -ne '--cli' -or $arguments[2] -ne '--sdk' -or
    $arguments[4] -ne '--home' -or $arguments[6] -ne '--cwd') {
  throw "Unexpected owner arguments: $($arguments -join ' ')"
}
if ($arguments[3] -cne $env:EXPECTED_ACP_SDK_ROOT) { throw 'Owner SDK path changed.' }
'@ | Set-Content -LiteralPath $node -Encoding utf8

  Push-Location -LiteralPath $temporary
  try {
    $env:EXPECTED_ACP_SDK_DIST = $sdkDist
    $env:EXPECTED_ACP_SDK_ROOT = $sdk
    & $launcher -VsixPath $vsix -CodePath $code -CopilotPath $copilot -CopilotSdkPath $sdk -NodePath $node
  } finally {
    Pop-Location
  }
  if ($LASTEXITCODE -ne 0 -or $env:FOUNDRY_ACP_AUTO_START -cne 'previous') {
    throw 'Launcher exit or parent bridge environment was not preserved.'
  }
  $records = @(Get-Content -LiteralPath $env:CODE_TRACE | ForEach-Object { ConvertFrom-Json $_ })
  if ($records.Count -ne 3 -or $records[0].arguments[0] -cne '--version' -or
      $records[1].arguments[0] -cne '--install-extension' -or
      $records[2].arguments[0] -cne '--new-window' -or
      $records[2].arguments[1] -cne $temporary -or
      @($records | Where-Object { @($_.forbidden | Where-Object { $_ }).Count -ne 0 }).Count -ne 0) {
    throw "Code did not receive the expected sanitized install/open commands: $($records | ConvertTo-Json -Depth 5 -Compress)"
  }
  Write-Output 'PASS: VSIX/companion install before SDK-owned CLI launch; Code environment stripped'

  $withoutSdk = $false
  try {
    & $launcher -VsixPath $vsix -CodePath $code -CopilotPath $copilot
  } catch {
    $withoutSdk = $_.Exception.Message -like '*CopilotSdkPath*'
  }
  if (-not $withoutSdk) {
    throw 'The launcher accepted ACP startup without a pinned Copilot extension SDK path.'
  }
  Write-Output 'PASS: ACP startup requires the pinned Copilot extension SDK path'

  $env:COPILOT_EXTENSION_SDK_PATH = $sdkDist
  $env:EXPECTED_ACP_SDK_DIST = $sdkDist
  $env:EXPECTED_ACP_SDK_ROOT = $sdk
  try {
    Push-Location -LiteralPath $temporary
    try {
      & $launcher -VsixPath $vsix -CodePath $code -CopilotPath $copilot -NodePath $node
    } finally {
      Pop-Location
    }
  } finally {
    $env:COPILOT_EXTENSION_SDK_PATH = $null
  }
  Write-Output 'PASS: ACP startup maps the SDK dist environment setting to its package root'

  $flatSdk = Join-Path $temporary 'copilot-sdk-flat'
  $null = New-Item -ItemType Directory -Path $flatSdk -Force
  'fixture' | Set-Content -LiteralPath (Join-Path $flatSdk 'extension.js') -Encoding utf8
  $env:COPILOT_EXTENSION_SDK_PATH = $flatSdk
  $env:EXPECTED_ACP_SDK_DIST = $flatSdk
  $env:EXPECTED_ACP_SDK_ROOT = $flatSdk
  try {
    Push-Location -LiteralPath $temporary
    try {
      & $launcher -VsixPath $vsix -CodePath $code -CopilotPath $copilot -NodePath $node
    } finally {
      Pop-Location
    }
  } finally {
    $env:COPILOT_EXTENSION_SDK_PATH = $null
  }
  Write-Output 'PASS: ACP startup accepts the flat SDK layout bundled with Copilot CLI'

  foreach ($flag in @('Test', 'PrintOnly')) {
    $rejected = $false
    try {
      $parameters = @{ VSCodeChat = $true; $flag = $true }
      & $wrapper @parameters
    } catch {
      $rejected = $_.Exception.Message -like '*cannot be combined*'
    }
    if (-not $rejected) { throw "-VSCodeChat with -$flag was not rejected before setup." }
  }
  Write-Output 'PASS: incompatible wrapper modes fail before authentication or launch'

  $badDirectory = Join-Path $temporary 'unapproved'
  $null = New-Item -ItemType Directory -Path $badDirectory
  Copy-Item -LiteralPath $vsix -Destination (Join-Path $badDirectory (Split-Path -Leaf $vsix))
  @{ format = 1; name = 'copilot-byok-acp'; version = '0.1.0'; publisher = 'local-foundry';
     artifact = (Split-Path -Leaf $vsix); sha256 = ('0' * 64) } |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $badDirectory ((Split-Path -Leaf $vsix) + '.manifest.json'))
  $before = @(Get-Content -LiteralPath $env:CODE_TRACE).Count
  $failed = $false
  try {
    & $launcher -VsixPath (Join-Path $badDirectory (Split-Path -Leaf $vsix)) -CodePath $code -CopilotPath $copilot -CopilotSdkPath $sdk -NodePath $node
  } catch {
    $failed = $_.Exception.Message -like '*checksum is invalid*'
  }
  if (-not $failed -or @(Get-Content -LiteralPath $env:CODE_TRACE).Count -ne $before) {
    throw 'Checksum mismatch did not fail before launching Code or Copilot.'
  }
  Write-Output 'PASS: unapproved VSIX cannot install or launch'

  $releasePath = Join-Path $repo 'scripts\vscode-acp-release.json'
  $releaseContents = Get-Content -LiteralPath $releasePath -Raw
  $changedRelease = $releaseContents.Replace(
    '"distribution": "github-enterprise-side-load"',
    '"distribution": "marketplace"'
  )
  try {
    Set-Content -LiteralPath $releasePath -Value $changedRelease -NoNewline
    $failed = $false
    try { & $launcher -VsixPath $vsix -CodePath $code -CopilotPath $copilot -CopilotSdkPath $sdk -NodePath $node }
    catch { $failed = $_.Exception.Message -like '*identity or checksum is invalid*' }
    if (-not $failed) { throw 'A changed release distribution policy was not rejected.' }
  } finally {
    Set-Content -LiteralPath $releasePath -Value $releaseContents -NoNewline
  }
  Write-Output 'PASS: the launcher rejects a release policy change outside the approved side-load contract'

  $copilotOld = Join-Path $temporary 'copilot old.ps1'
  @'
$global:LASTEXITCODE = 0
if (($args -join ' ') -eq '--version') { 'GitHub Copilot CLI 1.0.106-1.'; return }
if (($args -join ' ') -eq 'help providers') { 'COPILOT_PROVIDER_API_KEY_COMMAND'; return }
throw 'Older CLI must be rejected before startup.'
'@ | Set-Content -LiteralPath $copilotOld -Encoding utf8
  $failed = $false
  try {
    & $launcher -VsixPath $vsix -CodePath $code -CopilotPath $copilotOld -CopilotSdkPath $sdk -NodePath $node
  } catch {
    $failed = $_.Exception.Message -like '*at least 1.0.106-8*'
  }
  if (-not $failed) { throw 'Copilot CLI prerelease 1.0.106-1 was not rejected.' }
  Write-Output 'PASS: unqualified Copilot CLI prereleases are rejected'
} finally {
  foreach ($name in $saved.Keys) {
    [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
  }
  $global:LASTEXITCODE = $oldExit
  if (Test-Path -LiteralPath $temporary) {
    Remove-Item -LiteralPath $temporary -Recurse -Force
  }
}
