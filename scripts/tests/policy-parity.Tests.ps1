#requires -Version 7.0
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\..'

function Get-PolicyMetrics {
    param([string] $Policy)
    $source = [regex]::Replace((Get-Content -LiteralPath (Join-Path $root $Policy) -Raw), '(?s)<!--.*?-->', '')
    $fragments = @([regex]::Matches($source, '<include-fragment\s+fragment-id="([a-z0-9-]+)"\s*/>'))
    if ([regex]::Matches($source, '<include-fragment\b').Count -ne $fragments.Count) { throw "Unsupported fragment reference in $Policy." }
    foreach ($reference in $fragments) {
        $fragmentPath = Join-Path $root ('policies\fragments\' + $reference.Groups[1].Value + '.xml')
        [xml]$fragment = Get-Content -LiteralPath $fragmentPath -Raw
        if ($fragment.DocumentElement.Name -cne 'fragment' -or $fragment.SelectNodes('//include-fragment').Count) { throw "Invalid or nested fragment in $Policy." }
        $source += "`n" + $fragment.OuterXml
    }
    $metrics = @([regex]::Matches($source, '<emit-metric\b[^>]*\bname="([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    if (-not $metrics.Count) { throw "No metrics found in $Policy." }
    $metrics
}

$wizard = @(Get-PolicyMetrics 'policies\wizard-foundry-policy-fixed.xml')
$foundry = @(Get-PolicyMetrics 'policies\byok-foundry-policy.xml')
$missing = @($wizard | Where-Object { $_ -cnotin $foundry })
if ($missing.Count) { throw ('Wizard metrics missing from BYOK Foundry: ' + ($missing -join ', ')) }
Write-Output 'PASS: BYOK Foundry, including its routing fragment, covers every wizard metric.'

$jwt = @(Get-PolicyMetrics 'policies\byok-aoai-policy.xml')
$subkey = @(Get-PolicyMetrics 'policies\byok-aoai-policy-subkey.xml')
$drift = @(Compare-Object $jwt $subkey -CaseSensitive | Where-Object InputObject -cne 'copilot_byok_throttled')
if ($drift.Count) { throw ('AOAI JWT/subscription-key metric drift outside the existing throttle allowlist: ' + ($drift.InputObject -join ', ')) }
foreach ($policy in @('byok-foundry-policy', 'byok-foundry-policy-subkey', 'byok-aoai-policy', 'byok-aoai-policy-subkey')) {
    $metrics = @(Get-PolicyMetrics ('policies\' + $policy + '.xml'))
    foreach ($metric in @('copilot_byok_request', 'copilot_byok_auto_route', 'copilot_byok_classifier_tokens')) {
        if ($metric -cnotin $metrics) { throw "Routing metric $metric missing from $policy." }
    }
}
Write-Output 'PASS: AOAI auth-mode parity retains the existing throttle allowlist; all four consumers retain request, route and classifier-token metrics.'

$commercialFragment = Get-Content -LiteralPath (Join-Path $root 'policies\fragments\byok-commercial-backend-credential.xml') -Raw
$commercialPolicies = @{
  'policies\byok-foundry-policy.xml' = 'openai'
  'policies\byok-foundry-policy-subkey.xml' = 'openai'
  'policies\byok-anthropic-policy.xml' = 'anthropic'
  'policies\byok-anthropic-policy-subkey.xml' = 'anthropic'
}
foreach ($policy in $commercialPolicies.Keys) {
  $source = Get-Content -LiteralPath (Join-Path $root $policy) -Raw
  $include = '<include-fragment fragment-id="byok-commercial-backend-credential" />'
  if ([regex]::Matches($source, [regex]::Escape($include)).Count -ne 1 -or
      [regex]::Matches($source, 'byokCommercialErrorFormat[^\r\n]+value="' + $commercialPolicies[$policy] + '"').Count -ne 1 -or
      $source.Contains('commercialTokenResp')) { throw "Commercial credential logic was not consistently extracted from $policy." }
}
if ([regex]::Matches($commercialFragment, '<set-backend-service\s+backend-id="\{\{foundry-commercial-backend-id\}\}"\s*/>').Count -ne 1 -or
    $commercialFragment.Contains('<include-fragment') -or
    $commercialFragment.Contains('error_description') -or
    -not $commercialFragment.Contains('byokCommercialErrorFormat') -or
    -not $commercialFragment.Contains('CommercialTokenFederationFailed') -or
    -not $commercialFragment.Contains('CommercialTokenAcquisitionFailed')) { throw 'Commercial credential fragment changed its backend or route-specific failure contract.' }
Write-Output 'PASS: four deployed inference consumers share one commercial credential/backend fragment while retaining route-specific error formats.'
