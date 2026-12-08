#!/usr/bin/env bash
set -euo pipefail
if ! command -v pwsh >/dev/null 2>&1; then
  printf '%s\n' 'PowerShell 7 (pwsh) is required to execute the shared APIM policy expressions.' >&2
  exit 1
fi
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* || "${OSTYPE:-}" == win32* ]] &&
  command -v cygpath >/dev/null 2>&1 &&
  { command -v bash.exe >/dev/null 2>&1 || command -v bash >/dev/null 2>&1; }; then
  git_root="$(cygpath -m / 2>/dev/null || true)"
  if [[ "$git_root" == */Git/ ]]; then
    git_program_files="${git_root%/Git/}"
    git_bash="$(cygpath -u "${git_root}bin/bash.exe" 2>/dev/null || true)"
    if [[ -n "$git_program_files" && -x "$git_bash" ]]; then
      quote_pwsh() {
        local value=${1//\'/\'\'}
        printf "'%s'" "$value"
      }
      quote_pwsh_argument() {
        if [[ "$1" =~ ^-[A-Za-z][A-Za-z0-9-]*(:.*)?$ ]]; then
          printf '%s' "$1"
        else
          quote_pwsh "$1"
        fi
      }
      script_path="$(cygpath -w "$script_dir/caller-auth.Tests.ps1")"
      pwsh_command="\$env:ProgramFiles=$(quote_pwsh "$git_program_files"); & $(quote_pwsh "$script_path")"
      for argument in "$@"; do
        pwsh_command+=" $(quote_pwsh_argument "$argument")"
      done
      exec pwsh -NoProfile -NonInteractive -Command "$pwsh_command"
    fi
  fi
fi
exec pwsh -NoProfile -NonInteractive -File "$script_dir/caller-auth.Tests.ps1" "$@"
