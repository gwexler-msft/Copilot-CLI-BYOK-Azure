#!/usr/bin/env bash
set -euo pipefail

test_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
script_directory="$(cd "${1:-$test_directory/..}" && pwd -P)"
configured="${2:-}"
source "$script_directory/resolve-copilot-tools.sh"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
original_path="$PATH"
export NODE_OPTIONS=--no-warnings NODE_USE_SYSTEM_CA=0 NODE_TLS_REJECT_UNAUTHORIZED=1
export NODE_EXTRA_CA_CERTS=/approved/fixture-ca.pem
unset BYOK_ENROLL BYOK_LOGIN BYOK_INSTALL_DEPS COPILOT_PROVIDER_HEADERS

node() {
  if [[ "$#" == 1 && "$1" == --version ]]; then
    printf 'v%s\n' "${MOCK_NODE_VERSION:-24.22.1}"
  elif [[ "$#" == 3 && "$1" == --input-type=module && "$2" == -e && "$3" == *loadKeyring* ]]; then
    [[ "$(pwd -P)" == "$MOCK_OKTA_DIRECTORY" ]] || return 98
    printf '%s\n' probe >> "$MOCK_STATE/operations"
    if [[ ! -f "$MOCK_STATE/native-ready" ]]; then
      printf '%s\n' private-native-loader-details >&2
      return 1
    fi
  elif [[ "$#" == 2 && "$1" == -e && "$2" == *allowedNodeEnvironmentFlags* && "$2" == *--use-system-ca* ]]; then
    printf '%s\n' ca-check >> "$MOCK_STATE/operations"
    [[ "${MOCK_SYSTEM_CA_SUPPORTED:-1}" == 1 ]]
  elif [[ ( "$#" == 3 || "$#" == 4 ) && "$1" == */okta/token.mjs && "$2" == --config ]]; then
    case "${4:-}" in
      --enrollment-status)
        printf '%s\n' status >> "$MOCK_STATE/operations"
        if [[ -f "$MOCK_STATE/enrolled" ]]; then printf 'enrolled\n'; else printf 'required\n'; fi
        ;;
      --enroll)
        printf '%s\n' enroll >> "$MOCK_STATE/operations"
        : > "$MOCK_STATE/enrolled"
        ;;
      '')
        printf '%s\n' acquire >> "$MOCK_STATE/operations"
        printf '%s\n' fixture.okta.signature
        ;;
      *) return 97 ;;
    esac
  else
    printf '%s\n' 'Unexpected mock Node invocation.' >&2
    return 96
  fi
}
npm() {
  [[ "$*" == 'ci --include=optional --ignore-scripts --no-fund' &&
     "$(pwd -P)" == "$MOCK_OKTA_DIRECTORY" &&
     "$NODE_USE_SYSTEM_CA" == 1 && "$NODE_OPTIONS" == "$MOCK_INSTALL_NODE_OPTIONS" &&
     "$NODE_EXTRA_CA_CERTS" == /approved/fixture-ca.pem && "$NODE_TLS_REJECT_UNAUTHORIZED" == 1 ]] || return 95
  printf '%s\n' install >> "$MOCK_STATE/operations"
  if [[ "${MOCK_INSTALL_FAILURE:-0}" == 1 ]]; then
    printf '%s\n' 'npm fixture installation failure' >&2
    return 17
  fi
  if [[ "${MOCK_POST_INSTALL_FAILURE:-0}" != 1 ]]; then : > "$MOCK_STATE/native-ready"; fi
}
copilot() {
  [[ "$COPILOT_OFFLINE" == true && "$COPILOT_AUTO_UPDATE" == false ]] || return 94
  if [[ "$*" == 'help providers' ]]; then
    printf '%s\n' COPILOT_PROVIDER_API_KEY_COMMAND
  elif [[ "$#" == 0 ]]; then
    if [[ "$AUTH_MODE" == okta ]]; then
      [[ -n "$COPILOT_PROVIDER_API_KEY_COMMAND" && -z "${COPILOT_PROVIDER_API_KEY:-}" &&
         -z "${COPILOT_PROVIDER_BEARER_TOKEN:-}" ]] || return 93
    fi
    printf '%s\n' launch >> "$MOCK_STATE/operations"
  else
    return 92
  fi
}
export -f node npm copilot

prepare_fixture() {
  export MOCK_STATE="$scratch/$1"
  mkdir -p "$MOCK_STATE/package user's copy/okta" "$MOCK_STATE/home" "$MOCK_STATE/working" "$MOCK_STATE/empty-tools"
  export MOCK_OKTA_DIRECTORY="$(cd "$MOCK_STATE/package user's copy/okta" && pwd -P)"
  : > "$MOCK_STATE/operations"
  for file in package.json package-lock.json token.mjs; do
    cp "$script_directory/okta/$file" "$MOCK_OKTA_DIRECTORY/$file"
  done
  printf '%s\n' '{"subject":""}' > "$MOCK_OKTA_DIRECTORY/client.local.json"
  printf '%s\n' encrypted-fixture > "$MOCK_STATE/session.enc"
  export MOCK_NODE_VERSION=24.22.1 MOCK_SYSTEM_CA_SUPPORTED=1 MOCK_INSTALL_FAILURE=0 MOCK_POST_INSTALL_FAILURE=0
  export MOCK_INSTALL_NODE_OPTIONS='--no-warnings --use-system-ca'
}

for dependency_case in healthy healthy-no-npm repair reuse-repair unset-options flag-supported-node healthy-older-node older-system-ca unsupported-node disabled missing-npm missing-lockfile missing-helper install-failure verification-failure linux windows; do
  (
    prepare_fixture "$dependency_case"
    OSTYPE=darwin-test
    install=1 expected_success=1 expected_operations=probe expected_error=''
    case "$dependency_case" in
      healthy) : > "$MOCK_STATE/native-ready" ;;
      healthy-no-npm) : > "$MOCK_STATE/native-ready"; unset -f npm; export PATH="$MOCK_STATE/empty-tools" ;;
      repair) expected_operations=$'probe\nca-check\ninstall\nprobe' ;;
      reuse-repair) expected_operations=$'probe\nca-check\ninstall\nprobe\nprobe' ;;
      unset-options) unset NODE_OPTIONS NODE_USE_SYSTEM_CA; export MOCK_INSTALL_NODE_OPTIONS=--use-system-ca; expected_operations=$'probe\nca-check\ninstall\nprobe' ;;
      flag-supported-node) export MOCK_NODE_VERSION=22.15.0; expected_operations=$'probe\nca-check\ninstall\nprobe' ;;
      healthy-older-node) export MOCK_NODE_VERSION=22.14.0 MOCK_SYSTEM_CA_SUPPORTED=0; : > "$MOCK_STATE/native-ready" ;;
      older-system-ca) export MOCK_NODE_VERSION=22.14.0 MOCK_SYSTEM_CA_SUPPORTED=0; expected_success=0 expected_operations=$'probe\nca-check' expected_error='--use-system-ca support' ;;
      unsupported-node) export MOCK_NODE_VERSION=20.19.0; expected_success=0 expected_operations='' expected_error='Node.js 22+' ;;
      disabled) install=0 expected_success=0 expected_error='automatic installation is disabled' ;;
      missing-npm) unset -f npm; export PATH="$MOCK_STATE/empty-tools"; expected_success=0 expected_error='npm is required' ;;
      missing-lockfile) rm -- "$MOCK_OKTA_DIRECTORY/package-lock.json"; expected_success=0 expected_operations='' expected_error='readable package-lock.json' ;;
      missing-helper) rm -- "$MOCK_OKTA_DIRECTORY/token.mjs"; expected_success=0 expected_operations='' expected_error='readable token.mjs' ;;
      install-failure) export MOCK_INSTALL_FAILURE=1; expected_success=0 expected_operations=$'probe\nca-check\ninstall' expected_error='dependency installation failed' ;;
      verification-failure) export MOCK_POST_INSTALL_FAILURE=1; expected_success=0 expected_operations=$'probe\nca-check\ninstall\nprobe' expected_error='verification still failed' ;;
      linux) OSTYPE=linux-gnu; expected_operations='' ;;
      windows) OSTYPE=msys; expected_operations='' ;;
    esac
    previous_directory="$(pwd -P)"
    previous_options="${NODE_OPTIONS+x}:${NODE_OPTIONS-}"
    previous_system_ca="${NODE_USE_SYSTEM_CA+x}:${NODE_USE_SYSTEM_CA-}"
    succeeded=0
    if byok_prepare_macos_okta "$MOCK_OKTA_DIRECTORY" "$install" > "$MOCK_STATE/output" 2> "$MOCK_STATE/error"; then succeeded=1; fi
    if [[ "$dependency_case" == reuse-repair && "$succeeded" == 1 ]]; then
      byok_prepare_macos_okta "$MOCK_OKTA_DIRECTORY" "$install" >> "$MOCK_STATE/output" 2>> "$MOCK_STATE/error"
    fi
    export PATH="$original_path"
    [[ "$succeeded" == "$expected_success" && "$(< "$MOCK_STATE/operations")" == "$expected_operations" &&
       "$(pwd -P)" == "$previous_directory" && ! -s "$MOCK_STATE/output" &&
       "${NODE_OPTIONS+x}:${NODE_OPTIONS-}" == "$previous_options" &&
       "${NODE_USE_SYSTEM_CA+x}:${NODE_USE_SYSTEM_CA-}" == "$previous_system_ca" &&
       "$NODE_EXTRA_CA_CERTS" == /approved/fixture-ca.pem && "$NODE_TLS_REJECT_UNAUTHORIZED" == 1 &&
       "$(< "$MOCK_OKTA_DIRECTORY/client.local.json")" == '{"subject":""}' &&
       "$(< "$MOCK_STATE/session.enc")" == encrypted-fixture ]] || {
      printf 'macOS dependency case failed: %s\n' "$dependency_case" >&2; exit 1
    }
    if [[ -n "$expected_error" ]]; then grep -Fq -- "$expected_error" "$MOCK_STATE/error"; fi
    if grep -Fq private-native-loader-details "$MOCK_STATE/error"; then echo 'Raw loader details leaked.' >&2; exit 1; fi
    if [[ -f "$MOCK_OKTA_DIRECTORY/package-lock.json" ]]; then cmp "$script_directory/okta/package-lock.json" "$MOCK_OKTA_DIRECTORY/package-lock.json"; fi
    printf 'PASS: macOS dependency preparation %s\n' "$dependency_case"
  )
done

for startup_case in healthy repair install-failure verification-failure disabled invalid-flag linux other-auth token-helper; do
  (
    prepare_fixture "startup-$startup_case"
    package="${MOCK_OKTA_DIRECTORY%/okta}"
    cp "$script_directory/copilot-cli-byok.sh" "$script_directory/get-okta-token.sh" "$script_directory/resolve-copilot-tools.sh" "$package/"
    export HOME="$MOCK_STATE/home" AUTH_MODE=okta REFRESH_TOKEN=1 OKTA_CONFIG_FILE="$MOCK_OKTA_DIRECTORY/client.local.json"
    export PERSIST_ENVIRONMENT=0 START_COPILOT=1 PRINT_ONLY=0 TEST=0
    unset BYOK_INSTALL_DEPS BYOK_ENROLL BYOK_LOGIN APIM_SUBSCRIPTION_KEY COPILOT_PROVIDER_API_KEY_COMMAND
    OSTYPE=darwin-test
    expected_success=1 expected_operations=$'probe\nstatus\nacquire\nlaunch'
    : > "$MOCK_STATE/enrolled"
    case "$startup_case" in
      healthy) : > "$MOCK_STATE/native-ready" ;;
      repair) rm -- "$MOCK_STATE/enrolled"; expected_operations=$'probe\nca-check\ninstall\nprobe\nstatus\nenroll\nacquire\nlaunch' ;;
      install-failure) export MOCK_INSTALL_FAILURE=1; expected_success=0 expected_operations=$'probe\nca-check\ninstall' ;;
      verification-failure) export MOCK_POST_INSTALL_FAILURE=1; expected_success=0 expected_operations=$'probe\nca-check\ninstall\nprobe' ;;
      disabled) export BYOK_INSTALL_DEPS=0; expected_success=0 expected_operations=probe ;;
      invalid-flag) export BYOK_INSTALL_DEPS=maybe; expected_success=0 expected_operations='' ;;
      linux) OSTYPE=linux-gnu; expected_operations=$'status\nacquire\nlaunch' ;;
      other-auth) export AUTH_MODE=subscriptionKey REFRESH_TOKEN=0 APIM_SUBSCRIPTION_KEY=fixture-key; expected_operations=launch ;;
      token-helper) expected_operations=acquire ;;
    esac
    args=(https://gateway.example.test)
    if [[ "$configured" == --configured-defaults && "$startup_case" != other-auth ]]; then
      unset AUTH_MODE REFRESH_TOKEN OKTA_CONFIG_FILE
      args=()
    fi
    cd -- "$MOCK_STATE/working"
    succeeded=0
    if [[ "$startup_case" == token-helper ]]; then
      if bash "$package/get-okta-token.sh" --config "$MOCK_OKTA_DIRECTORY/client.local.json" > "$MOCK_STATE/output" 2> "$MOCK_STATE/error"; then succeeded=1; fi
      [[ "$(< "$MOCK_STATE/output")" == fixture.okta.signature ]] || { echo 'Token-only output changed.' >&2; exit 1; }
    else
      # source without arguments otherwise inherits this test script's package arguments.
      set --
      if source "$package/copilot-cli-byok.sh" "${args[@]}" > "$MOCK_STATE/output" 2> "$MOCK_STATE/error"; then succeeded=1; fi
      if grep -Fq fixture.okta.signature "$MOCK_STATE/output"; then echo 'Starter leaked a token.' >&2; exit 1; fi
    fi
    [[ "$succeeded" == "$expected_success" && "$(< "$MOCK_STATE/operations")" == "$expected_operations" &&
       "$NODE_OPTIONS" == --no-warnings && "$NODE_USE_SYSTEM_CA" == 0 ]] || {
      printf 'macOS starter integration failed: %s (success %s, expected %s)\n' "$startup_case" "$succeeded" "$expected_success" >&2
      printf 'Expected operations: %q\nActual operations: %q\n' "$expected_operations" "$(< "$MOCK_STATE/operations")" >&2
      cat "$MOCK_STATE/error" >&2
      exit 1
    }
    cmp "$script_directory/okta/package-lock.json" "$MOCK_OKTA_DIRECTORY/package-lock.json"
    [[ "$(< "$MOCK_OKTA_DIRECTORY/client.local.json")" == '{"subject":""}' &&
       "$(< "$MOCK_STATE/session.enc")" == encrypted-fixture ]] || { echo 'User settings or cache changed.' >&2; exit 1; }
    printf 'PASS: macOS starter dependency integration %s\n' "$startup_case"
  )
done
