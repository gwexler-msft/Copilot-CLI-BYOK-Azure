#!/usr/bin/env bash
set -euo pipefail

test_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
wrapper="$test_directory/../copilot-cli-byok.sh"
okta_helper="$test_directory/../get-okta-token.sh"
source "$test_directory/../resolve-copilot-tools.sh"
unset HOMEBREW_PREFIX NVM_BIN NVM_DIR FNM_MULTISHELL_PATH VOLTA_HOME NPM_CONFIG_PREFIX npm_config_prefix
unset -f node npm copilot
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
export MOCK_TOOL_STATE="$scratch"
system_bin="$scratch/system-bin"
mkdir -p "$system_bin"
for utility in bash dirname sed grep; do
  printf '#!/bin/bash\nexec %q "$@"\n' "$(command -v "$utility")" > "$system_bin/$utility"
  chmod +x "$system_bin/$utility"
done
cat > "$scratch/node" <<'NODE'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == --version ]]; then
  version="$(< "${BASH_SOURCE[0]}.version")"
  case "$version" in
    failed) printf '%s\n' private-fixture-details >&2; exit 17 ;;
    empty) exit 0 ;;
    malformed) printf '%s\n' private-fixture-details; exit 0 ;;
  esac
  printf '%s\n' "$version"
  exit 0
fi
[[ "$#" == 3 && "$1" == */okta/token.mjs && "$2" == --config ]] || exit 1
printf '%s\n' "${BASH_SOURCE[0]}" > "$MOCK_TOOL_STATE/node-invocation"
printf '%s\n' fixture.okta.signature
NODE
cat > "$scratch/copilot" <<'COPILOT'
#!/usr/bin/env bash
set -euo pipefail
[[ "$#" == 0 && "$COPILOT_OFFLINE" == true && "$COPILOT_AUTO_UPDATE" == false &&
   "$COPILOT_PROVIDER_BASE_URL" == https://gateway.example.test/openai &&
   "$COPILOT_PROVIDER_TYPE" == azure && "$COPILOT_PROVIDER_WIRE_API" == responses &&
   "$COPILOT_MODEL" == gpt-5.6-sol && "$COPILOT_PROVIDER_API_KEY" == fixture-key &&
   -z "${COPILOT_PROVIDER_API_KEY_COMMAND:-}" && -z "${COPILOT_PROVIDER_BEARER_TOKEN:-}" &&
   "$(pwd -P)" == "$MOCK_EXPECTED_HOME" ]] || exit 1
printf '%s\n' "${BASH_SOURCE[0]}" > "$MOCK_TOOL_STATE/copilot-invocation"
COPILOT
cat > "$scratch/npm" <<'NPM'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == 'config get prefix' ]] || exit 1
printf '%s\n' prefix-query >> "$MOCK_TOOL_STATE/npm-requests"
if [[ "${MOCK_NPM_FAILURE:-0}" == 1 ]]; then
  printf '%s\n' private-fixture-details >&2
  exit 7
fi
printf '%s\n' "$MOCK_NPM_PREFIX"
NPM
cat > "$system_bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' request >> "$MOCK_TOOL_STATE/smoke-requests"
CURL
chmod +x "$scratch/node" "$scratch/copilot" "$scratch/npm" "$system_bin/curl"

install_fixture() {
  mkdir -p "$1"
  cp "$scratch/node" "$1/node"
  cp "$scratch/copilot" "$1/copilot"
  printf '%s\n' "${2:-v22.19.0}" > "$1/node.version"
}

for layout in homebrew-arm homebrew-intel homebrew-keg nvm-active nvm-installed fnm-active volta npm-global npm-prefix npm-prefix-lowercase; do
  (
    root="$scratch/$layout user's tools"
    export HOME="$root/home"
    unset HOMEBREW_PREFIX NVM_BIN NVM_DIR FNM_MULTISHELL_PATH VOLTA_HOME NPM_CONFIG_PREFIX npm_config_prefix
    mkdir -p "$HOME"
    case "$layout" in
      homebrew-arm) export HOMEBREW_PREFIX="$root/opt/homebrew"; bin="$HOMEBREW_PREFIX/bin" ;;
      homebrew-intel) export HOMEBREW_PREFIX="$root/usr/local"; bin="$HOMEBREW_PREFIX/bin" ;;
      homebrew-keg) export HOMEBREW_PREFIX="$root/opt/homebrew"; bin="$HOMEBREW_PREFIX/opt/node@22/bin" ;;
      nvm-active) export NVM_BIN="$root/active node/bin"; bin="$NVM_BIN" ;;
      nvm-installed) bin="$HOME/.nvm/versions/node/v22.19.0/bin" ;;
      fnm-active) export FNM_MULTISHELL_PATH="$root/fnm shell"; bin="$FNM_MULTISHELL_PATH/bin" ;;
      volta) bin="$HOME/.volta/bin" ;;
      npm-global) bin="$HOME/.npm-global/bin" ;;
      npm-prefix) export NPM_CONFIG_PREFIX="$root/npm prefix"; bin="$NPM_CONFIG_PREFIX/bin" ;;
      npm-prefix-lowercase) export npm_config_prefix="$root/npm prefix"; bin="$npm_config_prefix/bin" ;;
    esac
    install_fixture "$bin"
    export PATH="$system_bin"
    byok_initialize_tool_path
    [[ "$(command -v node)" == "$bin/node" && "$(command -v copilot)" == "$bin/copilot" ]] || {
      printf 'Installed tools were not discovered: %s\n' "$layout" >&2; exit 1
    }
    previous_path="$PATH"
    byok_initialize_tool_path
    [[ "$PATH" == "$previous_path" ]] || { echo 'Tool discovery duplicated PATH entries.' >&2; exit 1; }
    printf 'PASS: Bash discovers %s tools with spaces/quotes and idempotent PATH updates\n' "$layout"
  )
done

(
  install_fixture "$scratch/current" v22.19.0
  install_fixture "$scratch/other/bin" v24.2.0
  export PATH="$scratch/current:$system_bin" HOMEBREW_PREFIX="$scratch/other"
  byok_initialize_tool_path
  byok_require_node
  [[ "$(command -v node)" == "$scratch/current/node" && "$(command -v copilot)" == "$scratch/current/copilot" ]] || {
    echo 'Discovery replaced existing compatible tools.' >&2; exit 1
  }
)
printf '%s\n' 'PASS: Bash preserves existing compatible PATH tools'

for node_case in missing older supported-22 supported-24 prerelease fallback failed empty malformed multiple-versions; do
  (
    bin="$scratch/node-$node_case"
    version=v22.19.0 expected_success=1
    case "$node_case" in
      missing) expected_success=0 ;;
      older) version=v20.19.0; expected_success=0 ;;
      supported-24) version=v24.2.0 ;;
      prerelease) version=v24.0.0-rc.1 ;;
      fallback) version=v20.19.0 ;;
      failed|empty|malformed) version="$node_case"; expected_success=0 ;;
      multiple-versions) version=$'v22.19.0\nv24.2.0'; expected_success=0 ;;
    esac
    if [[ "$node_case" != missing ]]; then install_fixture "$bin" "$version"; fi
    if [[ "$node_case" == fallback ]]; then install_fixture "$bin/newer" v24.2.0; fi
    export PATH="$bin:$system_bin"
    if [[ "$node_case" == fallback ]]; then export PATH="$PATH:$bin/newer"; fi
    succeeded=0
    if byok_require_node > "$scratch/node-output" 2> "$scratch/node-error"; then succeeded=1; fi
    [[ "$succeeded" == "$expected_success" && ! -s "$scratch/node-output" ]] || {
      printf 'Node resolution failed: %s\n' "$node_case" >&2; exit 1
    }
    if [[ "$node_case" == fallback ]]; then
      [[ "$(command -v node)" == "$bin/newer/node" ]] || { echo 'A compatible installed Node was shadowed.' >&2; exit 1; }
    fi
    if [[ "$expected_success" == 0 ]]; then
      grep -Fq 'Node.js' "$scratch/node-error"
      if grep -Fq private-fixture-details "$scratch/node-error"; then echo 'Node probe details leaked.' >&2; exit 1; fi
    fi
    printf 'PASS: Bash Node prerequisite %s\n' "$node_case"
  )
done

(
  install_fixture "$scratch/shadowed-node" v24.2.0
  export PATH="$scratch/shadowed-node:$system_bin"
  node() { printf '%s\n' v20.19.0; }
  if byok_require_node > "$scratch/function-output" 2> "$scratch/function-error"; then
    echo 'An unsupported Node function was incorrectly replaced through PATH.' >&2; exit 1
  fi
  grep -Fq 'changing PATH cannot replace that command' "$scratch/function-error"
)
printf '%s\n' 'PASS: Bash does not claim PATH can replace an unsupported shell-defined Node command'

for npm_case in configured-prefix failed relative empty multiline; do
  (
    bin="$scratch/npm-$npm_case"
    prefix="$scratch/npm-$npm_case user's prefix"
    install_fixture "$bin"
    rm -f "$bin/copilot"
    cp "$scratch/npm" "$bin/npm"
    install_fixture "$prefix/bin"
    export MOCK_NPM_PREFIX="$prefix" MOCK_NPM_FAILURE=0
    expected_success=0
    case "$npm_case" in
      configured-prefix) expected_success=1 ;;
      failed) export MOCK_NPM_FAILURE=1 ;;
      relative) export MOCK_NPM_PREFIX=relative-prefix ;;
      empty) export MOCK_NPM_PREFIX='' ;;
      multiline) export MOCK_NPM_PREFIX="$prefix"$'\nother-directory' ;;
    esac
    export PATH="$bin:$system_bin"
    succeeded=0
    if byok_resolve_copilot > "$scratch/npm-output" 2> "$scratch/npm-error"; then succeeded=1; fi
    [[ "$succeeded" == "$expected_success" && ! -s "$scratch/npm-output" ]] || {
      printf 'npm prefix discovery failed: %s\n' "$npm_case" >&2; exit 1
    }
    if [[ "$expected_success" == 1 ]]; then
      [[ "$(command -v copilot)" == "$prefix/bin/copilot" ]] || { echo 'Configured npm Copilot was not found.' >&2; exit 1; }
    else
      [[ -s "$scratch/npm-error" ]]
      if grep -Fq private-fixture-details "$scratch/npm-error"; then echo 'npm probe details leaked.' >&2; exit 1; fi
    fi
    printf 'PASS: Bash npm discovery %s\n' "$npm_case"
  )
done

(
  export PATH="$system_bin"
  if byok_resolve_copilot > "$scratch/missing-output" 2> "$scratch/missing-error"; then
    echo 'Missing Copilot was accepted.' >&2; exit 1
  fi
  grep -Fq 'Copilot CLI was not found' "$scratch/missing-error"
)
printf '%s\n' 'PASS: Bash missing Copilot fails with explicit installation guidance'

(
  export HOME="$scratch/default-launch home" HOMEBREW_PREFIX="$scratch/default-launch brew"
  export PERSIST_ENVIRONMENT=0 AUTH_MODE=subscriptionKey REFRESH_TOKEN=0 APIM_SUBSCRIPTION_KEY=fixture-key
  unset TEST START_COPILOT PRINT_ONLY COPILOT_PROVIDER_HEADERS BYOK_ENROLL BYOK_LOGIN
  export COPILOT_PROVIDER_API_KEY_COMMAND=stale COPILOT_PROVIDER_BEARER_TOKEN=stale
  mkdir -p "$HOME"
  export MOCK_EXPECTED_HOME="$(cd "$HOME" && pwd -P)"
  install_fixture "$HOMEBREW_PREFIX/bin"
  : > "$scratch/smoke-requests"
  export PATH="$system_bin"
  bash "$wrapper" https://gateway.example.test > "$scratch/default-launch-output" 2>&1
  [[ "$(< "$scratch/copilot-invocation")" == "$HOMEBREW_PREFIX/bin/copilot" && ! -s "$scratch/smoke-requests" ]] || {
    echo 'Default launch did not start the preinstalled Copilot without a smoke test.' >&2; exit 1
  }
)
printf '%s\n' 'PASS: Bash default launch discovers preinstalled tools and starts Copilot with the full provider environment'

(
  export HOME="$scratch/helper home" HOMEBREW_PREFIX="$scratch/helper brew"
  install_fixture "$HOMEBREW_PREFIX/bin"
  rm -f "$HOMEBREW_PREFIX/bin/copilot"
  export PATH="$system_bin"
  output="$(bash "$okta_helper" --config "$scratch/client.json")"
  [[ "$output" == fixture.okta.signature &&
     "$(< "$scratch/node-invocation")" == "$HOMEBREW_PREFIX/bin/node" ]] || {
    echo 'The standalone Okta helper did not discover Node or preserve token-only output.' >&2; exit 1
  }
)
printf '%s\n' 'PASS: Bash standalone Okta helper rediscovers Node without Copilot, npm or shell profiles'

(
  export HOME="$scratch/smoke home" TEST=1 AUTH_MODE=subscriptionKey REFRESH_TOKEN=0 APIM_SUBSCRIPTION_KEY=fixture-key
  unset COPILOT_PROVIDER_HEADERS BYOK_ENROLL BYOK_LOGIN
  : > "$scratch/smoke-requests"
  export PATH="$system_bin"
  bash "$wrapper" https://gateway.example.test > "$scratch/smoke-output" 2>&1
  [[ "$(< "$scratch/smoke-requests")" == request && ! -e "$HOME/.config/copilot-byok/environment.sh" ]] || {
    echo 'Explicit smoke test required CLI tools or persisted settings.' >&2; exit 1
  }
)
printf '%s\n' 'PASS: Bash TEST=1 remains an explicit smoke test without Node or Copilot'

(
  unset BASH_VERSION
  if source "$wrapper" https://gateway.example.test > "$scratch/shell-output" 2> "$scratch/shell-error"; then
    echo 'The launcher accepted a shell without Bash support.' >&2; exit 1
  fi
  grep -Fq 'Sourcing is supported only in Bash, not zsh.' "$scratch/shell-error"
)
printf '%s\n' 'PASS: Bash-only starter gives explicit invocation guidance outside Bash'
