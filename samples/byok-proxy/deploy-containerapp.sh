#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
parameters_file=''
deploy=false
network_validated=false
validate_only=false
fail() { printf '%s\n' "$1" >&2; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --parameters-file) [[ $# -ge 2 ]] || fail 'Missing parameters file.'; parameters_file="$2"; shift 2 ;;
    --deploy) deploy=true; shift ;;
    --network-validated) network_validated=true; shift ;;
    --validate-only) validate_only=true; shift ;;
    *) fail 'Usage: deploy-containerapp.sh --parameters-file FILE [--validate-only | --deploy --network-validated]' ;;
  esac
done
[[ -f "$parameters_file" ]] || fail 'An existing --parameters-file is required.'
[[ "$deploy" != true || "$validate_only" != true ]] || fail 'Choose deploy or validate-only, not both.'
[[ "$deploy" != true || "$network_validated" == true ]] || fail 'Deployment requires --network-validated after the runbook network gate passes.'
command -v az >/dev/null || fail 'Azure CLI is required.'
command -v jq >/dev/null || fail 'jq is required.'
jq -e '.parameters | type == "object"' "$parameters_file" >/dev/null || fail 'Expected an ARM parameters object.'
jq -e '.parameters | has("foundryApiKey") | not' "$parameters_file" >/dev/null || fail 'Supply backend credentials through FOUNDRY_API_KEY, never the parameters file.'
value() { jq -r --arg name "$1" --arg fallback "${2:-}" 'if .parameters | has($name) then .parameters[$name].value else $fallback end' "$parameters_file"; }
# Keep ARM resource IDs from being rewritten as Windows filesystem paths by Git Bash.
read_azure() { MSYS_NO_PATHCONV=1 az "$@" --only-show-errors -o json || fail 'Azure preflight read failed; no deployment was started.'; }
for name in location proxyResourceGroup proxyImage environmentName environmentResourceGroup apimResourceGroup apimName apimPrivateIp apimGatewayHost; do
  jq -e --arg name "$name" '.parameters[$name].value | type == "string" and test("[^[:space:]]") and (test("[<>\r\n]") | not)' "$parameters_file" >/dev/null || fail "Set a non-placeholder string value for $name."
done
api_path="$(value proxyApiPath proxy)"
for name in existingApiName acrName; do
  jq -e --arg name "$name" 'if .parameters | has($name) then .parameters[$name].value | type == "string" else true end' "$parameters_file" >/dev/null || fail "$name must be a JSON string."
done
existing_api="$(value existingApiName byok-proxy)"
proxy_app_name="$(value proxyAppName ca-byok-proxy)"
acr_name="$(value acrName)"
acr_group="$(value acrResourceGroup "$(value proxyResourceGroup)")"
pull_identity_name="$(value imagePullIdentityName id-byok-proxy-pull)"
jq -e 'if .parameters | has("configureAcrPullRole") then .parameters.configureAcrPullRole.value | type == "boolean" else true end' "$parameters_file" >/dev/null || fail 'configureAcrPullRole must be a JSON boolean.'
configure_acr_pull_role="$(value configureAcrPullRole true)"
host_name="$(value apimGatewayHost)"
private_ip="$(value apimPrivateIp)"
[[ "$api_path" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || fail 'proxyApiPath must be a single safe path segment.'
[[ "$existing_api" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$ ]] || fail 'existingApiName must be a single safe API identifier.'
[[ -z "$acr_name" || "$acr_name" =~ ^[A-Za-z0-9]{5,50}$ ]] || fail 'acrName must be empty or a valid ACR name.'
if [[ -n "$acr_name" ]]; then
  for name in acrResourceGroup imagePullIdentityName; do
    jq -e --arg name "$name" 'if .parameters | has($name) then .parameters[$name].value | type == "string" and test("[^[:space:]]") and (test("[<>\r\n]") | not) else true end' "$parameters_file" >/dev/null || fail "Set a non-placeholder $name."
  done
  [[ "$pull_identity_name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{1,126}[A-Za-z0-9]$ ]] || fail 'imagePullIdentityName must be a safe identity name.'
fi
[[ ${#host_name} -le 253 && "$host_name" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || fail 'apimGatewayHost must be a hostname without scheme, port, or path.'
[[ "$private_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail 'apimPrivateIp must be a canonical IPv4 address.'
IFS='.' read -r -a octets <<< "$private_ip"
for octet in "${octets[@]}"; do
  [[ "$octet" == 0 || "$octet" != 0* ]] || fail 'IPv4 octets must not have leading zeros.'
  (( 10#$octet <= 255 )) || fail 'Invalid IPv4 octet.'
done
jq -e 'if .parameters | has("configureApim") then .parameters.configureApim.value | type == "boolean" else true end' "$parameters_file" >/dev/null || fail 'configureApim must be a JSON boolean.'
configure_apim="$(value configureApim false)"
[[ "$configure_apim" != true || "$existing_api" == byok-proxy ]] || fail 'existingApiName selects a reused API only; configureApim=true creates byok-proxy.'
caller_rollout="$(value callerAuthRollout legacy)"
[[ "$caller_rollout" == legacy || "$caller_rollout" == shared || "$caller_rollout" == coexistence ]] || fail 'callerAuthRollout must be legacy, shared or coexistence.'
shared_caller=false
[[ "$caller_rollout" == legacy ]] || shared_caller=true
if [[ "$shared_caller" == true ]] || jq -e '.parameters | has("callerAuthPreparation") or has("callerJwtTiering")' "$parameters_file" >/dev/null; then
  caller_cloud="$(read_azure cloud show)"
  bash "$script_dir/../../scripts/check-provision-params.sh" --standalone-cloud "$(jq -r '.name' <<< "$caller_cloud")" "$parameters_file" || fail 'Standalone caller-auth preflight failed; no deployment started.'
fi
ingress_mode="$(value environmentIngressMode internal)"
[[ "$ingress_mode" == internal || "$ingress_mode" == privateEndpoint ]] || fail 'environmentIngressMode must be internal or privateEndpoint.'
jq -e 'if .parameters | has("configurePrivateDns") then .parameters.configurePrivateDns.value | type == "boolean" else true end' "$parameters_file" >/dev/null || fail 'configurePrivateDns must be a JSON boolean.'
if [[ -n "$acr_name" ]]; then
  registry="$(read_azure acr show --resource-group "$acr_group" --name "$acr_name")"
  jq -e '.roleAssignmentMode == "LegacyRegistryPermissions"' <<< "$registry" >/dev/null || fail 'AcrPull requires a registry using LegacyRegistryPermissions; do not change an existing registry mode for this deployment.'
  registry_host="$(jq -r '.loginServer // ""' <<< "$registry")"
  image_name="$(value proxyImage)"
  [[ -n "$registry_host" && "${image_name,,}" == "${registry_host,,}/"* ]] || fail 'proxyImage must reference the selected ACR login server.'
  if [[ "$configure_acr_pull_role" == false ]]; then
    pull_identity="$(read_azure identity show --resource-group "$acr_group" --name "$pull_identity_name")"
    registry_id="$(jq -er '.id | select(type == "string" and length > 0)' <<< "$registry")" || fail 'Could not read the selected ACR resource ID.'
    principal_id="$(jq -er '.principalId | select(type == "string" and length > 0)' <<< "$pull_identity")" || fail 'Could not read the dedicated image-pull identity principal ID.'
    assignments="$(read_azure role assignment list --scope "$registry_id" --include-inherited --fill-principal-name false --fill-role-definition-name false)"
    MSYS_NO_PATHCONV=1 jq -e --arg principal "$principal_id" --arg scope "$registry_id" 'any(.[]; ((.principalId | ascii_downcase) == ($principal | ascii_downcase)) and ((.scope | ascii_downcase) == ($scope | ascii_downcase)) and (.roleDefinitionId | ascii_downcase | endswith("/7f951dda-4ed3-4680-a7ca-43fe172d538d")))' <<< "$assignments" >/dev/null || fail 'The dedicated image-pull identity must already have registry-scoped AcrPull when configureAcrPullRole=false.'
  fi
fi
read_azure account show >/dev/null
read_azure group show --name "$(value proxyResourceGroup)" >/dev/null
environment="$(read_azure resource show --resource-group "$(value environmentResourceGroup)" --name "$(value environmentName)" --resource-type Microsoft.App/managedEnvironments --api-version 2024-10-02-preview)"
if [[ "$ingress_mode" == internal ]]; then
  jq -e '.properties.vnetConfiguration.internal == true and (.properties.vnetConfiguration.infrastructureSubnetId | type == "string" and length > 0)' <<< "$environment" >/dev/null || fail 'Internal mode requires an existing INTERNAL VNet-integrated ACA environment.'
else
  jq -e '.properties.vnetConfiguration.internal == false and (.properties.vnetConfiguration.infrastructureSubnetId | type == "string" and length > 0) and .properties.publicNetworkAccess == "Disabled" and any(.properties.privateEndpointConnections[]?; .properties.privateLinkServiceConnectionState.status == "Approved" and .properties.provisioningState == "Succeeded")' <<< "$environment" >/dev/null || fail 'Private Endpoint mode requires an external VNet-integrated environment with public access Disabled and an approved, provisioned Private Endpoint.'
  [[ "$(value configurePrivateDns false)" == false ]] || fail 'Private Endpoint mode must reuse existing PE DNS with configurePrivateDns=false.'
fi
jq -e --arg location "$(value location)" '.properties.provisioningState == "Succeeded" and ((.location | ascii_downcase | gsub(" "; "")) == ($location | ascii_downcase | gsub(" "; "")))' <<< "$environment" >/dev/null || fail 'ACA environment must be ready and match location.'
apim="$(read_azure apim show --resource-group "$(value apimResourceGroup)" --name "$(value apimName)")"
if jq -e '.parameters.callerJwtTiering.value | .entra.enabled == true or .okta.enabled == true' "$parameters_file" >/dev/null; then
  jq -e '.sku.name == "Developer" or .sku.name == "Premium"' <<< "$apim" >/dev/null || fail 'JWT tiers currently require classic Developer or Premium APIM.'
fi
jq -e --arg ip "$private_ip" '.virtualNetworkType == "Internal" and (.privateIpAddresses | index($ip) != null)' <<< "$apim" >/dev/null || fail 'This proof of concept requires Internal APIM and one of its current private VIPs.'
jq -e --arg host "$host_name" '([(.gatewayUrl | sub("^https://"; "") | rtrimstr("/"))] + [.hostnameConfigurations[]? | select(.type == "Proxy") | .hostName]) | map(ascii_downcase) | index($host | ascii_downcase) != null' <<< "$apim" >/dev/null || fail 'apimGatewayHost does not match an APIM gateway hostname.'
if [[ "$configure_apim" == true ]]; then
  for name in existingBackendName appInsightsName appInsightsResourceGroup; do
    jq -e --arg name "$name" '.parameters[$name].value | type == "string" and test("[^[:space:]]") and (test("[<>\r\n]") | not)' "$parameters_file" >/dev/null || fail "configureApim=true requires $name."
  done
  cloud="$(read_azure cloud show)"
  arm_base="$(jq -r '.endpoints.resourceManager | rtrimstr("/")' <<< "$cloud")"
  apim_id="$(jq -r '.id' <<< "$apim")"
  backend="$(read_azure rest --method get --url "$arm_base$apim_id/backends/$(value existingBackendName)?api-version=2024-05-01")"
  if [[ "$shared_caller" == true ]]; then
    jq -e --arg origin "$(value existingBackendOrigin)" '(.properties.url | capture("^(?<origin>https://[^/]+)").origin | ascii_downcase) == ($origin | ascii_downcase)' <<< "$backend" >/dev/null || fail 'existingBackendOrigin must match the selected backend HTTPS origin.'
  fi
  read_azure resource show --resource-group "$(value appInsightsResourceGroup)" --name "$(value appInsightsName)" --resource-type Microsoft.Insights/components --api-version 2020-02-02 >/dev/null
  while IFS= read -r product; do
    read_azure apim product show --resource-group "$(value apimResourceGroup)" --service-name "$(value apimName)" --product-id "$product" >/dev/null
  done < <(jq -r '([.parameters.existingProductName.value // ""] + (.parameters.additionalProductNames.value // [])) | unique[] | select(length > 0)' "$parameters_file")
else
  api="$(read_azure apim api show --resource-group "$(value apimResourceGroup)" --service-name "$(value apimName)" --api-id "$existing_api")"
  key_required=true
  [[ "$shared_caller" != true ]] || key_required="$(jq -r '.parameters.callerAuthPreparation.value.keyEnabled' "$parameters_file")"
  jq -e --arg path "$api_path" --argjson required "$key_required" '.path == $path and .subscriptionRequired == $required and (if $required then .subscriptionKeyParameterNames.header == "api-key" else true end)' <<< "$api" >/dev/null || fail "Existing $existing_api API must match the path and configured native admission."
  if [[ "$shared_caller" == true ]]; then
    policy_url="$(jq -r '.endpoints.resourceManager | rtrimstr("/")' <<< "$caller_cloud")$(jq -r '.id' <<< "$apim")/apis/$existing_api/policies/policy?api-version=2024-05-01"
    policy="$(read_azure rest --method get --url "$policy_url")"
    jq -e '.properties.value | contains("fragment-id=\"proxy-byok-authenticate\"") and contains("fragment-id=\"proxy-byok-apply-caller-limits\"")' <<< "$policy" >/dev/null || fail 'Existing shared API must already contain namespaced caller authentication/accounting policies.'
  fi
fi
bash "$script_dir/../../scripts/check-containerapp-custom-domains.sh" \
  --parameter-file "$parameters_file" --parameter-name customDomains \
  --resource-group "$(value proxyResourceGroup)" --app-name "$proxy_app_name"
printf '%s\n' 'Control-plane preflight passed. Private DNS, routes, image pulls, TLS and SSE still require in-network validation.'
[[ "$validate_only" != true ]] || exit 0
operation=what-if
[[ "$deploy" != true ]] || operation=create
arguments=(deployment sub "$operation" --name proxy-containerapp --location "$(value location)" --template-file "$script_dir/containerapp.bicep" --parameters "@$parameters_file" --only-show-errors)
if [[ "$configure_apim" == true && -n "${FOUNDRY_API_KEY:-}" ]]; then
  arguments+=(--parameters "foundryApiKey=$FOUNDRY_API_KEY")
fi
if [[ "$configure_apim" == true && "$shared_caller" == true ]]; then
  previous="$BYOK_RESPONSE_OWNER_PREVIOUS_KEY"
  [[ "$previous" != __none__ ]] || previous=''
  arguments+=(--parameters "responseOwnerKey=$BYOK_RESPONSE_OWNER_KEY" "responseOwnerPreviousKey=$previous")
fi
if [[ "$deploy" == true ]]; then
  arguments+=(--query properties.outputs.clientBaseUrl.value -o tsv)
fi
az "${arguments[@]}"
if [[ "$deploy" == true ]]; then
  bash "$script_dir/../../scripts/check-containerapp-custom-domains.sh" \
    --parameter-file "$parameters_file" --parameter-name customDomains \
    --resource-group "$(value proxyResourceGroup)" --app-name "$proxy_app_name"
fi
