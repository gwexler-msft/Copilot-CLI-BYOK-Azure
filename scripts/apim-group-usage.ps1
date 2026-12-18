#requires -Version 7.4
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1')

function ConvertTo-ApimUsageUtc {
    param($Value)
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) { return ([DateTimeOffset]$Value).ToUniversalTime() }
    if ($Value -isnot [string] -or $Value -cnotmatch '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z') {
        throw 'Usage timestamps require an explicit UTC offset.'
    }
    [DateTimeOffset]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
}

function Get-ApimUsageCount {
    param($Value, [switch]$Positive)
    if ($Value -isnot [ValueType] -or $Value -is [bool]) { throw 'Usage counts must be finite nonnegative JSON numbers.' }
    $number = [decimal]0
    if (-not [decimal]::TryParse([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture),
        [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or
        $number -lt 0 -or $number -gt [decimal]9007199254740991 -or $number -ne [decimal]::Truncate($number) -or ($Positive -and $number -eq 0)) {
        throw 'Usage counts must be exact nonnegative integers within the metric precision range.'
    }
    [long]$number
}

function Read-ApimGroupUsageInputs {
    param([string]$CatalogPath, [string]$PricingPath)
    $CatalogPath = (Resolve-Path -LiteralPath $CatalogPath -ErrorAction Stop).ProviderPath
    $PricingPath = (Resolve-Path -LiteralPath $PricingPath -ErrorAction Stop).ProviderPath
    $queryPath = Join-Path $PSScriptRoot '..\monitoring\kql\monthly-group-token-usage.kql'
    $paths = @($CatalogPath,$PricingPath,$queryPath,(Join-Path $PSScriptRoot 'apim-group-usage.ps1'),
        (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1'),(Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1'))
    $hashes = @($paths | ForEach-Object { @{path=$_;sha256=(Get-FileHash -LiteralPath $_ -Algorithm SHA256 -ErrorAction Stop).Hash} })
    $catalog = Read-ApimTierJson $CatalogPath -RootKind Array
    $pricing = Read-ApimTierJson $PricingPath
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($tier in $catalog) {
        if ($tier.name -isnot [string] -or $tier.name -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z' -or -not $names.Add($tier.name)) {
            throw 'Usage reporting requires unique canonical catalog tier IDs.'
        }
        if (@(Get-ApimTierMonthlyPools @($tier)).Count -eq 0) { continue }
        if ($tier.displayName -isnot [string] -or [string]::IsNullOrWhiteSpace($tier.displayName) -or
            ($tier.monthlyGroupTokenQuota -isnot [int] -and $tier.monthlyGroupTokenQuota -isnot [long]) -or
            $tier.monthlyGroupTokenQuota -lt 1 -or $tier.monthlyGroupTokenQuota -gt [int]::MaxValue) {
            throw 'Every selected monthly pool needs a display name and positive catalog monthly token allowance.'
        }
    }
    $groups = @(Get-ApimTierMonthlyPools $catalog)
    if (-not $groups.Count) { throw 'No supported monthly pools were found in the catalog.' }
    if (($pricing.schemaVersion -isnot [int] -and $pricing.schemaVersion -isnot [long]) -or $pricing.schemaVersion -ne 1 -or
        $pricing.referenceId -isnot [string] -or [string]::IsNullOrWhiteSpace($pricing.referenceId) -or
        $pricing.quote.currency -cne 'USD' -or $pricing.quote.unitOfMeasure -cne '1M' -or
        $pricing.quote.customerEaPricesVerified -isnot [bool]) { throw 'The published USD-per-million pricing reference is incomplete.' }
    foreach($field in @('modelDeployment','contextBand','armRegionName','skuFamily','source')){
        if($pricing.quote[$field] -isnot [string] -or [string]::IsNullOrWhiteSpace($pricing.quote[$field])){
            throw 'Pricing provenance requires an explicit model, context, region, SKU, source and effective date.'
        }
        $pricing.quote.effectiveStartDateUtc=(ConvertTo-ApimUsageUtc $pricing.quote.effectiveStartDateUtc).ToString('o')
    }
    $rates = @{}
    foreach ($kind in @('uncachedInput','output')) {
        $rate = [decimal]0
        if ($pricing.quote.meters[$kind].usdPerMillion -isnot [string] -or
            -not [decimal]::TryParse($pricing.quote.meters[$kind].usdPerMillion,
                [Globalization.NumberStyles]::AllowDecimalPoint, [Globalization.CultureInfo]::InvariantCulture, [ref]$rate) -or $rate -lt 0) {
            throw 'Reference token prices must be explicit nonnegative invariant decimal strings.'
        }
        $rates[$kind] = $rate
    }
    @{catalog=$catalog;groups=$groups;pricing=$pricing;rates=$rates;sourceHashes=$hashes;queryTemplate=(Get-Content -LiteralPath $queryPath -Raw -ErrorAction Stop)}
}

function New-ApimGroupUsageQuery {
    param($Inputs, [string]$Month, $AsOfUtc, [string]$AppInsightsResourceId, [string]$GatewayRole)
    if ($Month -cnotmatch '\A\d{4}-(?:0[1-9]|1[0-2])\z' -or
        $AppInsightsResourceId -cnotmatch '\A/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/[Mm]icrosoft\.[Ii]nsights/components/[A-Za-z0-9._()-]+\z' -or
        [string]::IsNullOrWhiteSpace($GatewayRole) -or $GatewayRole.Length -gt 256 -or $GatewayRole -match '[\x00-\x1f]') {
        throw 'Set the UTC month, exact Application Insights resource ID and gateway telemetry role.'
    }
    $from = [DateTimeOffset]::ParseExact($Month+'-01T00:00:00Z', "yyyy-MM-dd'T'HH:mm:ss'Z'",
        [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
    $until = ConvertTo-ApimUsageUtc $AsOfUtc
    if ($until -gt [DateTimeOffset]::UtcNow) { throw 'Usage reporting does not accept a future as-of time.' }
    if ($until -le $from) { throw 'The requested month has no historical reporting interval.' }
    if ($until -gt $from.AddMonths(1)) { $until=$from.AddMonths(1) }
    $substitutions = @{
        __BYOK_FROM_UTC__=$from.UtcDateTime.ToString('o')
        __BYOK_UNTIL_UTC__=$until.UtcDateTime.ToString('o')
        __BYOK_INSIGHTS_ID__=(ConvertTo-Json -InputObject $AppInsightsResourceId -Compress)
        __BYOK_GATEWAY_ROLE__=(ConvertTo-Json -InputObject $GatewayRole -Compress)
    }
    $query = $Inputs.queryTemplate
    foreach ($key in $substitutions.Keys) {
        if ([regex]::Matches($query,[regex]::Escape($key)).Count -ne 1) { throw 'The usage query template has missing or duplicate scope placeholders.' }
        $query=$query.Replace($key,$substitutions[$key])
    }
    if ($query -cmatch '__BYOK_') { throw 'The usage query has unresolved scope placeholders.' }
    @{query=$query;fromUtc=$from;untilUtc=$until;appInsightsResourceId=$AppInsightsResourceId;gatewayRole=$GatewayRole}
}

function Invoke-ApimGroupUsageQuery {
    param($Context, [guid]$WorkspaceId, $Query)
    $endpoint = switch -CaseSensitive ($Context.target.cloudName) {
        'AzureCloud' { 'https://api.loganalytics.io' }
        'AzureUSGovernment' { 'https://api.loganalytics.us' }
        default { throw 'Unsupported usage-query cloud.' }
    }
    if ($WorkspaceId -eq [guid]::Empty -or $Context.queryEndpoint -cne $endpoint -or [string]::IsNullOrWhiteSpace($Query.query)) {
        throw 'The usage query requires the exact cloud endpoint, workspace and rendered query.'
    }
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, ($endpoint+'/v1/workspaces/'+$WorkspaceId.ToString()+'/query'))
    $request.Content = [Net.Http.StringContent]::new((ConvertTo-Json -InputObject @{query=$Query.query} -Compress),[Text.Encoding]::UTF8,'application/json')
    try {
        $response=$Context.client.SendAsync($request).GetAwaiter().GetResult()
        try {
            if ([int]$response.StatusCode -ne 200) { throw "Read-only usage query failed with HTTP $([int]$response.StatusCode); response suppressed and no retry made." }
            $text=$response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            try {
                $jsonDocument=[Text.Json.JsonDocument]::Parse($text)
                $jsonDocument.Dispose()
            } catch [Text.Json.JsonException] { throw 'The usage query returned malformed JSON; raw response suppressed.' }
            $result=ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 -ErrorAction Stop
            return $result
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function ConvertFrom-ApimGroupUsageResult {
    param($Result, $Query)
    $columns=@('Tier','Model','Metric','Tokens','InvalidValues','MetricRows','FirstSeenUtc','LastSeenUtc')
    $types=@('string','string','string','real','long','long','datetime','datetime')
    if ($Result -isnot [Collections.IDictionary] -or $Result.error -or
        $Result.tables -isnot [array] -or $Result.tables.Count -ne 1 -or
        (ConvertTo-Json -InputObject @($Result.tables[0].columns.name) -Compress) -cne (ConvertTo-Json -InputObject $columns -Compress) -or
        (ConvertTo-Json -InputObject @($Result.tables[0].columns.type) -Compress) -cne (ConvertTo-Json -InputObject $types -Compress) -or
        $Result.tables[0].rows -isnot [array]) { throw 'The usage query is partial or has an unexpected metric schema.' }
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $rows=[Collections.Generic.List[object]]::new()
    foreach ($row in $Result.tables[0].rows) {
        if ($row -isnot [array] -or $row.Count -ne $columns.Count -or $row[0] -isnot [string] -or $row[1] -isnot [string] -or
            $row[2] -cnotin @('Prompt Tokens','Completion Tokens') -or $row[0].Length -gt 256 -or $row[1].Length -gt 256) {
            throw 'Usage data contains an invalid tier/model/metric row.'
        }
        $key=ConvertTo-Json -InputObject @($row[0],$row[1],$row[2]) -Compress
        if (-not $seen.Add($key)) { throw 'Usage data contains duplicate aggregate rows.' }
        $tokens=Get-ApimUsageCount $row[3]
        if ((Get-ApimUsageCount $row[4]) -ne 0) { throw 'Telemetry contains null, fractional, negative or nonfinite token measurements.' }
        $points=Get-ApimUsageCount $row[5] -Positive
        $first=ConvertTo-ApimUsageUtc $row[6]; $last=ConvertTo-ApimUsageUtc $row[7]
        if ($first -lt $Query.fromUtc -or $last -lt $first -or $last -ge $Query.untilUtc) { throw 'Usage timestamps are outside the exact reporting interval.' }
        $rows.Add(@{tier=$row[0];model=$row[1];metric=$row[2];tokens=$tokens;metricRows=$points;firstUtc=$first;lastUtc=$last})
    }
    return ,$rows.ToArray()
}

function Get-ApimUsageSubtotal {
    param([object[]]$Rows, $Rates)
    $inputRows=@($Rows | Where-Object metric -CEQ 'Prompt Tokens')
    $outputRows=@($Rows | Where-Object metric -CEQ 'Completion Tokens')
    $inputTokens=[decimal]0; $outputTokens=[decimal]0
    foreach ($row in $inputRows) { $inputTokens += $row.tokens }
    foreach ($row in $outputRows) { $outputTokens += $row.tokens }
    $models=@($Rows | ForEach-Object model | Sort-Object -Unique -CaseSensitive)
    $complete=$Rows.Count -gt 0
    foreach ($model in $models) {
        if (@($inputRows | Where-Object model -CEQ $model).Count -ne 1 -or
            @($outputRows | Where-Object model -CEQ $model).Count -ne 1) { $complete=$false }
    }
    @{
        metricRows=($Rows | Measure-Object metricRows -Sum).Sum
        firstObservationUtc=$(if($Rows.Count){($Rows | Sort-Object firstUtc | Select-Object -First 1).firstUtc.ToString('o')}else{$null})
        lastObservationUtc=$(if($Rows.Count){($Rows | Sort-Object lastUtc | Select-Object -Last 1).lastUtc.ToString('o')}else{$null})
        observedInputTokens=$(if($inputRows.Count){$inputTokens}else{$null})
        observedOutputTokens=$(if($outputRows.Count){$outputTokens}else{$null})
        observedTokens=$(if($Rows.Count){$inputTokens+$outputTokens}else{$null})
        hasBothMetricsForEachModel=$complete
        referenceEquivalentUsd=$(if($complete){(([decimal]$inputTokens)*$Rates.uncachedInput+([decimal]$outputTokens)*$Rates.output)/[decimal]1000000}else{$null})
    }
}

function Get-ApimGroupUsageReport {
    param($Inputs, $Query, [object[]]$Rows, $Target, [guid]$WorkspaceId)
    $groups=[Collections.Generic.List[object]]::new()
    $groupNames=@($Inputs.groups.name)
    $outside=@($Rows | Where-Object { $_.tier -cnotin $groupNames })
    $partial=0
    foreach ($tier in $Inputs.groups) {
        $data=@($Rows | Where-Object tier -CEQ $tier.name)
        $subtotal=Get-ApimUsageSubtotal $data $Inputs.rates
        $status=if(-not $data.Count){'NoData'}elseif(-not $subtotal.hasBothMetricsForEachModel){$partial++;'Partial'}else{'Observed'}
        $models=@(foreach($model in @($data | ForEach-Object model | Sort-Object -Unique -CaseSensitive)) {
            $safeModel=if($model -cmatch '\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z'){$model}else{Get-ApimTierTextHash $model}
            @{model=$safeModel;usage=(Get-ApimUsageSubtotal @($data | Where-Object model -CEQ $model) $Inputs.rates)}
        })
        $groups.Add([ordered]@{
            tier=$tier.name;groupName=$tier.displayName;status=$status;monthlyGroupTokenQuota=$tier.monthlyGroupTokenQuota
            observedInputTokens=$subtotal.observedInputTokens;observedOutputTokens=$subtotal.observedOutputTokens
            observedTokens=$subtotal.observedTokens
            firstObservationUtc=$subtotal.firstObservationUtc;lastObservationUtc=$subtotal.lastObservationUtc
            observedQuotaPercent=$(if($data.Count){[math]::Round([decimal]100*$subtotal.observedTokens/$tier.monthlyGroupTokenQuota,6)}else{$null})
            referenceEquivalentUsd=$subtotal.referenceEquivalentUsd;models=$models
        })
    }
    $other=@(foreach($label in @($outside | ForEach-Object tier | Sort-Object -Unique -CaseSensitive)) {
        $kind=if($label -ceq '' -or $label -ceq '__unattributed__'){'Unattributed'}elseif($label -cin @($Inputs.catalog.name)){'NonMonthlyCatalogTier'}else{'UnknownTier'}
        $safeLabel=if($label -ceq '' -or $label -ceq '__unattributed__' -or $label -cmatch '\A[a-z][a-z0-9-]{0,79}\z'){$label}else{Get-ApimTierTextHash $label}
        @{tier=$safeLabel;classification=$kind;usage=(Get-ApimUsageSubtotal @($outside | Where-Object tier -CEQ $label) $Inputs.rates)}
    })
    $named=@($groups | Where-Object status -CNE NoData)
    $namedTokens=[decimal]0;$namedEquivalent=[decimal]0
    foreach($group in $named){$namedTokens+=$group.observedTokens;if($null -ne $group.referenceEquivalentUsd){$namedEquivalent+=$group.referenceEquivalentUsd}}
    $gaps=@($other | Where-Object classification -CNE NonMonthlyCatalogTier)
    $status=if(-not $Rows.Count){'NoData'}elseif(-not $named.Count -or $gaps.Count -or $partial){'Incomplete'}else{'Observed'}
    $warnings=[Collections.Generic.List[string]]::new()
    if (-not $Rows.Count) { $warnings.Add('No token metrics were returned. Missing observations are null, not zero usage.') }
    if ($gaps.Count) { $warnings.Add('Unattributed or unknown-tier observations are separate; do not assign them using current group membership or subscription scopes.') }
    if ($partial) { $warnings.Add('Some model input/output pairs are incomplete. Their reference USD equivalents are null.') }
    $warnings.Add('Metrics are observed telemetry, not the APIM monthly counter or a complete billing ledger. Absence does not prove no traffic.')
    $warnings.Add('Reference USD applies the recorded GPT-5.6 Sol scenario to observed input/output, regardless of actual model/context/SKU, with no cache savings. It is not billed spend or a financial cap.')
    $warnings.Add('Historical data before tier attribution cannot be backfilled reliably. Ingestion delay, retention, missing usage, failed streams, retries and unsupported routes can leave gaps.')
    $warnings.Add('Month-to-date observations can predate a pool being enabled, including legacy Standard/Power activation. New counters do not retroactively count those observations; observed percentages are not counter depletion or quota remaining.')
    foreach($source in $Inputs.sourceHashes) {
        if((Get-FileHash -LiteralPath $source.path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $source.sha256){throw 'Usage-report source changed; rerun with a coherent baseline.'}
    }
    [ordered]@{
        version=1;kind='apim-monthly-group-usage';status=$status;generatedUtc=[DateTimeOffset]::UtcNow.ToString('o')
        target=@{cloudName=$Target.cloudName;subscriptionId=$Target.subscriptionId;apimName=$Target.apimName;workspaceId=$WorkspaceId.ToString();appInsightsResourceId=$Query.appInsightsResourceId;gatewayRole=$Query.gatewayRole}
        period=@{month=$Query.fromUtc.ToString('yyyy-MM');fromUtc=$Query.fromUtc.ToString('o');untilUtcExclusive=$Query.untilUtc.ToString('o');cadence='UTC calendar month'}
        summary=@{catalogGroups=$groups.Count;groupsWithObservations=$named.Count;groupsWithoutObservations=$groups.Count-$named.Count;partialGroups=$partial;aggregateRows=$Rows.Count;observedNamedPoolTokens=$(if($named.Count){$namedTokens}else{$null});observedNamedPoolReferenceEquivalentUsd=$(if($named.Count -and -not $partial){$namedEquivalent}else{$null})}
        pricing=@{mode='PublishedReferenceEquivalent';referenceId=$Inputs.pricing.referenceId;currency='USD';unitOfMeasure='1M';referenceModel=$Inputs.pricing.quote.modelDeployment;contextBand=$Inputs.pricing.quote.contextBand;region=$Inputs.pricing.quote.armRegionName;sku=$Inputs.pricing.quote.skuFamily;source=$Inputs.pricing.quote.source;effectiveStartDateUtc=$Inputs.pricing.quote.effectiveStartDateUtc;inputUsdPerMillion=$Inputs.rates.uncachedInput;outputUsdPerMillion=$Inputs.rates.output;assumedCachedInputSavings=0;customerEaPricesVerified=$Inputs.pricing.quote.customerEaPricesVerified;actualBilledSpendVerified=$false}
        quotaBasis='Current source catalog, not a historical limit snapshot or a live counter read'
        groups=@($groups.ToArray());outsideNamedPools=$other;warnings=@($warnings.ToArray())
        sourceHashes=$Inputs.sourceHashes;query=$Query.query
        scope=@{azureConfigurationWrites=0;modelRequests=0;subscriptionKeyReads=0;directoryLookups=0;completeMonthlyCoverageProven=$false;provesQuotaRemaining=$false;provesRuntimeAccounting=$false;coveredMetricNames=@('Prompt Tokens','Completion Tokens');excludes=@('Total/cached/reasoning subtotals','classifier overhead','Anthropic fallback and unmetered streaming','invoice and cross-credential financial enforcement')}
    }
}

function Save-ApimGroupUsageReport {
    param($Report, [string]$Path, [string]$CsvPath)
    if($Report.kind -cne 'apim-monthly-group-usage' -or $Report.status -cnotin @('Observed','Incomplete','NoData') -or
        $Report.groups -isnot [array] -or $Report.groups.Count -ne $Report.summary.catalogGroups -or -not $Report.groups.Count -or
        ($Report.status -ceq 'Observed' -and (-not $Report.summary.groupsWithObservations -or $Report.summary.partialGroups)) -or
        ($Report.status -ceq 'NoData' -and $Report.summary.aggregateRows -ne 0)){throw 'Cannot save an incomplete usage-report result.'}
    Save-ManualPolicyJson $Path $Report
    if($CsvPath){
        $Report.groups | ForEach-Object {[pscustomobject]$_} |
            Select-Object groupName,tier,status,monthlyGroupTokenQuota,observedInputTokens,observedOutputTokens,observedTokens,observedQuotaPercent,referenceEquivalentUsd |
            Export-Csv -LiteralPath $CsvPath -NoClobber -NoTypeInformation -Encoding utf8
    }
    @{status=$Report.status;groups=$Report.summary.catalogGroups;groupsWithObservations=$Report.summary.groupsWithObservations;reportPath=$Path;exitCode=$(if($Report.status -ceq 'Observed'){0}else{2})}
}

function Assert-ApimGroupUsageBaseline {
    param([string]$Policy)
    $document=Read-ManualPolicyXmlDocument $Policy policies
    $metrics=@($document.SelectNodes('/policies/inbound/llm-emit-token-metric[@namespace="copilot.byok"]'))
    if($document.SelectNodes('//llm-emit-token-metric').Count -ne 1 -or $metrics.Count -ne 1 -or
        $metrics[0].SelectNodes('dimension').Count -gt 4 -or $metrics[0].SelectNodes('dimension[@name="tier"]').Count -ne 0 -or
        $document.SelectNodes('//set-variable[@name="byokUsageTier"]').Count -ne 0 -or
        [regex]::Matches($Policy,[regex]::Escape('<llm-emit-token-metric namespace="copilot.byok">')).Count -ne 1){
        throw 'Telemetry preparation requires one exact OpenAI token metric, room for the tier dimension, and no existing tier observer.'
    }
}

function Assert-ApimGroupUsageUpgrade {
    param([string]$Before, [string]$After)
    Assert-ApimGroupUsageBaseline $Before
    $document=Read-ManualPolicyXmlDocument $After policies
    $setters=@($document.SelectNodes('/policies/inbound/set-variable[@name="byokUsageTier"]'))
    $dimensions=@($document.SelectNodes('/policies/inbound/llm-emit-token-metric[@namespace="copilot.byok"]/dimension[@name="tier"]'))
    $fragment=Read-ManualPolicyXmlDocument (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\policies\fragments\byok-observe-token-tier.xml') -Raw) fragment
    if($setters.Count -ne 1 -or $dimensions.Count -ne 1 -or
        $setters[0].GetAttribute('value') -cne $fragment.SelectSingleNode('fragment/set-variable').GetAttribute('value') -or
        $dimensions[0].GetAttribute('value') -cne '@((string)context.Variables["byokUsageTier"])' -or
        $setters[0].SelectSingleNode('following-sibling::*[1]').LocalName -cne 'llm-emit-token-metric'){
        throw 'The candidate differs from the exact source tier-observer contract.'
    }
    $null=$setters[0].ParentNode.RemoveChild($setters[0])
    $null=$dimensions[0].ParentNode.RemoveChild($dimensions[0])
    Assert-ManualPolicyXmlContent $document.OuterXml $Before policies
}
