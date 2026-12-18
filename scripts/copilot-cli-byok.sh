#!/usr/bin/env bash
# Configure and start `copilot` (GitHub Copilot CLI) against the private APIM,
# or run a one-shot smoke test of the gateway.
#
# Three auth modes, each requiring matching gateway admission:
#   - subscriptionKey (DEFAULT): present a long-lived per-developer APIM subscription key.
#       No token mint, no expiry. Set it via APIM_SUBSCRIPTION_KEY.
#   - jwt: mint a short-lived (~1h) Entra JWT. Opt in with AUTH_MODE=jwt and pass <appId>.
#       Requires Azure CLI and jq. Add REFRESH_TOKEN=1 for per-request token acquisition.
#       Standard APIM hostnames infer the cloud; custom domains use BYOK_AZURE_CLOUD.
#       First sign-in prompts for approval and BYOK_TENANT_ID if missing. BYOK_LOGIN=1
#       explicitly starts login; BYOK_USE_DEVICE_CODE=1 supports a remote client session.
#   - okta: AUTH_MODE=okta and OKTA_CONFIG_FILE=<local nonsecret settings>. Reuses a renewable
#       cache or starts browser sign-in automatically. An empty subject enrolls the user first.
#       BYOK_LOGIN=1 forces pinned reauthentication; BYOK_ENROLL=1 explicitly changes the user pin.
#
#   Configure and start (default, subscription key):
#       APIM_SUBSCRIPTION_KEY=<key> bash ./copilot-cli-byok.sh <apimBaseUrl> [model]
#   Smoke test (explicit opt-in):
#       TEST=1 APIM_SUBSCRIPTION_KEY=<key> [APIM_PRIVATE_IP=10.0.1.4] ./copilot-cli-byok.sh <apimBaseUrl> [model]
#   Configure and start (jwt, opt-in):
#       AUTH_MODE=jwt bash ./copilot-cli-byok.sh <apimBaseUrl> [model] <appId>
#
# Notes:
#   - On macOS, Okta setup repairs missing/unloadable locked helper dependencies using npm
#     and system CA trust. BYOK_INSTALL_DEPS=0 disables this; healthy packages skip installation.
#     Provision Node/npm, Copilot and all other prerequisites through approved tools.
#   - Existing Homebrew, npm and user-managed runtime directories are discovered without
#     sourcing shell profiles. Keep resolve-copilot-tools.sh beside this launcher and the helper.
#   - Run with bash from macOS's default zsh shell. Only Bash users should source this file
#     to also keep the configured environment in their current shell.
#   - The credential uses the Azure provider's api-key header. APIM strips it before the backend.
#   - <apimBaseUrl> may omit the /openai suffix - it is appended automatically (so
#     https://apim-...azure-api.us and https://apim-...azure-api.us/openai are equivalent).
#   - <model> defaults to 'gpt-5.6-sol'; pass 'auto' to opt into gateway tier routing.
#   - WIRE_API selects 'responses' (default) or 'completions'. GPT-5.6 agent tool calls require
#     Responses; set WIRE_API=completions only for a legacy chat-completions backend.
#   - jwt mode: <appId> is the app (client) ID GUID of the BYOK gateway app (output of setup-entra).
#     With v2 access tokens the JWT 'aud' is this GUID, NOT the api:// URI. We mint with
#     `--scope "<appId>/.default"`, which also dodges az's per-resource token cache. Token TTL ~1h.
#   - APIM_PRIVATE_IP (optional, smoke test only) makes curl use --resolve so you need no
#     hosts entry or private DNS zone.
#   - MAX_PROMPT_TOKENS / MAX_OUTPUT_TOKENS (optional) override exported token limits.
#     GPT-5.1, GPT-5.6 and non-catalog models default to a 272000 input budget.
#     Non-catalog models like 'auto' also default to 32768 output tokens.
#   - START_COPILOT=0 disables automatic startup; PRINT_ONLY=1 also suppresses startup.
#     Automatic startup changes to $HOME; setup-only and print-only runs keep their directory.
#   - VSCODE_CHAT=1 installs the approved ACP VSIX/companion and starts the configured CLI for
#     native VS Code Chat. It requires renewable JWT/Okta mode and PowerShell 7.
#   - TEST defaults to 0. Only TEST=1 selects the gateway smoke test; unset TEST or use TEST=0
#     if a previous shell command exported test mode.
#   - PERSIST_ENVIRONMENT=0 disables persistence. Otherwise managed exports are stored with
#     user-only permissions under ${XDG_CONFIG_HOME:-$HOME/.config}/copilot-byok/environment.sh,
#     loaded by ~/.bashrc and the active Bash login profile. Static credentials are unencrypted.
#   - COPILOT_OFFLINE=true disables GitHub services, not required gateway/identity HTTPS access.
#   - COPILOT_AUTO_UPDATE=false explicitly disables automatic CLI updates and is persisted
#     with the other managed exports.
if [ -z "${BASH_VERSION:-}" ]; then
  printf '%s\n' 'Run this launcher with bash ./copilot-cli-byok.sh <apimBaseUrl> [model] [appId]. Sourcing is supported only in Bash, not zsh.' >&2
  return 1 2>/dev/null || exit 1
fi
set +x
set -euo pipefail

APIM_BASE_URL="${1:?Usage: bash ./copilot-cli-byok.sh <apimBaseUrl> [model] [appId]}"
MODEL="${2:-gpt-5.6-sol}"
APP_ID="${3:-}"
AUTH_MODE="${AUTH_MODE:-subscriptionKey}"
REFRESH_TOKEN="${REFRESH_TOKEN:-0}"
WIRE_API="${WIRE_API:-responses}"
START_COPILOT="${START_COPILOT:-1}"
PERSIST_ENVIRONMENT="${PERSIST_ENVIRONMENT:-1}"
PRINT_ONLY="${PRINT_ONLY:-0}"
TEST="${TEST:-0}"
VSCODE_CHAT="${VSCODE_CHAT:-0}"
BYOK_LOGIN="${BYOK_LOGIN:-0}"
BYOK_ENROLL="${BYOK_ENROLL:-0}"
BYOK_INSTALL_DEPS="${BYOK_INSTALL_DEPS:-1}"
if [[ "$AUTH_MODE" == okta ]]; then REFRESH_TOKEN=1; fi
[[ "$VSCODE_CHAT" == 0 || "$VSCODE_CHAT" == 1 ]] || {
  echo 'VSCODE_CHAT must be 0 or 1.' >&2
  return 1 2>/dev/null || exit 1
}
if [[ "$VSCODE_CHAT" == 1 ]]; then
  [[ "$TEST" != 1 && "$PRINT_ONLY" != 1 && "$START_COPILOT" == 1 ]] || {
    echo 'VSCODE_CHAT=1 cannot be combined with TEST=1, PRINT_ONLY=1 or START_COPILOT=0.' >&2
    return 1 2>/dev/null || exit 1
  }
  command -v pwsh >/dev/null 2>&1 || {
    echo 'VSCODE_CHAT=1 requires PowerShell 7 (pwsh).' >&2
    return 1 2>/dev/null || exit 1
  }
fi
if [[ "$VSCODE_CHAT" == 1 && "$REFRESH_TOKEN" != 1 ]]; then
  echo 'VSCODE_CHAT=1 requires REFRESH_TOKEN=1 with AUTH_MODE=jwt or AUTH_MODE=okta.' >&2
  return 1 2>/dev/null || exit 1
fi
BASE_URL="${APIM_BASE_URL%/}"
for BYOK_FLAG in START_COPILOT PERSIST_ENVIRONMENT PRINT_ONLY TEST VSCODE_CHAT BYOK_LOGIN BYOK_ENROLL BYOK_INSTALL_DEPS; do
  [[ "${!BYOK_FLAG}" == 0 || "${!BYOK_FLAG}" == 1 ]] || {
    printf '%s must be 0 or 1.\n' "$BYOK_FLAG" >&2
    return 1 2>/dev/null || exit 1
  }
done
unset BYOK_FLAG
if [[ "$BYOK_ENROLL" == 1 && ( "$AUTH_MODE" != okta || "$BYOK_LOGIN" == 1 ) ]]; then
  echo 'BYOK_ENROLL=1 requires AUTH_MODE=okta and cannot be combined with BYOK_LOGIN=1.' >&2
  return 1 2>/dev/null || exit 1
fi
[[ "$REFRESH_TOKEN" == 0 || "$REFRESH_TOKEN" == 1 ]] || { echo 'REFRESH_TOKEN must be 0 or 1.' >&2; return 1 2>/dev/null || exit 1; }
if [[ "$REFRESH_TOKEN" == 1 && ( ( "$AUTH_MODE" != jwt && "$AUTH_MODE" != okta ) || "$TEST" == 1 ) ]]; then
  echo 'REFRESH_TOKEN=1 requires AUTH_MODE=jwt or okta and cannot be combined with TEST=1.' >&2
  return 1 2>/dev/null || exit 1
fi
if printf '%s\n' "${COPILOT_PROVIDER_HEADERS:-}" | sed 's/\\n/\n/g' | grep -Eiq '^[[:space:]]*(Authorization|api-key|x-api-key|Ocp-Apim-Subscription-Key)[[:space:]]*:'; then
  echo 'Remove credential headers from COPILOT_PROVIDER_HEADERS before configuring BYOK; use one credential source.' >&2
  return 1 2>/dev/null || exit 1
fi
[[ "$WIRE_API" == "responses" || "$WIRE_API" == "completions" ]] || {
  echo "Unknown WIRE_API='$WIRE_API' (expected 'responses' or 'completions')." >&2; exit 1;
}
# Normalize: the inference routes live under /openai (the default route, and the only path the CLI's
# azure provider actually keeps). Only append /openai when the caller passed a bare host.
if [[ ! "$BASE_URL" =~ /openai$ ]]; then BASE_URL="${BASE_URL}/openai"; fi

if [[ "$TEST" == 0 ]]; then
  BYOK_TOOL_HELPER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/resolve-copilot-tools.sh"
  if ! source "$BYOK_TOOL_HELPER" || ! byok_initialize_tool_path || ! byok_resolve_copilot; then
    unset BYOK_TOOL_HELPER
    return 1 2>/dev/null || exit 1
  fi
  unset BYOK_TOOL_HELPER
  export COPILOT_OFFLINE=true
  export COPILOT_AUTO_UPDATE=false
fi
byok_quote_argument() {
  local quote="'" escaped="'\\''"
  printf "'%s'" "${1//$quote/$escaped}"
}

# Resolve the credential that will ride in the api-key header, per auth mode.
if [[ "$AUTH_MODE" == "subscriptionKey" ]]; then
  CREDENTIAL="${APIM_SUBSCRIPTION_KEY:-}"
  [[ -n "$CREDENTIAL" ]] || { echo "subscriptionKey mode: set APIM_SUBSCRIPTION_KEY (your per-developer APIM subscription key)." >&2; exit 1; }
  CRED_KIND='APIM subscription key'
elif [[ "$AUTH_MODE" == okta ]]; then
  [[ "$BASE_URL" == https://* && -n "${OKTA_CONFIG_FILE:-}" ]] || { echo 'Okta mode requires HTTPS and OKTA_CONFIG_FILE.' >&2; return 1 2>/dev/null || exit 1; }
  command -v copilot >/dev/null 2>&1 || { echo 'Copilot CLI is required for credential-command mode.' >&2; return 1 2>/dev/null || exit 1; }
  PROVIDER_HELP="$(copilot help providers 2>/dev/null)" || { echo 'Could not read CLI provider capabilities.' >&2; return 1 2>/dev/null || exit 1; }
  [[ "$PROVIDER_HELP" == *COPILOT_PROVIDER_API_KEY_COMMAND* ]] || { echo 'Update Copilot CLI before enabling Okta credential-command mode.' >&2; return 1 2>/dev/null || exit 1; }
  OKTA_CONFIG_PATH="$(cd "$(dirname "$OKTA_CONFIG_FILE")" && pwd -P)/$(basename "$OKTA_CONFIG_FILE")"
  TOKEN_HELPER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/get-okta-token.sh"
  if ! byok_prepare_macos_okta "${TOKEN_HELPER%/*}/okta" "$BYOK_INSTALL_DEPS"; then
    unset -f byok_add_tool_directory byok_initialize_tool_path byok_node_major_version byok_require_node byok_prepare_macos_okta byok_resolve_copilot
    return 1 2>/dev/null || exit 1
  fi
  if ! OKTA_ENROLLMENT_STATUS="$(bash "$TOKEN_HELPER" --config "$OKTA_CONFIG_PATH" --enrollment-status)"; then
    echo 'Could not read Okta enrollment status. Check the client settings and deploy the updated helper files together with the starter.' >&2
    return 1 2>/dev/null || exit 1
  fi
  if [[ "$OKTA_ENROLLMENT_STATUS" != required && "$OKTA_ENROLLMENT_STATUS" != enrolled ]]; then
    echo 'The Okta helper returned an invalid enrollment status; update the helper and starter together.' >&2
    return 1 2>/dev/null || exit 1
  fi
  OKTA_SETUP_OPERATION=''
  OKTA_SETUP_KIND=''
  if [[ "$BYOK_ENROLL" == 1 || "$OKTA_ENROLLMENT_STATUS" == required ]]; then
    OKTA_SETUP_OPERATION=--enroll
    OKTA_SETUP_KIND=enrollment
    echo 'Starting Okta user enrollment...'
  elif [[ "$BYOK_LOGIN" == 1 ]] || ! bash "$TOKEN_HELPER" --config "$OKTA_CONFIG_PATH" >/dev/null 2>&1; then
    OKTA_SETUP_OPERATION=--login
    OKTA_SETUP_KIND=sign-in
    echo 'Starting Okta browser sign-in...'
  fi
  if [[ -n "$OKTA_SETUP_OPERATION" ]]; then
    if ! bash "$TOKEN_HELPER" --config "$OKTA_CONFIG_PATH" "$OKTA_SETUP_OPERATION" >/dev/null; then
      printf 'Okta %s did not complete. Verify Node/helper dependencies, client settings, browser access, local file permissions and the OS keystore.\n' "$OKTA_SETUP_KIND" >&2
      return 1 2>/dev/null || exit 1
    fi
    if ! bash "$TOKEN_HELPER" --config "$OKTA_CONFIG_PATH" >/dev/null 2>&1; then
      printf 'Okta %s completed but no usable renewable credential was cached.\n' "$OKTA_SETUP_KIND" >&2
      return 1 2>/dev/null || exit 1
    fi
  fi
  unset OKTA_ENROLLMENT_STATUS OKTA_SETUP_OPERATION OKTA_SETUP_KIND
  CREDENTIAL_COMMAND="bash $(byok_quote_argument "$TOKEN_HELPER") --config $(byok_quote_argument "$OKTA_CONFIG_PATH")"
  CRED_KIND='Okta JWT (OS-protected renewable user grant)'
elif [[ "$AUTH_MODE" == "jwt" ]]; then
  [[ -n "$APP_ID" ]] || { echo "jwt mode: pass <appId> (the BYOK gateway app/client ID GUID) as the 3rd argument." >&2; exit 1; }
  command -v az >/dev/null 2>&1 || { echo 'JWT mode requires Azure CLI (az) installed separately. The launcher can guide sign-in after installation.' >&2; return 1 2>/dev/null || exit 1; }
  command -v jq >/dev/null 2>&1 || { echo 'JWT setup requires jq.' >&2; return 1 2>/dev/null || exit 1; }
  byok_resolve_azure_cloud() {
    local url="$1" selected="$2" interactive="$3" hostname inferred=''
    local pattern='^[hH][tT][tT][pP][sS]://([A-Za-z0-9][A-Za-z0-9.-]*)(:[0-9]+)?(/[^?#[:space:]]*)?$'
    [[ "$url" =~ $pattern ]] || { echo 'JWT mode requires an HTTPS gateway URL without user information, query parameters or fragments.' >&2; return 1; }
    hostname="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')" || return 1
    hostname="${hostname%.}"
    case "$hostname" in
      *.azure-api.us) inferred=AzureUSGovernment ;;
      *.azure-api.net) inferred=AzureCloud ;;
    esac
    [[ -z "$selected" || -z "$inferred" || "$selected" == "$inferred" ]] || { echo 'The requested cloud conflicts with the APIM hostname.' >&2; return 1; }
    selected="${selected:-$inferred}"
    if [[ -z "$selected" && "$interactive" == 1 ]]; then
      read -r -p 'Custom gateway domain: enter AzureCloud or AzureUSGovernment: ' selected || return 1
    fi
    [[ "$selected" == AzureCloud || "$selected" == AzureUSGovernment ]] || { echo 'Cannot infer this gateway cloud. Set BYOK_AZURE_CLOUD=AzureCloud or AzureUSGovernment.' >&2; return 1; }
    printf '%s' "$selected"
  }
  byok_valid_azure_account() {
    printf '%s' "$AZURE_CONTEXT" | jq -e --arg cloud "$TOKEN_CLOUD" --arg tenant "$1" '
      type == "object" and .environmentName == $cloud and .user.type == "user" and
      (.user.name | type == "string" and test("\\S")) and
      (.tenantId | type == "string" and test("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"; "i")) and
      ($tenant == "" or (.tenantId | ascii_downcase) == ($tenant | ascii_downcase))
    ' >/dev/null 2>&1
  }
  byok_initialize_azure_account() {
    local interactive=0 approved="${BYOK_LOGIN:-0}" device="${BYOK_USE_DEVICE_CODE:-0}"
    local tenant="${BYOK_TENANT_ID:-}" cache new_cache=0 current_cloud='' account_name='' answer=''
    local tenant_pattern='^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
    [[ "$approved" == 0 || "$approved" == 1 ]] && [[ "$device" == 0 || "$device" == 1 ]] || { echo 'BYOK_LOGIN and BYOK_USE_DEVICE_CODE must be 0 or 1.' >&2; return 1; }
    [[ -z "$tenant" || "$tenant" =~ $tenant_pattern ]] || { echo 'BYOK_TENANT_ID must be the directory tenant GUID, not AppId or a login URL.' >&2; return 1; }
    if [[ -t 0 && -t 1 ]]; then interactive=1; fi
    TOKEN_CLOUD="$(byok_resolve_azure_cloud "$BASE_URL" "${BYOK_AZURE_CLOUD:-}" "$interactive")" || return 1
    if [[ -n "${AZURE_CONFIG_DIR:-}" ]]; then cache="$AZURE_CONFIG_DIR"
    elif [[ "$TOKEN_CLOUD" == AzureUSGovernment ]]; then cache="$HOME/.azure-byok-government"
    else cache="$HOME/.azure-byok-commercial"; fi
    AZURE_CONTEXT=''
    if [[ -e "$cache" || -L "$cache" ]]; then
      [[ -d "$cache" ]] || { echo 'AZURE_CONFIG_DIR must identify a directory.' >&2; return 1; }
      TOKEN_CONFIG="$(cd "$cache" && pwd -P)" || return 1
      export AZURE_CONFIG_DIR="$TOKEN_CONFIG"
      current_cloud="$(az cloud show --query name --output tsv --only-show-errors 2>/dev/null)" || return 1
      [[ "$current_cloud" == "$TOKEN_CLOUD" ]] || { echo 'The selected Azure CLI cache does not match the gateway cloud. It will not be switched; use a dedicated terminal/cache.' >&2; return 1; }
      if ! AZURE_CONTEXT="$(az account show --output json --only-show-errors 2>/dev/null)"; then AZURE_CONTEXT=''; fi
      if [[ -n "$AZURE_CONTEXT" ]] && ! printf '%s' "$AZURE_CONTEXT" | jq -e . >/dev/null 2>&1; then AZURE_CONTEXT=''; fi
    else new_cache=1; fi
    if [[ -n "$AZURE_CONTEXT" ]]; then
      byok_valid_azure_account "$tenant" || { echo 'The cached account must be one delegated user in the gateway cloud and requested tenant. Use a dedicated user cache.' >&2; return 1; }
      tenant="$(printf '%s' "$AZURE_CONTEXT" | jq -er '.tenantId')" || return 1
      account_name="$(printf '%s' "$AZURE_CONTEXT" | jq -er '.user.name')" || return 1
    fi
    if [[ -z "$AZURE_CONTEXT" || "$approved" == 1 ]]; then
      printf 'Gateway authentication cloud: %s.\n' "$TOKEN_CLOUD"
      if [[ "$approved" != 1 && "$interactive" == 1 ]]; then
        read -r -p "Sign in to $TOKEN_CLOUD for this gateway now? [y/N] " answer || return 1
        case "$answer" in y|Y|yes|YES) approved=1 ;; esac
      fi
      [[ "$approved" == 1 ]] || { echo 'No usable Azure CLI account. Rerun interactively or set BYOK_LOGIN=1 and BYOK_TENANT_ID; AZURE_CONFIG_DIR must be dedicated to the gateway cloud.' >&2; return 1; }
      if [[ -z "$tenant" && "$interactive" == 1 ]]; then read -r -p 'Gateway directory Tenant ID (GUID, not AppId): ' tenant || return 1; fi
      [[ "$tenant" =~ $tenant_pattern && "$tenant" != "$APP_ID" ]] || { echo 'Sign-in requires BYOK_TENANT_ID as the gateway directory GUID; it cannot be inferred from the APIM URL or AppId.' >&2; return 1; }
      if [[ "$new_cache" == 1 ]]; then
        local staging_cache
        staging_cache="$(umask 077 && mktemp -d "$(dirname "$cache")/.byok-cache-setup-XXXXXXXXXX")" || return 1
        export AZURE_CONFIG_DIR="$staging_cache"
        if ! az cloud set --name "$TOKEN_CLOUD" --output none --only-show-errors 2>/dev/null ||
           ! current_cloud="$(az cloud show --query name --output tsv --only-show-errors 2>/dev/null)" ||
           [[ "$current_cloud" != "$TOKEN_CLOUD" ]]; then
          rm -rf -- "$staging_cache"
          echo 'Could not initialize the new cloud-specific cache. No login was attempted; retry setup explicitly.' >&2
          return 1
        fi
        if ! (umask 077 && mkdir -- "$cache"); then
          rm -rf -- "$staging_cache"
          echo 'Could not create the new cloud-specific cache; an existing directory will not be reused implicitly.' >&2
          return 1
        fi
        if ! cp -R -- "$staging_cache/." "$cache"; then
          rm -rf -- "$staging_cache" "$cache"
          echo 'Could not publish the new cache. No login was attempted; retry setup explicitly.' >&2
          return 1
        fi
        rm -rf -- "$staging_cache" || return 1
        TOKEN_CONFIG="$(cd "$cache" && pwd -P)" || return 1
        export AZURE_CONFIG_DIR="$TOKEN_CONFIG"
      fi
      local login_arguments=(login --tenant "$tenant" --scope "$APP_ID/.default" --allow-no-subscriptions --output none)
      if [[ "$device" == 1 ]]; then login_arguments+=(--use-device-code); fi
      az "${login_arguments[@]}" || { echo 'Azure sign-in did not complete. Provider credentials were not changed; retry explicitly.' >&2; return 1; }
      AZURE_CONTEXT="$(az account show --output json --only-show-errors 2>/dev/null)" || { echo 'Could not verify the resulting sign-in.' >&2; return 1; }
      current_cloud="$(az cloud show --query name --output tsv --only-show-errors 2>/dev/null)" || return 1
      [[ "$current_cloud" == "$TOKEN_CLOUD" ]] && byok_valid_azure_account "$tenant" || { echo 'The resulting sign-in does not match the expected cloud, tenant and delegated user.' >&2; return 1; }
      if [[ -n "$account_name" ]] && ! printf '%s' "$AZURE_CONTEXT" | jq -e --arg name "$account_name" '(.user.name | ascii_downcase) == ($name | ascii_downcase)' >/dev/null; then
        echo 'Sign-in changed the expected delegated user. Provider credentials were not changed.' >&2; return 1
      fi
    fi
    TOKEN_TENANT="$(printf '%s' "$AZURE_CONTEXT" | jq -er '.tenantId')" || return 1
    TOKEN_ACCOUNT="$(printf '%s' "$AZURE_CONTEXT" | jq -er '.user.name')" || return 1
  }
  BYOK_PREVIOUS_CACHE="${AZURE_CONFIG_DIR-}"
  BYOK_HAD_CACHE="${AZURE_CONFIG_DIR+x}"
  if ! byok_initialize_azure_account; then
    if [[ "$BYOK_HAD_CACHE" == x ]]; then export AZURE_CONFIG_DIR="$BYOK_PREVIOUS_CACHE"; else unset AZURE_CONFIG_DIR; fi
    unset -f byok_resolve_azure_cloud byok_valid_azure_account byok_initialize_azure_account
    unset BYOK_PREVIOUS_CACHE BYOK_HAD_CACHE
    return 1 2>/dev/null || exit 1
  fi
  unset -f byok_resolve_azure_cloud byok_valid_azure_account byok_initialize_azure_account
  unset BYOK_PREVIOUS_CACHE BYOK_HAD_CACHE
  byok_jwt_access_guidance() {
    if [[ "${#1}" -le 65536 ]] && printf '%s' "$1" | jq -Rse '
      select(test("\\A[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\z"))
      | split(".")[1] | gsub("-"; "+") | gsub("_"; "/") | @base64d | fromjson
      | select(type == "object" and (.roles == null or .roles == [])) | true
    ' >/dev/null 2>&1; then
      printf '%s\n' 'WARNING: The acquired gateway token has no app roles. If group-based JWT tiers are enabled, APIM will deny inference with 403. After a group change, allow propagation and rerun this launcher with BYOK_LOGIN=1 (add BYOK_USE_DEVICE_CODE=1 on a VM). If access is still denied, ask your administrator to verify exactly one mapped gateway tier. This is a local metadata hint, not an authorization check.' >&2
    fi
    return 0
  }
  if [[ "$REFRESH_TOKEN" == 1 ]]; then
    command -v copilot >/dev/null 2>&1 || { echo 'Copilot CLI is required for credential-command mode.' >&2; return 1 2>/dev/null || exit 1; }
    PROVIDER_HELP="$(copilot help providers 2>/dev/null)" || { echo 'Could not read CLI provider capabilities.' >&2; return 1 2>/dev/null || exit 1; }
    [[ "$PROVIDER_HELP" == *COPILOT_PROVIDER_API_KEY_COMMAND* ]] || { echo 'Update Copilot CLI before enabling REFRESH_TOKEN=1.' >&2; return 1 2>/dev/null || exit 1; }
    TOKEN_HELPER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/get-byok-token.sh"
    if ! BYOK_PREFLIGHT_TOKEN="$(bash "$TOKEN_HELPER" "$APP_ID" "$TOKEN_CLOUD" "$TOKEN_TENANT" "$TOKEN_ACCOUNT" "$TOKEN_CONFIG")"; then
      unset BYOK_PREFLIGHT_TOKEN
      unset -f byok_jwt_access_guidance
      return 1 2>/dev/null || exit 1
    fi
    byok_jwt_access_guidance "$BYOK_PREFLIGHT_TOKEN"
    unset BYOK_PREFLIGHT_TOKEN
    CREDENTIAL_COMMAND="bash $(byok_quote_argument "$TOKEN_HELPER") $(byok_quote_argument "$APP_ID") $(byok_quote_argument "$TOKEN_CLOUD") $(byok_quote_argument "$TOKEN_TENANT") $(byok_quote_argument "$TOKEN_ACCOUNT") $(byok_quote_argument "$TOKEN_CONFIG")"
    CRED_KIND='Entra JWT (per-request Azure CLI cache)'
  else
    CREDENTIAL="$(az account get-access-token --scope "${APP_ID}/.default" --query accessToken -o tsv --only-show-errors)" || { echo 'Gateway token acquisition failed.' >&2; exit 1; }
    [[ -n "$CREDENTIAL" ]] || { echo 'Could not acquire the gateway token.' >&2; exit 1; }
    byok_jwt_access_guidance "$CREDENTIAL"
    CRED_KIND='Entra JWT (~1h)'
  fi
  unset -f byok_jwt_access_guidance
else
  echo "Unknown AUTH_MODE='$AUTH_MODE' (expected 'subscriptionKey', 'jwt' or 'okta')." >&2; exit 1
fi
unset -f byok_add_tool_directory byok_initialize_tool_path byok_node_major_version byok_require_node byok_prepare_macos_okta byok_resolve_copilot

if [[ "$TEST" == 1 ]]; then
  if [[ "$WIRE_API" == "responses" ]]; then
    URI="${BASE_URL}/v1/responses"
    BODY="{\"model\":\"${MODEL}\",\"input\":\"say hi in three words\"}"
  else
    URI="${BASE_URL}/v1/chat/completions"
    BODY="{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"say hi in three words\"}]}"
  fi
  RESOLVE_ARGS=()
  if [[ -n "${APIM_PRIVATE_IP:-}" ]]; then
    APIM_HOST="$(printf '%s' "$BASE_URL" | sed -E 's#^https?://([^/]+).*#\1#')"
    RESOLVE_ARGS=(--resolve "${APIM_HOST}:443:${APIM_PRIVATE_IP}")
  fi
  echo "POST $URI  (wireApi=$WIRE_API, authMode=$AUTH_MODE, model=$MODEL, credential=$CRED_KIND, length=${#CREDENTIAL})"
  curl -sk -w '\nhttp=%{http_code}\n' --max-time 40 "${RESOLVE_ARGS[@]}" \
    -X POST "$URI" \
    -H "api-key: $CREDENTIAL" \
    -H "Content-Type: application/json" \
    -d "$BODY"
  exit 0
fi

export COPILOT_PROVIDER_BASE_URL="$BASE_URL"
export COPILOT_PROVIDER_TYPE='azure'
export COPILOT_PROVIDER_WIRE_API="$WIRE_API"
unset COPILOT_PROVIDER_BEARER_TOKEN
if [[ "$REFRESH_TOKEN" == 1 ]]; then
  unset COPILOT_PROVIDER_API_KEY
  export COPILOT_PROVIDER_API_KEY_COMMAND="$CREDENTIAL_COMMAND"
  unset CREDENTIAL
else
  unset COPILOT_PROVIDER_API_KEY_COMMAND
  export COPILOT_PROVIDER_API_KEY="$CREDENTIAL"
fi
export COPILOT_MODEL="$MODEL"

# The CLI sizes its context window from a built-in model catalog. A gateway-routed name like
# 'auto' isn't in that catalog, so the CLI warns and falls back to tiny defaults. Export the
# limits explicitly: honor MAX_PROMPT_TOKENS/MAX_OUTPUT_TOKENS if set. Named GPT-5.1/GPT-5.6
# models and non-catalog models share a 272000 input budget; non-catalog output defaults to 32768.
case " gpt-4.1 gpt-4.1-mini gpt-4o gpt-4o-mini gpt-5.1 gpt-5 gpt-5.6-sol gpt-5.6-terra gpt-5.6-luna o3 o4-mini " in
  *" $MODEL "*) IS_CATALOG_MODEL=1 ;;
  *)           IS_CATALOG_MODEL=0 ;;
esac
if [[ -n "${MAX_PROMPT_TOKENS:-}" ]]; then
  export COPILOT_PROVIDER_MAX_PROMPT_TOKENS="$MAX_PROMPT_TOKENS"
elif [[ "$IS_CATALOG_MODEL" == "0" || "$MODEL" =~ ^gpt-5\.(1|6)(-|$) ]]; then
  export COPILOT_PROVIDER_MAX_PROMPT_TOKENS='272000'
fi
if [[ -n "${MAX_OUTPUT_TOKENS:-}" ]]; then
  export COPILOT_PROVIDER_MAX_OUTPUT_TOKENS="$MAX_OUTPUT_TOKENS"
elif [[ "$IS_CATALOG_MODEL" == "0" ]]; then
  export COPILOT_PROVIDER_MAX_OUTPUT_TOKENS='32768'
fi

byok_persist_environment() (
  umask 077
  local config_root="${XDG_CONFIG_HOME:-$HOME/.config}"
  [[ "$HOME" == /* && "$config_root" == /* ]] || { echo 'Bash persistence requires absolute HOME and XDG_CONFIG_HOME paths.' >&2; return 1; }
  local directory="$config_root/copilot-byok" environment_file="$config_root/copilot-byok/environment.sh"
  [[ ! -L "$directory" && ! -L "$environment_file" &&
     ( ! -e "$environment_file" || -f "$environment_file" ) ]] || {
    echo 'Refusing to replace a symlink or non-file in the BYOK environment location.' >&2; return 1
  }
  mkdir -p -- "$directory" && chmod 700 "$directory" || { echo 'Could not secure the BYOK environment directory.' >&2; return 1; }
  local login_profile="$HOME/.bash_profile" profile loader
  if [[ ! -e "$login_profile" && ! -L "$login_profile" ]]; then
    if [[ -e "$HOME/.bash_login" || -L "$HOME/.bash_login" ]]; then login_profile="$HOME/.bash_login"
    elif [[ -e "$HOME/.profile" || -L "$HOME/.profile" ]]; then login_profile="$HOME/.profile"; fi
  fi
  local profiles=("$HOME/.bashrc" "$login_profile")
  for profile in "${profiles[@]}"; do
    [[ ! -L "$profile" && ( ! -e "$profile" || ( -f "$profile" && -r "$profile" && -w "$profile" ) ) ]] || {
      printf 'Cannot safely update Bash startup file: %s. Provider settings were not persisted.\n' "$profile" >&2
      return 1
    }
  done
  local staging
  staging="$(mktemp "$directory/.environment-XXXXXXXXXX")" || { echo 'Could not stage BYOK user settings.' >&2; return 1; }
  trap 'if [[ -n "$staging" ]]; then rm -f -- "$staging"; fi' EXIT
  local names=(COPILOT_PROVIDER_BASE_URL COPILOT_PROVIDER_TYPE COPILOT_PROVIDER_WIRE_API
    COPILOT_PROVIDER_BEARER_TOKEN COPILOT_PROVIDER_API_KEY COPILOT_PROVIDER_API_KEY_COMMAND
    COPILOT_MODEL COPILOT_OFFLINE COPILOT_AUTO_UPDATE
    COPILOT_PROVIDER_MAX_PROMPT_TOKENS COPILOT_PROVIDER_MAX_OUTPUT_TOKENS)
  if [[ "$AUTH_MODE" == jwt ]]; then names+=(AZURE_CONFIG_DIR); fi
  local name
  {
    printf '%s\n' '# Copilot BYOK settings. Static credentials in this file are unencrypted.'
    printf '%s\n' 'set +x'
    for name in "${names[@]}"; do
      if [[ "${!name+x}" == x ]]; then
        printf 'export %s=' "$name"
        byok_quote_argument "${!name}"
        printf '\n'
      else
        printf 'unset %s\n' "$name"
      fi
    done
  } > "$staging" || { echo 'Could not write BYOK user settings.' >&2; return 1; }
  chmod 600 "$staging" || { echo 'Could not secure BYOK user settings.' >&2; return 1; }
  loader="if [ -r $(byok_quote_argument "$environment_file") ]; then . $(byok_quote_argument "$environment_file"); fi"
  for profile in "${profiles[@]}"; do
    if [[ -e "$profile" ]] && grep -Fqx -- "$loader" "$profile"; then continue; fi
    printf '\n# Copilot BYOK environment\n%s\n' "$loader" >> "$profile" || {
      printf 'Could not add BYOK startup loading to %s; retry after fixing permissions.\n' "$profile" >&2
      return 1
    }
  done
  mv -f -- "$staging" "$environment_file" || { echo 'Could not publish BYOK user settings.' >&2; return 1; }
  staging=''
  printf '  Settings persisted in %s; new Bash shells load them automatically.\n' "$environment_file"
)
if [[ "$PERSIST_ENVIRONMENT" == 1 ]] && ! byok_persist_environment; then
  unset -f byok_persist_environment byok_quote_argument
  return 1 2>/dev/null || exit 1
fi
unset -f byok_persist_environment byok_quote_argument

echo "Configured Copilot CLI for BYOK ($AUTH_MODE):"
echo "  COPILOT_PROVIDER_BASE_URL = $COPILOT_PROVIDER_BASE_URL"
echo "  COPILOT_PROVIDER_TYPE     = $COPILOT_PROVIDER_TYPE"
echo "  COPILOT_PROVIDER_WIRE_API = $COPILOT_PROVIDER_WIRE_API"
echo "  COPILOT_OFFLINE           = $COPILOT_OFFLINE"
echo "  COPILOT_AUTO_UPDATE       = $COPILOT_AUTO_UPDATE"
if [[ "$REFRESH_TOKEN" == 1 ]]; then
  echo '  COPILOT_PROVIDER_API_KEY_COMMAND = <pinned token helper>'
else
  echo "  COPILOT_PROVIDER_API_KEY  = <hidden $CRED_KIND, length=${#CREDENTIAL}>"
  if [[ "$PERSIST_ENVIRONMENT" == 1 ]]; then
    echo 'WARNING: The static credential is stored unencrypted in the user-only settings file. Use PERSIST_ENVIRONMENT=0 for process-only settings.' >&2
  fi
fi
echo "  COPILOT_MODEL             = $COPILOT_MODEL"
[[ -n "${COPILOT_PROVIDER_MAX_PROMPT_TOKENS:-}" ]] && echo "  COPILOT_PROVIDER_MAX_PROMPT_TOKENS = $COPILOT_PROVIDER_MAX_PROMPT_TOKENS"
[[ -n "${COPILOT_PROVIDER_MAX_OUTPUT_TOKENS:-}" ]] && echo "  COPILOT_PROVIDER_MAX_OUTPUT_TOKENS = $COPILOT_PROVIDER_MAX_OUTPUT_TOKENS"
if [[ "$AUTH_MODE" == jwt ]]; then
  echo '  Entra token acquired; APIM authorization has not been checked by this launcher.'
  echo '  A cached token can retain old tier roles. After group changes, use BYOK_LOGIN=1 (and BYOK_USE_DEVICE_CODE=1 on a VM); REFRESH_TOKEN=1 alone may reuse the cache.'
fi
echo
if [[ "$PRINT_ONLY" == 1 ]]; then return 0 2>/dev/null || exit 0; fi
if [[ "$VSCODE_CHAT" == 1 ]]; then
  COPILOT_EXECUTABLE="$(command -v copilot)" || {
    echo 'Could not resolve the Copilot CLI executable for VS Code ACP.' >&2
    return 1 2>/dev/null || exit 1
  }
  export COPILOT_EXECUTABLE
  bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/start-vscode-acp.sh"
  return $? 2>/dev/null || exit $?
fi
if [[ "$START_COPILOT" == 1 ]]; then
  if [[ -z "${HOME:-}" ]] || ! cd -- "$HOME"; then
    echo 'Could not change to the home directory; Copilot was not started.' >&2
    return 1 2>/dev/null || exit 1
  fi
  echo 'Starting Copilot CLI...'
  if copilot; then
    return 0 2>/dev/null || exit 0
  else
    BYOK_EXIT_CODE="$?"
    printf 'Copilot CLI exited with code %s.\n' "$BYOK_EXIT_CODE" >&2
    return "$BYOK_EXIT_CODE" 2>/dev/null || exit "$BYOK_EXIT_CODE"
  fi
fi
if [[ "$REFRESH_TOKEN" == 1 ]]; then
  echo 'Copilot will acquire the gateway token per request using the pinned credential helper.'
elif [[ "$AUTH_MODE" == "jwt" ]]; then
  echo "Token expires in ~1 hour. Re-source to refresh."
else
  echo "Subscription key does not expire."
fi
