#requires -Version 7.0
[CmdletBinding()]
param(
  [string] $VsixPath = '',
  [string] $CodePath = '',
  [string] $CopilotPath = 'copilot',
  [string] $CopilotSdkPath = '',
  [string] $NodePath = 'node',
  [string] $OwnerPath = (Join-Path $PSScriptRoot 'start-vscode-acp-owner.mjs'),
  [string] $CopilotHome = ''
)

$ErrorActionPreference = 'Stop'

function Invoke-CodeCommand {
  param([string] $Executable, [string[]] $Arguments)
  $json = ConvertTo-Json -InputObject @($Arguments) -Compress
  $invocation = '$a = @(ConvertFrom-Json ''' + $json.Replace("'", "''") + "'); & '" +
    $Executable.Replace("'", "''") + "' @a; exit " + '$LASTEXITCODE'
  $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
  foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand',
      [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($invocation)))) {
    $start.ArgumentList.Add($argument)
  }
  $start.UseShellExecute = $false
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  foreach ($name in @($start.Environment.Keys)) {
    if ($name -match '^(COPILOT_|FOUNDRY_ACP_|AZURE_|BYOK_)' -or
        $name -in @('APIM_SUBSCRIPTION_KEY', 'GH_TOKEN', 'GITHUB_TOKEN')) {
      $null = $start.Environment.Remove($name)
    }
  }
  $process = [Diagnostics.Process]::Start($start)
  try {
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $output = $stdout.GetAwaiter().GetResult()
    $null = $stderr.GetAwaiter().GetResult()
    [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output }
  } finally {
    $process.Dispose()
  }
}

function Test-QualifiedCopilotVersion {
  param([string] $Output)
  if ($Output -notmatch '\b(\d+)\.(\d+)\.(\d+)(?:-([0-9]+))?\b') {
    return $false
  }
  $actual = for ($index = 1; $index -le 3; $index++) { [int]$Matches[$index] }
  $minimum = @(1, 0, 106)
  for ($index = 0; $index -lt $minimum.Count; $index++) {
    if ($actual[$index] -ne $minimum[$index]) {
      return $actual[$index] -gt $minimum[$index]
    }
  }
  if ([string]::IsNullOrEmpty($Matches[4])) { return $true }
  return [int]$Matches[4] -ge 8
}

if ($PWD.Provider.Name -ne 'FileSystem' -or ($IsWindows -and $PWD.Path.StartsWith('\\'))) {
  throw 'VS Code ACP requires a local filesystem workspace.'
}
$workspace = $PWD.Path
if (-not $VsixPath) {
  $VsixPath = Join-Path $PSScriptRoot '..\extensions\copilot-byok-acp\artifacts\copilot-byok-acp-0.1.0.vsix'
}
$VsixPath = (Resolve-Path -LiteralPath $VsixPath -ErrorAction Stop).Path
$trustedReleasePath = Join-Path $PSScriptRoot 'vscode-acp-release.json'
$trustedRelease = Get-Content -LiteralPath $trustedReleasePath -Raw | ConvertFrom-Json
$manifestPath = "$VsixPath.manifest.json"
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
  throw 'The VSIX manifest is missing. Build the extension or provide an approved VSIX with its adjacent manifest.'
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ($manifest.format -ne 1 -or $manifest.name -ne 'copilot-byok-acp' -or
    $manifest.artifact -ne (Split-Path -Leaf $VsixPath) -or
    $manifest.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or
    (Get-FileHash -LiteralPath $VsixPath -Algorithm SHA256).Hash -ne $manifest.sha256 -or
    $manifest.version -ne $trustedRelease.version -or
    "$($manifest.publisher).$($manifest.name)" -ne $trustedRelease.extensionId -or
    $trustedRelease.distribution -ne 'github-enterprise-side-load' -or
    $trustedRelease.signing -ne 'sha256-github-provenance' -or
    $manifest.sha256 -ne $trustedRelease.sha256) {
  throw 'The approved ACP VSIX identity or checksum is invalid. Nothing was installed or launched.'
}

if (-not $CodePath) {
  $CodePath = (Get-Command code -CommandType Application, ExternalScript -ErrorAction Stop |
    Select-Object -First 1).Source
}
$CodePath = (Resolve-Path -LiteralPath $CodePath -ErrorAction Stop).Path
$codeVersion = Invoke-CodeCommand -Executable $CodePath -Arguments @('--version')
if ($codeVersion.ExitCode -ne 0 -or $codeVersion.Output -notmatch '^(\d+\.\d+\.\d+)' -or
    [version]$Matches[1] -lt [version]'1.140.0') {
  throw 'Install VS Code 1.140 or later with native Chat before starting the ACP extension.'
}

$copilot = if ($CopilotPath -eq 'copilot') {
  (Get-Command copilot -CommandType Application, ExternalScript -ErrorAction Stop |
    Select-Object -First 1).Source
} else {
  (Resolve-Path -LiteralPath $CopilotPath -ErrorAction Stop).Path
}
$cliVersion = (& $copilot --version 2>$null) -join "`n"
if ($LASTEXITCODE -ne 0 -or -not (Test-QualifiedCopilotVersion -Output $cliVersion)) {
  throw 'The shared-session extension requires a qualified Copilot CLI at least 1.0.106-8.'
}
$sdkResolution = if ($CopilotSdkPath) {
  $sdkRoot = (Resolve-Path -LiteralPath $CopilotSdkPath -ErrorAction Stop).Path
  $candidate = Join-Path $sdkRoot 'dist'
  if (-not (Test-Path -LiteralPath (Join-Path $candidate 'extension.js') -PathType Leaf)) {
    $candidate = $sdkRoot
  }
  if (-not (Test-Path -LiteralPath (Join-Path $candidate 'extension.js') -PathType Leaf)) {
    throw 'CopilotSdkPath must identify the pinned @github/copilot-sdk package containing extension.js.'
  }
  [pscustomobject]@{ Root = $sdkRoot; Dist = $candidate }
} elseif ($env:COPILOT_EXTENSION_SDK_PATH) {
  $candidate = [IO.Path]::GetFullPath($env:COPILOT_EXTENSION_SDK_PATH)
  if (-not (Test-Path -LiteralPath (Join-Path $candidate 'extension.js') -PathType Leaf)) {
    throw 'COPILOT_EXTENSION_SDK_PATH must identify the pinned Copilot SDK directory containing extension.js.'
  }
  $root = if ((Split-Path -Leaf $candidate) -eq 'dist') { Split-Path -Parent $candidate } else { $candidate }
  [pscustomobject]@{ Root = $root; Dist = $candidate }
} else {
  throw 'The ACP companion requires -CopilotSdkPath or COPILOT_EXTENSION_SDK_PATH for the pinned Copilot SDK.'
}
$extensionSdkPath = $sdkResolution.Dist
$providerHelp = (& $copilot help providers 2>$null) -join "`n"
if ($LASTEXITCODE -ne 0 -or $providerHelp -notmatch '\bCOPILOT_PROVIDER_API_KEY_COMMAND\b') {
  throw 'The selected Copilot CLI does not support the renewable credential command.'
}
$node = if ($NodePath -eq 'node') {
  (Get-Command node -CommandType Application, ExternalScript -ErrorAction Stop |
    Select-Object -First 1).Source
} else {
  (Resolve-Path -LiteralPath $NodePath -ErrorAction Stop).Path
}
$ownerScript = (Resolve-Path -LiteralPath $OwnerPath -ErrorAction Stop).Path

if (-not $CopilotHome) {
  $CopilotHome = if ($env:COPILOT_HOME) { $env:COPILOT_HOME } else {
    Join-Path $(if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }) '.copilot'
  }
}
$CopilotHome = [IO.Path]::GetFullPath($CopilotHome)
$extensions = Join-Path $CopilotHome 'extensions'
$target = Join-Path $extensions 'foundry-acp-live'
foreach ($directory in @($CopilotHome, $extensions, $target)) {
  if ((Test-Path -LiteralPath $directory) -and
      ((Get-Item -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'The CLI companion installation path must not use symbolic links or junctions.'
  }
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::OpenRead($VsixPath)
$contents = @{}
try {
  $entry = $archive.GetEntry('extension/package.json')
  if (-not $entry) { throw 'The VSIX package manifest is missing.' }
  $reader = [IO.StreamReader]::new($entry.Open())
  try { $package = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
  if ($package.version -ne $manifest.version -or
      "$($package.publisher).$($package.name)" -ne "$($manifest.publisher).$($manifest.name)") {
    throw 'The VSIX package identity does not match the adjacent manifest.'
  }
  foreach ($file in @('extension.mjs', 'bridge.cjs', 'bridgeFiles.cjs')) {
    $entries = @($archive.Entries | Where-Object FullName -eq "extension/cli-companion/$file")
    if ($entries.Count -ne 1 -or $entries[0].Length -gt 131072) {
      throw 'The VSIX CLI companion files are invalid.'
    }
    $destination = Join-Path $target $file
    if ((Test-Path -LiteralPath $destination) -and
        ((Get-Item -LiteralPath $destination).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw 'Refusing to overwrite a linked companion file.'
    }
    $stream = $entries[0].Open()
    $memory = [IO.MemoryStream]::new()
    try {
      $stream.CopyTo($memory)
      $contents[$file] = $memory.ToArray()
    } finally {
      $stream.Dispose()
      $memory.Dispose()
    }
  }
} finally {
  $archive.Dispose()
}

$installed = Invoke-CodeCommand -Executable $CodePath -Arguments @('--install-extension', $VsixPath, '--force')
if ($installed.ExitCode -ne 0) {
  throw 'VS Code extension installation failed. The CLI was not launched.'
}
$null = New-Item -ItemType Directory -Path $target -Force
foreach ($file in $contents.Keys) {
  [IO.File]::WriteAllBytes((Join-Path $target $file), $contents[$file])
}
$opened = Invoke-CodeCommand -Executable $CodePath -Arguments @('--new-window', $workspace)
if ($opened.ExitCode -ne 0) {
  throw 'VS Code could not open the local workspace. The CLI was not launched.'
}

Write-Host 'Starting the configured BYOK CLI owner with native VS Code Chat.'
Write-Host 'The CLI owner uses the renewable credential command; no provider JWT is passed to VS Code.'
& $node $ownerScript --cli $copilot --sdk $sdkResolution.Root --home $CopilotHome --cwd $workspace
$cliExitCode = $LASTEXITCODE
exit $cliExitCode
