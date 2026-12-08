#requires -Version 7.4
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1')

function Get-ApimPromptTelemetryTiers {
    param([string]$CatalogPath)
    $catalog = Read-ApimTierJson $CatalogPath Array
    if ($catalog.Count -lt 1 -or $catalog.Count -gt 50 -or
        @($catalog | Where-Object { $_.name -isnot [string] -or $_.name -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z' }).Count -or
        @($catalog.name | Sort-Object -Unique).Count -ne $catalog.Count) {
        throw 'Prompt telemetry requires 1-50 distinct canonical catalog tier names; unknown tiers are bucketed, never new metric dimensions.'
    }
    @($catalog.name)
}

function Assert-ApimPromptTelemetryBaseline {
    param([string]$Policy)
    $document = Read-ManualPolicyXmlDocument $Policy policies
    $forwards = @($document.SelectNodes('/policies/backend/retry/forward-request[@buffer-request-body="true"]'))
    if ($document.SelectNodes('//forward-request').Count -ne 1 -or $forwards.Count -ne 1 -or
        $document.SelectNodes('/policies/backend/*').Count -ne 1 -or
        $document.SelectNodes('//set-variable[starts-with(@name,"byokPrompt")] | //emit-metric[@namespace="copilot.byok.prompt"] | //set-header[@name="x-byok-client-file-context"]').Count -ne 0 -or
        [regex]::Matches($Policy, [regex]::Escape('<forward-request buffer-request-body="true" />')).Count -ne 1 -or
        [regex]::Matches($Policy, '</inbound>').Count -ne 1 -or [regex]::Matches($Policy, '<outbound>').Count -ne 1 -or
        [regex]::Matches($Policy, '<on-error>').Count -ne 1) {
        throw 'Prompt telemetry requires an uninstrumented Foundry inference policy with one buffered retry/forward path and explicit inbound/outbound/on-error sections.'
    }
}

function Assert-ApimPromptTelemetryUpgrade {
    param([string]$Before, [string]$After, [string[]]$TierNames)
    Assert-ApimPromptTelemetryBaseline $Before
    if ($TierNames.Count -lt 1 -or $TierNames.Count -gt 50 -or
        @($TierNames | Where-Object { $_ -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z' }).Count -or
        @($TierNames | Sort-Object -Unique).Count -ne $TierNames.Count) {
        throw 'The exact reviewed bounded tier allowlist is required.'
    }
    $document = Read-ManualPolicyXmlDocument $After policies
    $tierSetters = @($document.SelectNodes('//set-variable[@name="byokPromptTier"]'))
    if ($tierSetters.Count -ne 1) { throw 'The candidate must contain exactly one source-owned prompt tier selector.' }
    $configuration = [regex]::Matches($tierSetters[0].GetAttribute('value'), 'Convert\.FromBase64String\("([A-Za-z0-9+/=]+)"\)')
    if ($configuration.Count -ne 1) { throw 'The prompt tier selector has no unique encoded allowlist.' }
    $encoded = $configuration[0].Groups[1].Value
    $decoded = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($encoded)) |
        ConvertFrom-Json -NoEnumerate -ErrorAction Stop
    if ($decoded -isnot [array] -or $decoded.Count -ne $TierNames.Count) {
        throw 'The candidate prompt tier allowlist differs from the reviewed catalog.'
    }
    for ($index = 0; $index -lt $TierNames.Count; $index++) {
        if ($decoded[$index] -isnot [string] -or
            -not [string]::Equals($decoded[$index], $TierNames[$index], [StringComparison]::Ordinal)) {
            throw 'The candidate prompt tier allowlist differs from the reviewed catalog.'
        }
    }
    $root = Split-Path -Parent $PSScriptRoot
    $observer = (Get-Content -LiteralPath (Join-Path $root 'policies\fragments\byok-observe-token-tier.xml') -Raw).
        Replace('<fragment>', '').Replace('</fragment>', '').Trim().Replace('byokUsageTier', 'byokPromptObservedTier')
    $preparation = (Get-Content -LiteralPath (Join-Path $root 'policies\fragments\byok-prompt-telemetry-prepare.xml') -Raw).
        Replace('__BYOK_PROMPT_TIER_OBSERVER__', $observer).Replace('__BYOK_PROMPT_ALLOWED_TIERS__', $encoded)
    $expected = Read-ManualPolicyXmlDocument $preparation fragment
    $added = @($expected.SelectNodes('/fragment/*'))
    $inbound = @($document.SelectNodes('/policies/inbound/*'))
    if ($inbound.Count -lt $added.Count) { throw 'Prompt preparation is missing from the end of inbound.' }
    for ($index = 0; $index -lt $added.Count; $index++) {
        $actual = $inbound[$inbound.Count - $added.Count + $index]
        Assert-ManualPolicyXmlContent ('<fragment>' + $actual.OuterXml + '</fragment>') ('<fragment>' + $added[$index].OuterXml + '</fragment>') fragment
        $null = $actual.ParentNode.RemoveChild($actual)
    }
    foreach ($entry in @(
        @{name='dispatch';node=$document.SelectSingleNode('/policies/backend/retry/forward-request/preceding-sibling::*[1]')},
        @{name='dispatched';node=$document.SelectSingleNode('/policies/outbound/*[1]')},
        @{name='accepted';node=$document.SelectSingleNode('/policies/outbound/*[2]')},
        @{name='dispatched';node=$document.SelectSingleNode('/policies/on-error/*[1]')}
    )) {
        $actual = $entry.node
        if ($null -eq $actual) { throw ('Missing source-owned prompt ' + $entry.name + ' statement.') }
        $source = Get-Content -LiteralPath (Join-Path $root ('policies\fragments\byok-prompt-telemetry-' + $entry.name + '.xml')) -Raw
        Assert-ManualPolicyXmlContent ('<fragment>' + $actual.OuterXml + '</fragment>') $source fragment
        $null = $actual.ParentNode.RemoveChild($actual)
    }
    Assert-ManualPolicyXmlContent $document.OuterXml $Before policies
}

function Get-ApimPromptTelemetrySources {
    $root = Split-Path -Parent $PSScriptRoot
    @(
        'scripts\apim-prompt-telemetry.ps1', 'scripts\prepare-apim-prompt-telemetry.ps1',
        'scripts\prompt-telemetry-candidates.bicepparam', 'scripts\manual-policy-rollout-helpers.ps1',
        'scripts\apim-tier-consistency.ps1',
        'infra\modules\apim-prompt-telemetry.bicep', 'infra\modules\apim-prompt-telemetry-rollout.bicep',
        'infra\modules\apim-group-usage.bicep', 'infra\modules\apim-foundry-api.bicep',
        'infra\modules\apim-foundry-caller-rollout.bicep', 'infra\main.bicep',
        'infra\apim-prompt-telemetry.example.gov.bicepparam', 'policies\fragments\byok-observe-token-tier.xml',
        'policies\fragments\byok-prompt-telemetry-prepare.xml',
        'policies\fragments\byok-prompt-telemetry-dispatch.xml',
        'policies\fragments\byok-prompt-telemetry-dispatched.xml', 'policies\fragments\byok-prompt-telemetry-accepted.xml'
    ) | ForEach-Object {
        $path = Join-Path $root $_
        @{path=$path;sha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash}
    }
}
