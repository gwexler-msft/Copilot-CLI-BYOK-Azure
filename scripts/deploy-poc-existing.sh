#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v pwsh >/dev/null 2>&1 || {
  echo "PowerShell 7 (pwsh) is required for the attended POC driver." >&2
  exit 1
}

exec pwsh -NoLogo -NoProfile -File "$SCRIPT_DIR/deploy-poc-existing.ps1" "$@"
