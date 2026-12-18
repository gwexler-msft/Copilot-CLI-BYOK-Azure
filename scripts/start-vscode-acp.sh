#!/usr/bin/env bash
set -euo pipefail

command -v pwsh >/dev/null 2>&1 || {
  echo 'VS Code ACP setup requires PowerShell 7 (pwsh).' >&2
  exit 1
}
script_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
arguments=()
[[ -z "${VSCODE_VSIX_PATH:-}" ]] || arguments+=(-VsixPath "$VSCODE_VSIX_PATH")
[[ -z "${VSCODE_CODE_PATH:-}" ]] || arguments+=(-CodePath "$VSCODE_CODE_PATH")
[[ -z "${COPILOT_HOME:-}" ]] || arguments+=(-CopilotHome "$COPILOT_HOME")
[[ -z "${COPILOT_EXECUTABLE:-}" ]] || arguments+=(-CopilotPath "$COPILOT_EXECUTABLE")
[[ -z "${COPILOT_SDK_PATH:-}" ]] || arguments+=(-CopilotSdkPath "$COPILOT_SDK_PATH")
[[ -z "${NODE_EXECUTABLE:-}" ]] || arguments+=(-NodePath "$NODE_EXECUTABLE")
exec pwsh -NoLogo -NoProfile -File "$script_root/start-vscode-acp.ps1" "${arguments[@]}"
