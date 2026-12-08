#!/usr/bin/env bash
set -euo pipefail
parameter_file='' parameter_name='' enabled_parameter_name='' resource_group='' app_name='' service_tag='' allow_missing_resource_group=false
fail() { printf '%s\n' "$1" >&2; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --parameter-file) parameter_file="${2:-}"; shift 2 ;;
    --parameter-name) parameter_name="${2:-}"; shift 2 ;;
    --enabled-parameter-name) enabled_parameter_name="${2:-}"; shift 2 ;;
    --resource-group) resource_group="${2:-}"; shift 2 ;;
    --app-name) app_name="${2:-}"; shift 2 ;;
    --service-tag) service_tag="${2:-}"; shift 2 ;;
    --allow-missing-resource-group) allow_missing_resource_group=true; shift ;;
    *) fail 'Unknown custom-domain guard argument.' ;;
  esac
done
[[ -f "$parameter_file" ]] || fail 'The deployment parameter file is required.'
[[ -n "$parameter_name" ]] || fail 'ParameterName is required.'
[[ -n "$app_name" || -n "$service_tag" ]] || fail 'Specify either AppName or ServiceTag.'
command -v jq >/dev/null 2>&1 || fail 'jq is required.'
command -v az >/dev/null 2>&1 || fail 'Azure CLI is required.'

if [[ -n "$enabled_parameter_name" ]]; then
  enabled="$(jq -r --arg name "$enabled_parameter_name" '.parameters[$name].value // false' "$parameter_file")"
  [[ "$enabled" == true || "$enabled" == false ]] || fail "$enabled_parameter_name must be a JSON boolean."
  [[ "$enabled" == true ]] || exit 0
fi
jq -e --arg name "$parameter_name" '
  (.parameters[$name].value // []) as $domains |
  ($domains | type) == "array" and
  ($domains | all(.[];
    type == "object" and
    (.name | type) == "string" and (.name | length) > 0 and
    (.certificateId | type) == "string" and (.certificateId | length) > 0 and
    (.bindingType == "SniEnabled" or .bindingType == "Disabled"))) and
  (($domains | map(.name | ascii_downcase) | unique | length) == ($domains | length))
' "$parameter_file" >/dev/null 2>&1 || fail "$parameter_name entries require unique name, certificateId and bindingType (SniEnabled or Disabled)."

if [[ -z "$resource_group" ]]; then
  if [[ "$allow_missing_resource_group" == true ]]; then
    printf '%s\n' '[custom-domains] Resource group is not available yet; first-time provision has no existing Container App to preserve.'
    exit 0
  fi
  fail 'ResourceGroup is required for a custom-domain-preserving full provision.'
fi

apps="$(MSYS_NO_PATHCONV=1 az containerapp list --resource-group "$resource_group" --output json --only-show-errors)" || fail 'Cannot inspect Container App custom domains; refusing the full provision.'
matching="$(jq -c --arg app "$app_name" --arg tag "$service_tag" '
  if $app != "" then map(select(.name == $app))
  else map(select(.tags["azd-service-name"] == $tag)) end
' <<< "$apps")"
[[ "$(jq 'length' <<< "$matching")" -le 1 ]] || fail 'Multiple matching Container Apps were found; refusing an ambiguous full provision.'
if [[ "$(jq 'length' <<< "$matching")" -eq 0 ]]; then
  printf '%s\n' '[custom-domains] No existing matching Container App; full provision is allowed.'
  exit 0
fi
live_count="$(jq '.[0].properties.configuration.ingress.customDomains // [] | length' <<< "$matching")"
if [[ "$live_count" -eq 0 ]]; then
  printf '%s\n' '[custom-domains] Existing Container App has no custom domains; full provision is allowed.'
  exit 0
fi
canonicalize='map({
  name: (.name | ascii_downcase),
  certificateId: (.certificateId | ascii_downcase),
  bindingType: (.bindingType | ascii_downcase)
}) | sort_by(.name, .certificateId, .bindingType)'
desired_json="$(jq -c --arg name "$parameter_name" ".parameters[\$name].value // [] | $canonicalize" "$parameter_file")"
live_json="$(jq -c ".[0].properties.configuration.ingress.customDomains // [] | $canonicalize" <<< "$matching")"
[[ "$desired_json" == "$live_json" ]] || fail "$parameter_name does not fully represent the existing Container App custom-domain bindings. Supply the approved live bindings or use a targeted ingress-omitting update; refusing the full provision."
printf '%s\n' '[custom-domains] Existing custom-domain bindings exactly match approved deployment inputs.'
