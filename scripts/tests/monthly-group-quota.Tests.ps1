#requires -Version 7.0
[CmdletBinding()]
param([string] $BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\..'
. (Join-Path $PSScriptRoot 'caller-tier-rendering-helpers.ps1')
$directory = (New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('byok-monthly-quota-' + [guid]::NewGuid().ToString('N')))).FullName
$renderPath = Join-Path $directory 'render.json'
$templatePath = Join-Path $directory 'policies.json'
$creationTemplatePath = Join-Path $directory 'products.json'
$packagePath = Join-Path $directory 'package.json'
$sizing = Get-Content -LiteralPath (Join-Path $root 'infra\apim-monthly-token-sizing.example.json') -Raw | ConvertFrom-Json

function Assert-Condition {
  param([bool] $Condition, [string] $Message)
  if (-not $Condition) { throw $Message }
}

function Get-GroupCounterExpression {
  param([string] $Name)
  $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('byok:group-monthly-tokens:' + $Name.ToLowerInvariant()))
  return '@(System.Text.Encoding.UTF8.GetString(Convert.FromBase64String("' + $encoded + '")))'
}

function Get-GroupCommentLabel {
  param([string] $Name)
  Get-CallerTierCommentLabel $Name.ToLowerInvariant()
}

function Get-SizingDecimal {
  param([string] $Value)
  [decimal]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Assert-MonthlyGroupPolicy {
  param([Xml.XmlElement] $Node, [string] $Name, [long] $Quota)
  Assert-Condition ($null -ne $Node) "Missing monthly token policy for $Name."
  Assert-Condition ($Node.GetAttribute('token-quota') -ceq [string]$Quota) "Wrong monthly token amount for $Name."
  Assert-Condition ($Node.GetAttribute('token-quota-period') -ceq 'Monthly') "Missing explicit Monthly cadence for $Name."
  Assert-Condition ((Get-CallerMonthlyCounterExpression $Node) -ceq (Get-GroupCounterExpression $Name)) "Monthly counter is not the canonical group key for $Name."
  Assert-Condition ($Node.GetAttribute('estimate-prompt-tokens') -ceq 'true' -and -not $Node.HasAttribute('tokens-per-minute')) 'The group allowance must remain separate from individual TPM enforcement.'
  Assert-Condition ($Node.GetAttribute('remaining-quota-tokens-header-name') -ceq 'x-byok-group-monthly-tokens-remaining') 'Group quota reporting must not overwrite individual remaining-token headers.'
  $comment = $Node.SelectSingleNode('preceding-sibling::comment()[1]')
  Assert-Condition ($null -ne $comment -and $comment.Value.Contains('Pool ' + (Get-GroupCommentLabel $Name) + ';') -and
    $comment.Value.Contains($sizing.referenceId)) "Missing per-pool sizing reference for $Name."
  $provenance = if ($comment.Value.Contains('Seed:')) { $comment } else {
    $Node.OwnerDocument.SelectSingleNode('/fragment/choose/when[contains(@condition, "jwt")]/comment()[contains(., "Shared group monthly sizing;")]')
  }
  Assert-Condition ($null -ne $provenance -and
    $provenance.Value.Contains("$($sizing.assumptions.baselineDevelopers) devs x USD$($sizing.assumptions.usdPerDeveloperPerMonth) = USD$($sizing.calculation.baselineGroupBudgetUsd)/mo.") -and
    $provenance.Value.Contains("USD$($sizing.calculation.blendedUsdPerMillion)/M") -and
    $provenance.Value.Contains("seed $($sizing.calculation.baselineGroupTokenQuota)") -and
    $provenance.Value.Contains("N>0 devs x$($sizing.calculation.conservativeTokensPerDeveloper) shared tokens/mo") -and
    $provenance.Value.Contains('not EA or a USD cap') -and
    $provenance.Value.Contains('deploy native+JWT together')) "Missing or stale sizing provenance for $Name."
}

function Get-TierBranch {
  param([Xml.XmlDocument] $Policy, [string] $Name)
  $condition = '@((string)context.Variables["byokCallerTier"] == "' + $Name + '")'
  $branches = @($Policy.SelectNodes('/fragment/choose/when[contains(@condition, "jwt")]/choose[2]/when') |
    Where-Object { $_.GetAttribute('condition') -ceq $condition })
  Assert-Condition ($branches.Count -eq 1) "Expected exactly one JWT branch for $Name."
  return $branches[0]
}

try {
  Assert-Condition ($sizing.schemaVersion -eq 1 -and $sizing.referenceId -cmatch '\A[a-z0-9]+(?:[.-][a-z0-9]+)*\z') 'The sizing reference must be versioned and safe for XML comments.'
  Assert-Condition ($sizing.quote.currency -ceq 'USD' -and $sizing.quote.unitOfMeasure -ceq '1M' -and
    $sizing.quote.pricingType -ceq 'Synthetic' -and $sizing.quote.customerEaPricesVerified -eq $false -and
    $sizing.quote.source -ceq 'Synthetic example - not a verified price quote' -and
    $sizing.quote.sourceUrl -ceq 'https://example.invalid/pricing') 'Do not mislabel synthetic example rates as verified retail or EA pricing.'
  $inputShare = [decimal]$sizing.assumptions.inputPercentOfTotalTokens / 100
  $outputShare = [decimal]$sizing.assumptions.outputPercentOfTotalTokens / 100
  $cachedShare = [decimal]$sizing.assumptions.cachedPercentOfInputTokens / 100
  Assert-Condition ($inputShare + $outputShare -eq 1 -and $cachedShare -ge 0 -and $cachedShare -le 1) 'Token mix must total 100%; cached input is a subset of input.'
  $blended = $inputShare * ((1 - $cachedShare) * (Get-SizingDecimal $sizing.quote.meters.uncachedInput.usdPerMillion) +
    $cachedShare * (Get-SizingDecimal $sizing.quote.meters.cachedInput.usdPerMillion)) +
    $outputShare * (Get-SizingDecimal $sizing.quote.meters.output.usdPerMillion)
  $budget = $sizing.assumptions.baselineDevelopers * (Get-SizingDecimal $sizing.assumptions.usdPerDeveloperPerMonth)
  $theoretical = [math]::Floor($budget / $blended * [decimal]1000000)
  $seedCost = [decimal]$sizing.calculation.baselineGroupTokenQuota / 1000000 * $blended
  Assert-Condition ($blended -eq (Get-SizingDecimal $sizing.calculation.blendedUsdPerMillion) -and
    $budget -eq (Get-SizingDecimal $sizing.calculation.baselineGroupBudgetUsd) -and
    $theoretical -eq $sizing.calculation.theoreticalBaselineTokens -and
    [math]::Round($theoretical / [decimal]1000000, 2) -eq (Get-SizingDecimal $sizing.calculation.theoreticalBaselineMillionsDisplay) -and
    $sizing.calculation.baselineGroupTokenQuota -eq $sizing.assumptions.baselineDevelopers * $sizing.calculation.conservativeTokensPerDeveloper -and
    $sizing.calculation.baselineGroupTokenQuota -le $theoretical -and
    $seedCost -eq (Get-SizingDecimal $sizing.calculation.baselineEstimatedGroupCostUsd) -and
    $seedCost / $sizing.assumptions.baselineDevelopers -eq (Get-SizingDecimal $sizing.calculation.baselineEstimatedCostPerDeveloperUsd)) 'Pricing assumptions, displayed math and conservative token seed drifted apart.'
  Write-Output 'PASS: explicit synthetic input/output/cache rates, planning inputs and conservative sizing math agree.'
  foreach ($build in @(
    @{ command = 'build-params'; source = Join-Path $PSScriptRoot 'monthly-group-quota-render.bicepparam'; output = $renderPath },
    @{ command = 'build'; source = Join-Path $root 'infra\modules\apim-product-policies.bicep'; output = $templatePath },
    @{ command = 'build'; source = Join-Path $root 'infra\modules\apim-products.bicep'; output = $creationTemplatePath },
    @{ command = 'build-params'; source = Join-Path $root 'samples\byok-proxy\caller-policies.bicepparam'; output = $packagePath }
  )) {
    $diagnostics = & $BicepExecutable $build.command $build.source --outfile $build.output 2>&1
    Assert-Condition ($LASTEXITCODE -eq 0) "Monthly quota compilation failed: $($diagnostics -join [Environment]::NewLine)"
  }
  $fixtures = (Get-Content -LiteralPath $renderPath -Raw | ConvertFrom-Json -Depth 100).parameters
  $catalog = Get-Content -LiteralPath (Join-Path $root 'infra\apim-tier-catalog.example.json') -Raw | ConvertFrom-Json
  [xml]$jwtPolicy = $fixtures.jwtPolicy.value
  $groupKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  Assert-Condition ($catalog.Count -eq 7 -and $fixtures.nativePolicies.value.Count -eq 7 -and $fixtures.jwtTiers.value.Count -eq 6) 'Preserve seven synthetic native tiers while projecting only the six explicitly mapped JWT tiers.'
  Assert-Condition (@($fixtures.jwtTiers.value | Where-Object name -CEQ 'byok-agentic').Count -eq 0) 'Native-only Agentic must not become an implicit JWT tier.'
  foreach ($tier in $catalog) {
    $native = @($fixtures.nativePolicies.value | Where-Object name -CEQ $tier.name)
    Assert-Condition ($native.Count -eq 1) "Missing native policy for $($tier.name)."
    [xml]$nativePolicy = $native[0].policy
    $limits = @(@('rate-limit-by-key', 'calls', 'callsPerMinute'), @('azure-openai-token-limit', 'tokens-per-minute', 'tokensPerMinute'), @('quota-by-key', 'calls', 'monthlyCallQuota'))
    foreach ($limit in $limits) {
      $node = $nativePolicy.SelectSingleNode('/policies/inbound/' + $limit[0])
      Assert-Condition ($node.GetAttribute($limit[1]) -ceq [string]$tier.($limit[2]) -and
        $node.GetAttribute('counter-key') -ceq '@(context.Subscription.Id)') "Native individual limit changed for $($tier.name)."
    }
    Assert-Condition ($nativePolicy.SelectSingleNode('/policies/inbound/rate-limit-by-key').GetAttribute('renewal-period') -ceq '60' -and
      $nativePolicy.SelectSingleNode('/policies/inbound/rate-limit-by-key').GetAttribute('increment-condition') -ceq '@(context.Response.StatusCode == 200)' -and
      $nativePolicy.SelectSingleNode('/policies/inbound/quota-by-key').GetAttribute('renewal-period') -ceq '2592000') 'Native individual accounting windows or successful-call increments changed.'
    $groupPolicy = $nativePolicy.SelectSingleNode('/policies/inbound/llm-token-limit')
    $isGroup = $null -ne $tier.monthlyGroupTokenQuota
    if ($isGroup) {
      Assert-Condition (($tier.monthlyGroupTokenQuota -is [int] -or $tier.monthlyGroupTokenQuota -is [long]) -and
        $tier.monthlyGroupTokenQuota -ge 1 -and $tier.monthlyGroupTokenQuota -le [int]::MaxValue -and
        $nativePolicy.SelectNodes('//llm-token-limit').Count -eq 1) 'Every explicitly capped product requires exactly one independently configured positive monthly pool.'
      Assert-MonthlyGroupPolicy $groupPolicy $tier.name $tier.monthlyGroupTokenQuota
      Assert-Condition ($groupKeys.Add($groupPolicy.GetAttribute('counter-key'))) 'Distinct named groups must never share a monthly pool.'
    } else {
      Assert-Condition ($nativePolicy.SelectNodes('//llm-token-limit').Count -eq 0) 'An uncapped native product must not acquire a monthly pool.'
    }
    if ($tier.name -ceq 'byok-agentic') { continue }
    $branch = Get-TierBranch $jwtPolicy $tier.name
    Assert-Condition ($branch.SelectSingleNode('preceding-sibling::comment()[1]').Value -ceq
      (' Tier/group: ' + (Get-CallerTierMappedLabel $fixtures.jwtTiering.value $tier.name) + ' ')) "Missing searchable tier/group label for $($tier.name)."
    foreach ($limit in $limits) {
      $node = $branch.SelectSingleNode($limit[0])
      Assert-Condition ($node.GetAttribute($limit[1]) -ceq [string]$tier.($limit[2]) -and
        $node.GetAttribute('counter-key') -ceq '@((string)context.Variables["callerPrincipalKey"])') "JWT individual limit changed for $($tier.name)."
    }
    if ($isGroup) {
      $jwtGroupPolicy = $branch.SelectSingleNode('llm-token-limit')
      Assert-MonthlyGroupPolicy $jwtGroupPolicy $tier.name $tier.monthlyGroupTokenQuota
      Assert-Condition ((Get-CallerMonthlyCounterExpression $jwtGroupPolicy) -ceq $groupPolicy.GetAttribute('counter-key')) 'Native and JWT access must use the same group counter.'
    } else {
      Assert-Condition ($branch.SelectNodes('llm-token-limit').Count -eq 0) 'An uncapped JWT tier must not acquire a monthly pool.'
    }
  }
  Assert-Condition ($groupKeys.Count -eq 6 -and $jwtPolicy.SelectNodes('//llm-token-limit').Count -eq 6 -and
    $jwtPolicy.SelectNodes('/fragment/choose/when[contains(@condition, "jwt")]/choose[2]/when/llm-token-limit').Count -eq 6 -and
    $jwtPolicy.SelectNodes('/fragment/set-variable[@name="byokCallerAccountingApplied"]').Count -eq 1 -and
    $jwtPolicy.SelectNodes('//include-fragment').Count -eq 0) 'Group quota must execute only in the selected JWT tier, never again on the native-accounting path.'
  [xml]$uppercasePolicy = '<fragment>' + $fixtures.canonicalUppercasePolicy.value + '</fragment>'
  Assert-MonthlyGroupPolicy ($uppercasePolicy.SelectSingleNode('/fragment/llm-token-limit')) 'byok-group-one-std' 90000000
  [xml]$commentSafePolicy = '<fragment>' + $fixtures.commentSafePolicy.value + '</fragment>'
  Assert-MonthlyGroupPolicy ($commentSafePolicy.SelectSingleNode('/fragment/llm-token-limit')) 'byok-group--example--pw' 90000000
  foreach ($name in @('byok-standard','byok-power')) {
    Assert-MonthlyGroupPolicy ((Get-TierBranch $jwtPolicy $name).SelectSingleNode('llm-token-limit')) $name 2000000
  }
  foreach ($native in $fixtures.uncappedLegacyNativePolicies.value) {
    [xml]$uncapped = $native.policy
    Assert-Condition ($uncapped.SelectNodes('//llm-token-limit').Count -eq 0) 'Absent legacy quotas must remain uncapped on native products.'
  }
  [xml]$uncappedJwt = $fixtures.uncappedLegacyJwtPolicy.value
  foreach ($name in @('byok-standard','byok-power')) {
    Assert-Condition ((Get-TierBranch $uncappedJwt $name).SelectNodes('llm-token-limit').Count -eq 0) 'Absent legacy quotas must remain uncapped on JWT branches.'
  }
  [xml]$legacyOverrideNative = $fixtures.legacyOverrideNativePolicy.value
  [xml]$legacyOverrideJwt = $fixtures.legacyOverrideJwtPolicy.value
  Assert-MonthlyGroupPolicy ($legacyOverrideNative.SelectSingleNode('/policies/inbound/llm-token-limit')) 'byok-standard' 27000000
  Assert-MonthlyGroupPolicy ((Get-TierBranch $legacyOverrideJwt 'byok-standard').SelectSingleNode('llm-token-limit')) 'byok-standard' 27000000
  Assert-MonthlyGroupPolicy ((Get-TierBranch $legacyOverrideJwt 'byok-power').SelectSingleNode('llm-token-limit')) 'byok-power' 2000000
  Write-Output 'PASS: six distinct synthetic native/JWT pools, explicit example ceilings, independent overrides, absent-quota compatibility and unchanged personal limits.'

  [xml]$stagedPolicy = $fixtures.stagedOktaPolicy.value
  $stagedConfiguration = $fixtures.stagedOktaConfiguration.value
  Assert-Condition ($stagedConfiguration.entra.mappings.Count -eq 2 -and $stagedConfiguration.okta.mappings.Count -eq 6 -and
    $fixtures.stagedOktaCatalog.value.Count -eq 6) 'The staged synthetic rollout must preserve legacy Entra and enable four named examples alongside Standard/Power.'
  Assert-Condition ($stagedPolicy.SelectNodes('//llm-token-limit').Count -eq 0 -and
    @($fixtures.stagedOktaCatalog.value | Where-Object { $null -ne $_.monthlyGroupTokenQuota }).Count -eq 0) 'Disabling monthly activation must remove every group monthly limiter without changing the stored catalog.'
  foreach ($tier in $fixtures.stagedOktaCatalog.value) {
    $original = @($catalog | Where-Object name -CEQ $tier.name)[0]
    $branch = Get-TierBranch $stagedPolicy $tier.name
    if ($tier.name.StartsWith('byok-group-', [StringComparison]::Ordinal)) {
      Assert-Condition ($branch.SelectSingleNode('preceding-sibling::comment()[1]').Value -ceq
        " Tier/group: $($original.displayName) ") "Named group label lost its exact directory spelling for $($tier.name)."
    }
    foreach ($limit in $limits) {
      $node = $branch.SelectSingleNode($limit[0])
      Assert-Condition ($node.GetAttribute($limit[1]) -ceq [string]$original.($limit[2]) -and
        $node.GetAttribute('counter-key') -ceq '@((string)context.Variables["callerPrincipalKey"])') "Staged JWT admission changed individual limits or counter identity for $($tier.name)."
    }
    Assert-Condition ($branch.SelectSingleNode('rate-limit-by-key').GetAttribute('renewal-period') -ceq '60' -and
      $branch.SelectSingleNode('quota-by-key').GetAttribute('renewal-period') -ceq '2592000') 'Staged JWT admission changed individual accounting windows.'
  }
  Assert-Condition (@($stagedConfiguration.okta.mappings | Where-Object { $_.claimValue -ceq 'BYOK-GROUP-UNMAPPED' -or $_.tier -ceq 'byok-agentic' }).Count -eq 0) 'Unmapped groups and native-only Agentic must not become JWT tiers.'
  $stagedBytes = [Text.Encoding]::UTF8.GetByteCount($fixtures.stagedOktaPolicy.value.Replace('{{', '{{' + ('p' * 32)))
  Assert-Condition ($stagedBytes -le 131072) "The staged caller policy exceeds its 128 KiB budget: $stagedBytes bytes."
  Write-Output "PASS: staged six-tier example admission preserves per-user limits, keeps Entra legacy-only and renders no monthly pools ($stagedBytes UTF-8 bytes)."

  [xml]$overrideNative = $fixtures.overrideNativePolicy.value
  [xml]$overrideJwt = $fixtures.overrideJwtPolicy.value
  Assert-MonthlyGroupPolicy ($overrideNative.SelectSingleNode('/policies/inbound/llm-token-limit')) 'byok-group-one-std' 80000000
  foreach ($tier in $fixtures.overrideJwtTiers.value) {
    $original = @($fixtures.jwtTiers.value | Where-Object name -CEQ $tier.name)[0]
    foreach ($property in @('callsPerMinute', 'tokensPerMinute', 'monthlyCallQuota', 'monthlyGroupTokenQuota')) {
      $expected = if ($tier.name -ceq 'byok-group-one-std' -and $property -ceq 'monthlyGroupTokenQuota') { 80000000 } else { $original.$property }
      Assert-Condition ($tier.$property -eq $expected) 'An individual monthly group edit changed another tier or per-developer limit.'
    }
    if ($tier.name.StartsWith('byok-group-', [StringComparison]::Ordinal)) {
      $branch = Get-TierBranch $overrideJwt $tier.name
      Assert-MonthlyGroupPolicy ($branch.SelectSingleNode('llm-token-limit')) $tier.name $tier.monthlyGroupTokenQuota
    }
  }
  Write-Output 'PASS: changing one group allowance changes native/JWT ceilings together without resetting its key or affecting another group.'

  $package = (Get-Content -LiteralPath $packagePath -Raw | ConvertFrom-Json -Depth 100).parameters.callerPackage.value
  $branches = foreach ($tier in $fixtures.jwtTiers.value) {
    $branch = $package.tiering.branchTemplate.Replace('__BYOK_TIER_NAME_LITERAL__', (ConvertTo-CallerTierXmlLiteral $tier.name)).
      Replace('__BYOK_TIER_GROUP_LABEL__', (Get-CallerTierMappedLabel $fixtures.jwtTiering.value $tier.name)).
      Replace('{{jwt-calls-per-minute}}', [string]$tier.callsPerMinute).Replace('{{jwt-tokens-per-minute}}', [string]$tier.tokensPerMinute).
      Replace('{{jwt-monthly-call-quota}}', [string]$tier.monthlyCallQuota)
    if ($null -ne $tier.monthlyGroupTokenQuota) {
      $groupKey = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('byok:group-monthly-tokens:' + $tier.name.ToLowerInvariant()))
      $monthly = $package.tiering.groupMonthlyTokenQuotaTemplate.Replace('__BYOK_GROUP_COUNTER_KEY__', $groupKey).
        Replace('__BYOK_GROUP_TOKEN_QUOTA__', [string]$tier.monthlyGroupTokenQuota).
        Replace('__BYOK_GROUP_NAME__', (Get-GroupCommentLabel $tier.name))
      $branch = $branch.Replace('</when>', $monthly + '</when>')
    }
    $branch
  }
  $packaged = $package.tiering.policyTemplate.Replace('__BYOK_JWT_TIERING_CONFIG__', $fixtures.jwtConfiguration.value).
    Replace('__BYOK_JWT_TIER_BRANCHES__', ($branches -join ''))
  Assert-Condition ($packaged -ceq $fixtures.jwtPolicy.value -and $packaged -cnotmatch '__BYOK_') 'External package composition must exactly match the Bicep monthly-group renderer.'
  $bytes = [Text.Encoding]::UTF8.GetByteCount($packaged.Replace('{{', '{{' + ('p' * 32)))
  Assert-Condition ($bytes -le 131072) "The full customer group policy exceeds the reviewed 128 KiB caller-limits budget: $bytes bytes."
  Write-Output "PASS: external package exactly matches the full synthetic renderer ($bytes UTF-8 bytes with a maximum namespace prefix)."

  $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json -Depth 100
  $managed = @($template.resources.PSObject.Properties.Value | Where-Object { $_.existing -ne $true })
  Assert-Condition ($managed.Count -eq 1 -and $managed[0].type -ceq 'Microsoft.ApiManagement/service/products/policies' -and
    $managed[0].copy.mode -ceq 'serial' -and $managed[0].copy.batchSize -eq 1) 'Existing-product limit updates may own only serialized product policies, never products, subscriptions or API links.'
  $creationTemplate = Get-Content -LiteralPath $creationTemplatePath -Raw | ConvertFrom-Json -Depth 100
  $creationPolicies = @($creationTemplate.resources.PSObject.Properties.Value |
    Where-Object type -CEQ 'Microsoft.ApiManagement/service/products/policies')
  Assert-Condition ($creationPolicies.Count -eq 1 -and $managed[0].properties.format -ceq 'xml' -and
    $creationPolicies[0].properties.format -ceq 'xml') 'Both native deployment surfaces must submit entity-encoded policy XML as xml; rawxml double-escapes monthly C# counter expressions.'
  $tierDefinitions = @($template.definitions.PSObject.Properties.Value | Where-Object { $null -ne $_.properties.monthlyGroupTokenQuota })
  Assert-Condition ($tierDefinitions.Count -ge 1) 'The native policy-only input must retain its typed monthly quota.'
  foreach ($definition in $tierDefinitions) {
    $quota = $definition.properties.monthlyGroupTokenQuota
    Assert-Condition ($quota.type -ceq 'int' -and $quota.minValue -eq 1 -and $quota.maxValue -eq [int]::MaxValue) 'Monthly quota inputs must reject noninteger, zero, negative and oversized values.'
  }
  Write-Output 'PASS: both native deployment surfaces use encoded XML; policy-only updates cannot recreate administrator subscriptions and monthly inputs retain positive-integer bounds.'
} finally {
  foreach ($path in @($renderPath, $templatePath, $creationTemplatePath, $packagePath)) {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
  }
  Remove-Item -LiteralPath $directory -Force
}
