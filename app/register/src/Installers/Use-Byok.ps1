#requires -Version 7.0
<#
.SYNOPSIS
  One-shot local installer for BYOK on VS Code. Rendered per-developer by
  the register app (the APIM host + your personal subscription key are already inlined below).
.DESCRIPTION
  Merges two local surfaces in place, NEVER clobbering unrelated config (idempotent re-runs):
    1. VS Code  chatLanguageModels.json  - migrates gateway providers and merges model defaults.
    2. VS Code  settings.json            - utility-model pair + telemetry/call-home lockdown.

  Opt-outs:  -SkipUtilityModels  -SkipPrivacyLockdown
  Legacy -SkipCliEnv is accepted for compatibility; no standalone CLI settings are changed.
  Targets:   stable VS Code by default; add -Insiders to also target "Code - Insiders".
#>
[CmdletBinding()]
param(
  [switch]$SkipUtilityModels,
  [switch]$SkipPrivacyLockdown,
  [switch]$SkipCliEnv,
  [switch]$Insiders
)

$ErrorActionPreference = 'Stop'

# ---- Rendered per-developer by the register app -------------------------------------------
$apimHost = '@@APIM_HOST@@'
$miniModelName = '@@MINI_MODEL_NAME@@'
$chatModelsJson = @'
@@CHAT_MODELS_JSON@@
'@
# -------------------------------------------------------------------------------------------

function Get-VsCodeUserDirs {
  $dirs = @()
  $variants = @('Code')
  if ($Insiders) { $variants += 'Code - Insiders' }
  foreach ($v in $variants) {
    $d = Join-Path $env:APPDATA (Join-Path $v 'User')
    if (Test-Path $d) { $dirs += $d } else { Write-Host "  (skip) $v not installed at $d" }
  }
  return $dirs
}

function Merge-ModelSettings([System.Collections.IDictionary]$defaults, [System.Collections.IDictionary]$current) {
  $merged = [ordered]@{}
  foreach ($id in $defaults.Keys) { $merged[$id] = $defaults[$id] }
  foreach ($id in $current.Keys) {
    if ($current[$id] -isnot [System.Collections.IDictionary]) {
      throw "Model settings for '$id' must be a JSON object."
    }
    if ($merged.Contains($id)) {
      foreach ($setting in $current[$id].Keys) { $merged[$id][$setting] = $current[$id][$setting] }
    } else {
      $merged[$id] = $current[$id]
    }
  }
  return $merged
}

function Merge-ChatLanguageModels([string]$userDir) {
  $path = Join-Path $userDir 'chatLanguageModels.json'
  $ours = @($chatModelsJson | ConvertFrom-Json -AsHashtable -Depth 50)
  $renames = [ordered]@{}
  foreach ($provider in $ours | Where-Object { $_.vendor -ceq 'customendpoint' }) {
    if ($provider.apiType -ceq 'responses') {
      $renames['BYOK Foundry (responses)'] = $provider.name
    } elseif ($provider.apiType -ceq 'chat-completions') {
      $renames['BYOK Foundry (chat/completions legacy)'] = $provider.name
    }
  }
  $existing = @()
  if (Test-Path $path) {
    Copy-Item $path "$path.byok.bak" -Force
    try {
      $existing = (Get-Content $path -Raw | ConvertFrom-Json -AsHashtable -Depth 50)
    } catch {
      Write-Warning "  $path is not valid JSON; backed up to $path.byok.bak and replacing."
      $existing = @()
    }
    if ($null -eq $existing) { $existing = @() }
    if ($existing -isnot [System.Array]) { $existing = @($existing) }
  }
  foreach ($provider in $existing | Where-Object { $_.vendor -ceq 'agent-host-copilotcli' }) {
    if (-not $provider.Contains('settings')) { continue }
    foreach ($oldName in $renames.Keys) {
      $prefix = "customendpoint/$oldName/"
      foreach ($id in @($provider.settings.Keys)) {
        if (-not $id.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
        $newId = "customendpoint/$($renames[$oldName])/$($id.Substring($prefix.Length))"
        $defaults = [ordered]@{ $newId = $provider.settings[$id] }
        $current = [ordered]@{}
        if ($provider.settings.Contains($newId)) { $current[$newId] = $provider.settings[$newId] }
        $provider.settings[$newId] = (Merge-ModelSettings $defaults $current)[$newId]
        $provider.settings.Remove($id)
      }
    }
  }
  $managedNames = @($ours | Where-Object { $_.vendor -ceq 'customendpoint' } | ForEach-Object { $_.name })
  $merged = @($existing | Where-Object {
    -not ($_.vendor -ceq 'customendpoint' -and
      ($_.name -clike 'BYOK *' -or $managedNames -ccontains $_.name))
  })
  $orderedOurs = @($ours | Where-Object { $_.vendor -ne 'customendpoint' }) +
    @($ours | Where-Object { $_.vendor -eq 'customendpoint' })
  foreach ($provider in $orderedOurs) {
    $previous = @($existing | Where-Object {
      $_.vendor -ceq $provider.vendor -and
        ($_.name -ceq $provider.name -or
          ($_.vendor -ceq 'customendpoint' -and $renames[[string]$_.name] -ceq $provider.name))
    } | Sort-Object { if ($_.name -ceq $provider.name) { 1 } else { 0 } })
    foreach ($current in $previous) {
      if ($provider.Contains('settings') -or $current.Contains('settings')) {
        $provider['settings'] = Merge-ModelSettings $provider.settings $current.settings
      }
      if ($provider.vendor -ceq 'customendpoint' -and $current.name -ceq $provider.name) {
        if ($current.apiType -cne $provider.apiType) {
          throw "Provider '$($provider.name)' has a different API type; merge it manually before rerunning."
        }
        $modelIds = @($provider.models | ForEach-Object { $_.id })
        $provider['models'] = @($provider.models) +
          @($current.models | Where-Object { $modelIds -cnotcontains $_.id })
        foreach ($property in $current.Keys) {
          if (-not $provider.Contains($property)) { $provider[$property] = $current[$property] }
        }
      }
    }
    if ($provider.vendor -eq 'agent-host-copilotcli' -and $previous.Count -gt 0) {
      $previous[0]['settings'] = $provider.settings
    } else {
      $merged += $provider
    }
  }
  ($merged | ConvertTo-Json -Depth 50 -AsArray) | Set-Content $path -Encoding utf8
  Write-Host "  chatLanguageModels.json: wrote $($merged.Count) provider block(s) -> $path"
}

function Merge-Settings([string]$userDir) {
  $desired = [ordered]@{}
  if (-not $SkipUtilityModels) {
    $desired['chat.utilityModel']      = $miniModelName
    $desired['chat.utilitySmallModel'] = $miniModelName
  }
  if (-not $SkipPrivacyLockdown) {
    $desired['telemetry.telemetryLevel']                       = 'off'
    $desired['update.mode']                                    = 'none'
    $desired['update.showReleaseNotes']                        = $false
    $desired['extensions.autoCheckUpdates']                    = $false
    $desired['extensions.autoUpdate']                          = $false
    $desired['workbench.enableExperiments']                    = $false
    $desired['workbench.settings.enableNaturalLanguageSearch'] = $false
    $desired['npm.fetchOnlinePackageInfo']                     = $false
    $desired['json.schemaDownload.enable']                     = $false
    $desired['redhat.telemetry.enabled']                       = $false
    $desired['github.copilot.enable']                          = @{ '*' = $false }
  }
  if ($desired.Count -eq 0) { Write-Host '  settings.json: nothing to write (both groups skipped).'; return }

  $path = Join-Path $userDir 'settings.json'
  $current = $null
  if (Test-Path $path) {
    Copy-Item $path "$path.byok.bak" -Force
    try {
      $current = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable -Depth 50 -IgnoreComments
    } catch {
      $frag = Join-Path $userDir 'byok.settings-fragment.json'
      ($desired | ConvertTo-Json -Depth 10) | Set-Content $frag -Encoding utf8
      Write-Warning "  settings.json has comments/trailing commas this script can't safely parse."
      Write-Warning "  Wrote the keys to merge by hand -> $frag (your settings.json was NOT modified)."
      return
    }
  }
  if ($null -eq $current) { $current = @{} }
  foreach ($k in $desired.Keys) { $current[$k] = $desired[$k] }
  ($current | ConvertTo-Json -Depth 50) | Set-Content $path -Encoding utf8
  Write-Host "  settings.json: merged $($desired.Count) key(s) -> $path"
}

Write-Host "BYOK VS Code installer - APIM host: $apimHost`n"
if ($SkipCliEnv) { Write-Host '  -SkipCliEnv is retained for compatibility; this installer only configures VS Code.' }

$userDirs = Get-VsCodeUserDirs
if ($userDirs.Count -eq 0) {
  Write-Warning 'No VS Code User folder found. Install VS Code (or pass -Insiders) then re-run.'
} else {
  foreach ($d in $userDirs) {
    Write-Host "VS Code User dir: $d"
    Merge-ChatLanguageModels $d
    Merge-Settings $d
  }
}

Write-Host @"

Done. Next steps:
  1. Reload VS Code (Command Palette -> 'Developer: Reload Window') so the BYOK models register.
  2. Press Ctrl+Shift+P (Cmd+Shift+P on macOS) and run 'Chat: Manage Language Models'.
  3. Right-click the 'BYOK Gateway' provider section header -> 'Update API Key'.
     Paste your key to save it in VS Code private secret storage.
     If your config uses BYOK-named provider sections, repeat this action for each header.
  4. Pick a 'BYOK ...' model in the chat model picker.

If chat returns 'invalid subscription key', repeat the header's 'Update API Key' action.
VS Code prefers its private secret storage over the key in the JSON file.

Re-running this installer is safe: it preserves unrelated providers and settings.
"@
