#!/usr/bin/env bash
# One-shot local installer for BYOK on VS Code (macOS/Linux). Rendered
# per-developer by the register app (APIM host + your personal subscription key inlined below).
#
# Merges two local surfaces in place, NEVER clobbering unrelated config (idempotent):
#   1. VS Code  chatLanguageModels.json  - migrates gateway providers and merges model defaults.
#   2. VS Code  settings.json            - utility-model pair + telemetry/call-home lockdown.
#
# Opt-outs:  --skip-utility-models  --skip-privacy-lockdown
# Legacy --skip-cli-env is accepted for compatibility; no standalone CLI settings are changed.
# Targets:   stable VS Code by default; add --insiders to also target "Code - Insiders".
set -euo pipefail

# ---- Rendered per-developer by the register app -------------------------------------------
APIM_HOST='@@APIM_HOST@@'
MINI_MODEL_NAME='@@MINI_MODEL_NAME@@'
read -r -d '' CHAT_MODELS_JSON <<'OURS_JSON' || true
@@CHAT_MODELS_JSON@@
OURS_JSON
# -------------------------------------------------------------------------------------------

SKIP_UTILITY=''; SKIP_PRIVACY=''; INSIDERS=''
for arg in "$@"; do
  case "$arg" in
    --skip-utility-models)  SKIP_UTILITY=1 ;;
    --skip-privacy-lockdown) SKIP_PRIVACY=1 ;;
    --skip-cli-env)         echo '  --skip-cli-env is retained for compatibility; this installer only configures VS Code.' ;;
    --insiders)             INSIDERS=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

command -v jq >/dev/null 2>&1 || { echo "jq is required (brew install jq / apt-get install jq)." >&2; exit 1; }

vscode_user_dirs() {
  local base variants=("Code") d
  [[ -n "$INSIDERS" ]] && variants+=("Code - Insiders")
  if [[ "$(uname -s)" == "Darwin" ]]; then base="$HOME/Library/Application Support"; else base="${XDG_CONFIG_HOME:-$HOME/.config}"; fi
  for v in "${variants[@]}"; do
    d="$base/$v/User"
    if [[ -d "$d" ]]; then echo "$d"; else echo "  (skip) $v not installed at $d" >&2; fi
  done
}

merge_chat_models() {
  local dir="$1" merged existing='[]'
  local path="$dir/chatLanguageModels.json"
  if [[ -f "$path" ]]; then
    cp "$path" "$path.byok.bak"
    if ! existing="$(jq '.' "$path" 2>/dev/null)"; then
      echo "  WARNING: $path is not valid JSON; backed up to $path.byok.bak and replacing." >&2
      existing='[]'
    fi
  fi
  merged="$(jq -n --argjson e "$existing" --argjson o "$CHAT_MODELS_JSON" \
    '[$o[] | select(.vendor == "customendpoint") | .name] as $managed_names
     | ($o | map(select(.vendor == "customendpoint"))
       | map({key: (if .apiType == "responses" then "BYOK Foundry (responses)"
         else "BYOK Foundry (chat/completions legacy)" end), value: .name})
       | from_entries) as $renames
     | def same_provider($a; $b): $a.vendor == $b.vendor and $a.name == $b.name;
     def migrated_name($name): $renames[$name] // $name;
     def is_managed:
       .vendor == "customendpoint" and
       (((.name // "") | startswith("BYOK ")) or
         (.name as $name | $managed_names | index($name) != null));
     def migrate_settings:
       reduce ($renames | to_entries[]) as $rename (.;
         ("customendpoint/" + $rename.key + "/") as $prefix
         | reduce (keys[] | select(startswith($prefix))) as $id (.;
           ("customendpoint/" + $rename.value + "/" + ($id | ltrimstr($prefix))) as $new_id
           | .[$new_id] = (.[$id] * (.[$new_id] // {}))
           | del(.[$id])));
     def with_defaults($incoming; $current):
       $incoming + (if $incoming.settings != null or $current.settings != null
         then {settings: (($incoming.settings // {}) * ($current.settings // {}))}
         else {} end);
     def merge_previous($incoming; $previous):
       reduce $previous[] as $current ($incoming;
         with_defaults(.; $current)
         | if $incoming.vendor == "customendpoint" and $current.name == $incoming.name
           then if $current.apiType != $incoming.apiType
             then error("Provider \($incoming.name) has a different API type; merge it manually before rerunning.")
             else . as $managed
               | ($managed.models | map(.id)) as $ids
               | $current + $managed + {models: ($managed.models +
                   [$current.models[]? | select(.id as $id | $ids | index($id) == null)])}
             end
           else . end);
     (if ($e|type)=="array" then $e elif $e == null then [] else [$e] end) as $existing
     | ($existing | map(if .vendor == "agent-host-copilotcli" and .settings != null
         then .settings |= migrate_settings else . end)) as $existing
     | reduce (($o | map(select(.vendor != "customendpoint"))) +
         ($o | map(select(.vendor == "customendpoint"))))[] as $incoming
       ($existing | map(select(is_managed | not));
        ($existing | map(select(.vendor == $incoming.vendor and
          (.name == $incoming.name or
            (.vendor == "customendpoint" and migrated_name(.name) == $incoming.name))))
          | sort_by(.name == $incoming.name)) as $previous
        | merge_previous($incoming; $previous) as $provider
        | if $incoming.vendor == "agent-host-copilotcli" and ($previous | length) > 0
          then map(if same_provider(.; $incoming)
            then . + {settings: $provider.settings}
            else . end)
          else . + [$provider] end)')"
  echo "$merged" > "$path"
  echo "  chatLanguageModels.json: wrote $(echo "$merged" | jq 'length') provider block(s) -> $path"
}

merge_settings() {
  local dir="$1" desired current merged
  local path="$dir/settings.json"
  desired='{}'
  if [[ -z "$SKIP_UTILITY" ]]; then
    desired="$(echo "$desired" | jq --arg m "$MINI_MODEL_NAME" '. + {"chat.utilityModel":$m,"chat.utilitySmallModel":$m}')"
  fi
  if [[ -z "$SKIP_PRIVACY" ]]; then
    desired="$(echo "$desired" | jq '. + {
      "telemetry.telemetryLevel":"off","update.mode":"none","update.showReleaseNotes":false,
      "extensions.autoCheckUpdates":false,"extensions.autoUpdate":false,
      "workbench.enableExperiments":false,"workbench.settings.enableNaturalLanguageSearch":false,
      "npm.fetchOnlinePackageInfo":false,"json.schemaDownload.enable":false,
      "redhat.telemetry.enabled":false,"github.copilot.enable":{"*":false}}')"
  fi
  if [[ "$(echo "$desired" | jq 'length')" -eq 0 ]]; then echo '  settings.json: nothing to write (both groups skipped).'; return; fi

  if [[ -f "$path" ]]; then
    cp "$path" "$path.byok.bak"
    if current="$(jq '.' "$path" 2>/dev/null)"; then
      merged="$(jq -n --argjson c "$current" --argjson d "$desired" '$c + $d')"
    else
      echo "$desired" > "$dir/byok.settings-fragment.json"
      echo "  WARNING: settings.json has comments/trailing commas jq can't parse." >&2
      echo "  Wrote keys to merge by hand -> $dir/byok.settings-fragment.json (settings.json NOT modified)." >&2
      return
    fi
  else
    merged="$desired"
  fi
  echo "$merged" > "$path"
  echo "  settings.json: merged $(echo "$desired" | jq 'length') key(s) -> $path"
}

echo -e "BYOK VS Code installer - APIM host: $APIM_HOST\n"

found=0
while IFS= read -r d; do
  [[ -d "$d" ]] || continue
  found=1
  echo "VS Code User dir: $d"
  merge_chat_models "$d"
  merge_settings "$d"
done < <(vscode_user_dirs)
[[ "$found" -eq 1 ]] || echo "WARNING: no VS Code User folder found. Install VS Code (or pass --insiders) then re-run." >&2

cat <<EOF

Done. Next steps:
  1. Reload VS Code ('Developer: Reload Window') so the BYOK models register.
  2. Press Ctrl+Shift+P (Cmd+Shift+P on macOS) and run 'Chat: Manage Language Models'.
  3. Right-click the 'BYOK Gateway' provider section header -> 'Update API Key'.
     Paste your key to save it in VS Code private secret storage.
     If your config uses BYOK-named provider sections, repeat this action for each header.
  4. Pick a 'BYOK ...' model in the chat model picker.

If chat returns 'invalid subscription key', repeat the header's 'Update API Key' action.
VS Code prefers its private secret storage over the key in the JSON file.

Re-running this installer is safe: it preserves unrelated providers and settings.
EOF
