#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
command -v jq >/dev/null || { echo 'jq is required.' >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -f "$work/parameters.json" "$work/result.txt"; rmdir "$work"' EXIT
base='{"parameters":{"location":{"value":"test"},"proxyResourceGroup":{"value":"test"},"proxyImage":{"value":"nginx:test"},"environmentName":{"value":"test"},"environmentResourceGroup":{"value":"test"},"apimResourceGroup":{"value":"test"},"apimName":{"value":"test"},"apimPrivateIp":{"value":"192.0.2.1"},"apimGatewayHost":{"value":"gateway.example.test"},"configureApim":{"value":false}}}'

az() {
  if [[ "$MOCK_FAIL_READ" == "$1 $2" ]]; then
    echo 'Synthetic Azure read failure.' >&2
    return 1
  fi
  case "$1 $2" in
    'account show'|'group show') printf '%s\n' '{}' ;;
    'resource show') printf '%s\n' '{"location":"test","properties":{"provisioningState":"Succeeded","vnetConfiguration":{"internal":true,"infrastructureSubnetId":"/mock/subnet"}}}' ;;
    'apim show') printf '%s\n' '{"id":"/mock/apim","virtualNetworkType":"Internal","privateIpAddresses":["192.0.2.1"],"gatewayUrl":"https://gateway.example.test","hostnameConfigurations":[]}' ;;
    'apim api')
      [[ "$3" == show && " $* " == *" --api-id $MOCK_API_ID "* ]] || return 1
      jq -cn --arg path "$MOCK_API_PATH" '{path:$path,subscriptionRequired:true,subscriptionKeyParameterNames:{header:"api-key"}}'
      ;;
    'acr show') jq -cn --arg mode "$MOCK_REGISTRY_MODE" '{id:"/mock/acr",loginServer:"registry.example.test",roleAssignmentMode:$mode}' ;;
    'identity show') printf '%s\n' '{"principalId":"00000000-0000-0000-0000-000000000001"}' ;;
    'role assignment') printf '%s\n' "$MOCK_PULL_ROLES" ;;
    'containerapp list') printf '%s\n' "$MOCK_CONTAINER_APPS" ;;
    *) echo 'Unexpected Azure command in deployment guard test.' >&2; return 1 ;;
  esac
}
export -f az

passed=0
run_case() {
  local name="$1" update="$2" expected_error="${3:-}" status=0
  export MOCK_API_ID="${4:-byok-proxy}" MOCK_API_PATH="${5:-proxy}"
  export MOCK_REGISTRY_MODE="${6:-LegacyRegistryPermissions}" MOCK_FAIL_READ="${7:-}"
  export MOCK_PULL_ROLES="${8:-$default_pull_roles}" MOCK_CONTAINER_APPS="${9:-[]}"
  jq "$update" <<< "$base" > "$work/parameters.json"
  bash "$script_dir/../deploy-containerapp.sh" --parameters-file "$work/parameters.json" --validate-only > "$work/result.txt" 2>&1 || status=$?
  if [[ -n "$expected_error" ]]; then
    if [[ "$status" == 0 ]] || ! grep -Fq "$expected_error" "$work/result.txt"; then
      cat "$work/result.txt" >&2
      echo "FAIL: $name" >&2
      exit 1
    fi
  elif [[ "$status" != 0 ]] || ! grep -Fq 'Control-plane preflight passed.' "$work/result.txt"; then
    cat "$work/result.txt" >&2
    echo "FAIL: $name" >&2
    exit 1
  fi
  passed=$((passed + 1))
  printf 'PASS: %s\n' "$name"
}

private_registry='.parameters.acrName={value:"proxyregistry"} | .parameters.proxyImage.value="registry.example.test/byok-proxy:fixture"'
default_pull_roles='[{"principalId":"00000000-0000-0000-0000-000000000001","scope":"/mock/acr","roleDefinitionId":"/mock/roleDefinitions/7f951dda-4ed3-4680-a7ca-43fe172d538d"}]'
run_case 'omitted route defaults to proxy' '.'
run_case 'custom route' '.parameters.proxyApiPath={value:"ide"}' '' byok-proxy ide
run_case 'reuse existing OpenAI API' '.parameters.existingApiName={value:"copilot-byok-foundry"} | .parameters.proxyApiPath={value:"openai"}' '' copilot-byok-foundry openai
run_case 'private ACR pull configuration' "$private_registry"
run_case 'nonstring existing API rejected' '.parameters.existingApiName={value:123}' 'must be a JSON string'
run_case 'unsafe existing API rejected' '.parameters.existingApiName={value:"bad/name"}' 'single safe API identifier'
run_case 'existing API path mismatch rejected' '.parameters.existingApiName={value:"copilot-byok-foundry"}' 'must match the path' copilot-byok-foundry openai
run_case 'existing API selection is reuse-only' '.parameters.configureApim.value=true | .parameters.existingApiName={value:"copilot-byok-foundry"}' 'selects a reused API only'
run_case 'private image hostname mismatch rejected' "$private_registry | .parameters.proxyImage.value=\"other.example.test/byok-proxy:fixture\"" 'selected ACR login server'
run_case 'registry ABAC mode rejected' "$private_registry" 'LegacyRegistryPermissions' byok-proxy proxy AbacRepositoryPermissions
run_case 'unsafe registry name rejected' '.parameters.acrName={value:"bad/name"}' 'valid ACR name'
run_case 'unsafe identity name rejected' "$private_registry | .parameters.imagePullIdentityName={value:\"bad/name\"}" 'safe identity name'
run_case 'registry read failure rejected' "$private_registry" 'Azure preflight read failed' byok-proxy proxy LegacyRegistryPermissions 'acr show'
run_case 'administrator-pregranted pull role' "$private_registry | .parameters.configureAcrPullRole={value:false}"
run_case 'pull role flag requires a boolean' '.parameters.configureAcrPullRole={value:"false"}' 'JSON boolean'
run_case 'missing pregranted pull role rejected' "$private_registry | .parameters.configureAcrPullRole={value:false}" 'registry-scoped AcrPull' byok-proxy proxy LegacyRegistryPermissions '' '[]'
domains='[{"name":"proxy.example.test","certificateId":"/mock/certificates/proxy","bindingType":"SniEnabled"}]'
existing_app="$(jq -cn --argjson domains "$domains" '[{name:"ca-byok-proxy",properties:{configuration:{ingress:{customDomains:$domains}}}}]')"
run_case 'custom-domain inspection failure rejected' '.' 'Cannot inspect Container App custom domains' byok-proxy proxy LegacyRegistryPermissions 'containerapp list'
run_case 'existing custom domains require complete approved bindings' '.' 'does not fully represent' byok-proxy proxy LegacyRegistryPermissions '' "$default_pull_roles" "$existing_app"
run_case 'existing custom domains accept exact approved bindings' ".parameters.customDomains={value:$domains}" '' byok-proxy proxy LegacyRegistryPermissions '' "$default_pull_roles" "$existing_app"
run_case 'incomplete custom-domain entry rejected' '.parameters.customDomains={value:[{name:"proxy.example.test"}]}' 'entries require unique name'
printf '%s Bash deployment guard tests passed; Azure commands were mocked.\n' "$passed"
