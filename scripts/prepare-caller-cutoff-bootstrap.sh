#!/usr/bin/env bash
set -euo pipefail

fail() { printf '%s\n' "$1" >&2; exit 1; }
parameters_path="${1:-}"
resource_group="${2:-}"
[[ -f "$parameters_path" ]] || fail 'The staged deployment parameter file is required.'
[[ -n "$resource_group" ]] || fail 'The deployment resource group is required.'
command -v az >/dev/null 2>&1 || fail 'Azure CLI is required.'
command -v jq >/dev/null 2>&1 || fail 'jq is required.'

bootstrap=false
subscription_id="$(az account show --query id -o tsv --only-show-errors)"
[[ -n "$subscription_id" ]] || fail 'Cannot determine the active Azure subscription for caller cutoff bootstrap.'
if [[ "$(az group exists --name "$resource_group" --only-show-errors)" == true ]]; then
  mapfile -t apim_names < <(az apim list --resource-group "$resource_group" --query '[].name' -o tsv --only-show-errors)
  (( ${#apim_names[@]} <= 1 )) || fail 'Multiple APIM services exist in the deployment resource group; caller cutoff bootstrap is ambiguous.'
  if (( ${#apim_names[@]} == 0 )); then
    bootstrap=true
  else
    state_url="/subscriptions/$subscription_id/resourceGroups/$resource_group/providers/Microsoft.ApiManagement/service/${apim_names[0]}/namedValues?api-version=2024-05-01"
    state_names_output="$(az rest --method get --url "$state_url" --query 'value[].name' -o tsv --only-show-errors)" ||
      fail 'Cannot inspect APIM caller cutoff named values.'
    mapfile -t state_names <<< "$state_names_output"
    matches=0
    for required in byok-group-monthly-caller-state byok-group-monthly-native-caller-state; do
      for existing in "${state_names[@]}"; do
        if [[ "$existing" == "$required" ]]; then (( matches += 1 )); break; fi
      done
    done
    [[ "$matches" -ne 1 ]] || fail "Caller cutoff state is partial; refusing to reset or continue with inconsistent named values in ${apim_names[0]}."
    [[ "$matches" -ne 0 ]] || bootstrap=true
  fi
else
  bootstrap=true
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
jq --argjson bootstrap "$bootstrap" '.parameters.bootstrapCallerCutoffState = {"value": $bootstrap}' \
  "$parameters_path" > "$tmp"
mv "$tmp" "$parameters_path"
trap - EXIT
printf '%s\n' "[caller-cutoff-bootstrap] bootstrapCallerCutoffState=$bootstrap"
