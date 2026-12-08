#requires -Version 7.0
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$code = Join-Path $env:LOCALAPPDATA 'Programs\Microsoft VS Code\bin\code.cmd'
$root = Split-Path -Parent $PSScriptRoot
$vsix = Join-Path $root 'artifacts\copilot-byok-acp-0.1.0.vsix'
if (-not (Test-Path -LiteralPath $vsix -PathType Leaf)) {
  throw 'Build/package the VSIX before lifecycle qualification.'
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('copilot-byok-vsix-lifecycle-' + [guid]::NewGuid().ToString('N'))
$extensions = Join-Path $temporary 'extensions'
$data = Join-Path $temporary 'data'
try {
  foreach ($attempt in 1..2) {
    & $code --user-data-dir $data --extensions-dir $extensions `
      --install-extension $vsix --force
    if ($LASTEXITCODE -ne 0) { throw "VSIX install attempt $attempt failed." }
    $listed = @(& $code --user-data-dir $data --extensions-dir $extensions `
        --list-extensions --show-versions)
    if (($listed | Where-Object { $_ -eq 'local-foundry.copilot-byok-acp@0.1.0' }).Count -ne 1) {
      throw "VSIX install attempt $attempt was not discoverable."
    }
  }
  & $code --user-data-dir $data --extensions-dir $extensions `
    --uninstall-extension local-foundry.copilot-byok-acp --force
  if ($LASTEXITCODE -ne 0) { throw 'VSIX uninstall failed.' }
  $listed = @(& $code --user-data-dir $data --extensions-dir $extensions `
      --list-extensions --show-versions)
  if (($listed | Where-Object { $_ -match '^local-foundry\.copilot-byok-acp@' }).Count -ne 0) {
    throw 'VSIX remained installed after uninstall.'
  }
  & $code --user-data-dir $data --extensions-dir $extensions `
    --install-extension $vsix --force
  if ($LASTEXITCODE -ne 0) { throw 'VSIX rollback/reinstall failed.' }
  $listed = @(& $code --user-data-dir $data --extensions-dir $extensions `
      --list-extensions --show-versions)
  if (($listed | Where-Object { $_ -eq 'local-foundry.copilot-byok-acp@0.1.0' }).Count -ne 1) {
    throw 'VSIX rollback/reinstall was not discoverable.'
  }
  Write-Output 'PASS: isolated VSIX install, forced upgrade, uninstall, and rollback/reinstall'
} finally {
  if (Test-Path -LiteralPath $temporary) {
    Remove-Item -LiteralPath $temporary -Recurse -Force
  }
}
