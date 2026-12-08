#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
temporary="$(mktemp -d)"
trap 'rm -rf -- "$temporary"' EXIT
trace="$temporary/trace.txt"
fake="$temporary/pwsh"
cat >"$fake" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$ACP_TEST_TRACE"
exit "${ACP_TEST_EXIT:-0}"
EOF
chmod +x "$fake"
env -u COPILOT_HOME -u COPILOT_EXECUTABLE COPILOT_SDK_PATH="$temporary/sdk" \
  PATH="$temporary:$PATH" ACP_TEST_TRACE="$trace" \
  bash "$root/scripts/start-vscode-acp.sh"
diff -u <(printf '%s\n' -NoLogo -NoProfile -File "$root/scripts/start-vscode-acp.ps1" -CopilotSdkPath "$temporary/sdk") "$trace"
env -u COPILOT_HOME -u COPILOT_EXECUTABLE COPILOT_SDK_PATH="$temporary/sdk" ACP_TEST_EXIT=29 \
  PATH="$temporary:$PATH" ACP_TEST_TRACE="$trace" \
  bash "$root/scripts/start-vscode-acp.sh" && exit 1
echo 'PASS: Bash launcher preserves arguments and child exit status'

if VSCODE_CHAT=bad bash "$root/scripts/copilot-cli-byok.sh" 'https://placeholder.invalid/openai' >/dev/null 2>&1; then
  echo 'Invalid VSCODE_CHAT unexpectedly passed.' >&2
  exit 1
fi
if VSCODE_CHAT=1 TEST=1 bash "$root/scripts/copilot-cli-byok.sh" 'https://placeholder.invalid/openai' >/dev/null 2>&1; then
  echo 'VS Code launch with TEST=1 unexpectedly passed.' >&2
  exit 1
fi
echo 'PASS: invalid Bash launch combinations fail before provider setup'

output="$(env -u VSCODE_CHAT APIM_SUBSCRIPTION_KEY='' \
  bash "$root/scripts/copilot-cli-byok.sh" 'https://placeholder.invalid/openai' 2>&1 || true)"
if [[ "$output" == *unbound* ]]; then
  echo 'Default VSCODE_CHAT left an unbound variable.' >&2
  exit 1
fi
echo 'PASS: unset VSCODE_CHAT uses its initialized default'
