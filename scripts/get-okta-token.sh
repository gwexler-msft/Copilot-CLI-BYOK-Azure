#!/usr/bin/env bash
set +x
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/resolve-copilot-tools.sh" || exit 1
byok_initialize_tool_path || exit 1
byok_require_node || exit 1
node "$script_dir/okta/token.mjs" "$@"
