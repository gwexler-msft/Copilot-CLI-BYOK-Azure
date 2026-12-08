#requires -Version 7.4
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1')

function Read-ApimTierJson {
    param([string]$Path, [ValidateSet('Object','Array')][string]$RootKind = 'Object')
    $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    try {
        $document = [Text.Json.JsonDocument]::Parse($text)
        try {
            if ($document.RootElement.ValueKind.ToString() -cne $RootKind) { throw "Expected a JSON $RootKind in the tier-check input file: $Path." }
        } finally { $document.Dispose() }
    } catch [Text.Json.JsonException] {
        throw "Invalid JSON in the tier-check input file: $Path."
    }
    return ,(ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 -NoEnumerate -ErrorAction Stop)
}

function Get-ApimTierMonthlyPools {
    param([object[]]$Catalog)
    $Catalog | Where-Object {
        $_.name -cmatch '\Abyok-group-' -or
        ($_.name -cin @('byok-standard','byok-power') -and $null -ne $_.monthlyGroupTokenQuota)
    }
}

function Test-ApimTierMappings {
    param($Tiering, [switch]$Rendered)
    if ($Tiering -isnot [Collections.IDictionary]) { return $false }
    foreach ($issuer in @('entra','okta')) {
        $provider = $Tiering[$issuer]
        if ($provider -isnot [Collections.IDictionary] -or $provider.enabled -isnot [bool] -or
            $provider.mappings -isnot [array] -or $provider.mappings.Count -gt 40 -or
            ($provider.enabled -and -not $provider.mappings.Count)) { return $false }
        if (($Rendered -or $issuer -ceq 'okta') -and
            ($provider.claimName -isnot [string] -or $provider.claimName -cnotmatch '\A[A-Za-z][A-Za-z0-9_.-]{0,63}\z')) { return $false }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($mapping in $provider.mappings) {
            if ($mapping -isnot [Collections.IDictionary] -or $mapping.claimValue -isnot [string] -or
                $mapping.claimValue -cnotmatch '\A[A-Za-z][A-Za-z0-9_.:-]{0,127}\z' -or
                $mapping.tier -isnot [string] -or $mapping.tier -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z' -or
                -not $seen.Add($mapping.claimValue)) { return $false }
        }
    }
    return $true
}

function Add-ApimTierDifference {
    param([Collections.Generic.List[object]]$Findings, [string]$Scope, [string]$Tier, [string]$Field, $Expected, $Actual)
    if ($null -eq $Expected -and $null -eq $Actual) { return }
    if ($null -ne $Expected -and $null -ne $Actual -and
        (ConvertTo-Json -InputObject $Expected -Depth 20 -Compress) -ceq
        (ConvertTo-Json -InputObject $Actual -Depth 20 -Compress)) { return }
    $Findings.Add([ordered]@{scope = $Scope; tier = $Tier; field = $Field; expected = $Expected; actual = $Actual})
}

function Get-ApimTierTextHash {
    param([string]$Value)
    'sha256:' + (Get-ManualPolicySha256 ([Text.Encoding]::UTF8.GetBytes($Value)))
}

function ConvertTo-ApimTierReportedValue {
    param([string]$Attribute, [AllowNull()]$Value)
    if ($null -eq $Value) { return $null }
    if ($Attribute -cin @('calls','tokens-per-minute','token-quota','renewal-period') -and $Value -cmatch '\A[0-9]{1,10}\z') { return $Value }
    if ($Attribute -cin @('estimate-prompt-tokens','token-quota-period') -and $Value -cin @('true','false','Monthly')) { return $Value }
    if ($Attribute -cmatch 'header-name\z' -and $Value -cmatch '\Ax-[A-Za-z0-9-]{1,100}\z') { return $Value }
    if ($Attribute -ceq 'counter-key') {
        if ($Value -ceq '@(context.Subscription.Id)') { return 'context.Subscription.Id' }
        if ($Value -ceq '@((string)context.Variables["callerPrincipalKey"])') { return 'callerPrincipalKey' }
        $match = [regex]::Match($Value, '\A@\(System\.Text\.Encoding\.UTF8\.GetString\(Convert\.FromBase64String\("(?<key>[A-Za-z0-9+/=]{1,256})"\)\)\)\z')
        if ($match.Success) {
            try {
                $key = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($match.Groups['key'].Value))
                if ($key -cmatch '\Abyok:group-monthly-tokens:[a-z][a-z0-9-]{0,79}\z') { return $key }
            } catch [FormatException], [Text.DecoderFallbackException] {
                return Get-ApimTierTextHash $Value
            }
        }
    }
    Get-ApimTierTextHash $Value
}

function Get-ApimTierExpectedPolicies {
    param(
        [Parameter(Mandatory)][string]$CatalogPath,
        [Parameter(Mandatory)][string]$CallerParametersPath,
        [string]$BicepExecutable = 'bicep'
    )
    $CatalogPath = (Resolve-Path -LiteralPath $CatalogPath -ErrorAction Stop).ProviderPath
    $CallerParametersPath = (Resolve-Path -LiteralPath $CallerParametersPath -ErrorAction Stop).ProviderPath
    $root = Split-Path -Parent $PSScriptRoot
    $sourcePaths = @($CatalogPath, $CallerParametersPath,
        (Join-Path $PSScriptRoot 'apim-tier-consistency-render.bicepparam'),
        (Join-Path $PSScriptRoot 'apim-tier-consistency.ps1'),
        (Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1'),
        (Join-Path $root 'infra\modules\apim-caller-auth.bicep'),
        (Join-Path $root 'infra\modules\apim-products.bicep'),
        (Join-Path $root 'infra\modules\apim-token-quotas.bicep'),
        (Join-Path $root 'infra\modules\apim-group-quota-responses.bicep'),
        (Join-Path $root 'policies\fragments\byok-group-monthly-state.xml'),
        (Join-Path $root 'policies\fragments\byok-group-monthly-headers.xml'),
        (Join-Path $root 'policies\fragments\byok-group-monthly-warnings.xml'),
        (Join-Path $root 'policies\fragments\byok-group-monthly-error.xml'),
        (Join-Path $root 'infra\apim-monthly-token-sizing.example.json'),
        (Join-Path $root 'policies\fragments\byok-apply-caller-limits.xml'),
        (Join-Path $root 'policies\fragments\byok-select-caller-tier.xml'))
    $hashes = @($sourcePaths | ForEach-Object { [ordered]@{path = $_; sha256 = (Get-FileHash -LiteralPath $_ -Algorithm SHA256 -ErrorAction Stop).Hash} })
    $catalog = Read-ApimTierJson $CatalogPath -RootKind Array
    $parameterDocument = Read-ApimTierJson $CallerParametersPath
    if ($parameterDocument -isnot [Collections.IDictionary] -or $parameterDocument.parameters -isnot [Collections.IDictionary]) {
        throw 'Expected a compiled, focused caller-auth ARM parameter document.'
    }
    $caller = [ordered]@{}
    foreach ($name in @('apimName','resourcePrefix','keyEnabled','jwtTiering','tierCatalog','monthlyGroupQuotasEnabled')) {
        $parameter = $parameterDocument.parameters[$name]
        if ($parameter -isnot [Collections.IDictionary] -or -not $parameter.Contains('value')) {
            throw "The focused caller-auth parameters require an explicit $name value."
        }
        $caller[$name] = $parameter.value
    }
    if ($caller.apimName -isnot [string] -or [string]::IsNullOrWhiteSpace($caller.apimName) -or
        $caller.resourcePrefix -isnot [string] -or $caller.resourcePrefix -cnotmatch '\A[A-Za-z0-9_.-]{0,32}\z' -or
        $caller.keyEnabled -isnot [bool] -or $caller.monthlyGroupQuotasEnabled -isnot [bool] -or
        $caller.tierCatalog -isnot [array] -or -not (Test-ApimTierMappings $caller.jwtTiering)) {
        throw 'Focused caller-auth inputs have invalid flags, prefix, mappings or catalog shape.'
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if (-not $catalog.Count) { throw 'A nonempty native tier catalog is required.' }
    foreach ($tier in $catalog) {
        if ($tier -isnot [Collections.IDictionary] -or $tier.name -isnot [string] -or
            $tier.name -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z' -or -not $names.Add($tier.name) -or
            $tier.displayName -isnot [string] -or $tier.description -isnot [string]) {
            throw 'Catalog entries require unique canonical IDs, display names and descriptions.'
        }
        foreach ($field in @('callsPerMinute','tokensPerMinute','monthlyCallQuota','monthlyGroupTokenQuota')) {
            if ($field -ceq 'monthlyGroupTokenQuota' -and $null -eq $tier[$field]) { continue }
            $value = $tier[$field]
            if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 1 -or $value -gt [int]::MaxValue) {
                throw "Catalog $field ceilings must be positive integers no greater than 2147483647."
            }
        }
    }
    $mapped = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($mapping in @($caller.jwtTiering.entra.mappings) + @($caller.jwtTiering.okta.mappings)) {
        if (-not $names.Contains($mapping.tier)) { throw 'A JWT mapping references a tier outside the native catalog.' }
        $null = $mapped.Add($mapping.tier)
    }
    if ($mapped.Count -gt 40) { throw 'The focused caller renderer supports at most forty referenced tiers.' }
    $compiledNamesSeen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($tier in $caller.tierCatalog) {
        if ($tier -isnot [Collections.IDictionary] -or $tier.name -isnot [string] -or
            $tier.name -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z' -or -not $compiledNamesSeen.Add($tier.name)) {
            throw 'Compiled caller tier entries require unique canonical IDs.'
        }
        foreach ($field in @('callsPerMinute','tokensPerMinute','monthlyCallQuota','monthlyGroupTokenQuota')) {
            if ($field -ceq 'monthlyGroupTokenQuota' -and $null -eq $tier[$field]) { continue }
            $value = $tier[$field]
            if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 1 -or $value -gt [int]::MaxValue) {
                throw "Compiled caller $field ceilings must be positive integers no greater than 2147483647."
            }
        }
    }
    $directory = Join-Path $root ('.tools\tier-consistency-checks\' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $directory -ErrorAction Stop
    $inputPath = Join-Path $directory 'inputs.json'
    $renderPath = Join-Path $directory 'expected.json'
    $previous = [Environment]::GetEnvironmentVariable('BYOK_TIER_CONSISTENCY_INPUTS', 'Process')
    try {
        Save-ManualPolicyJson $inputPath @{catalog = $catalog; caller = $caller}
        # Bicep loadJsonContent requires slash-separated paths even on Windows.
        $env:BYOK_TIER_CONSISTENCY_INPUTS = [IO.Path]::GetRelativePath($PSScriptRoot, $inputPath).Replace('\', '/')
        $diagnostics = & $BicepExecutable build-params (Join-Path $PSScriptRoot 'apim-tier-consistency-render.bicepparam') --outfile $renderPath 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Tier-check source rendering failed: $($diagnostics -join [Environment]::NewLine)" }
        if ($diagnostics) { Write-Warning ($diagnostics -join [Environment]::NewLine) }
        $rendered = (Read-ApimTierJson $renderPath).parameters
    } finally {
        [Environment]::SetEnvironmentVariable('BYOK_TIER_CONSISTENCY_INPUTS', $previous, 'Process')
        foreach ($path in @($inputPath, $renderPath)) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
        Remove-Item -LiteralPath $directory -Force
    }
    $findings = [Collections.Generic.List[object]]::new()
    $projected = @($rendered.projectedCatalog.value)
    $projectedNames = @($projected | ForEach-Object { $_.name })
    $compiledNames = @($caller.tierCatalog | ForEach-Object { $_.name })
    Add-ApimTierDifference $findings source '' 'caller.tierCatalog.names' $projectedNames $compiledNames
    foreach ($tier in $projected) {
        $compiled = @($caller.tierCatalog | Where-Object { $_.name -ceq $tier.name })
        if ($compiled.Count -ne 1) { continue }
        foreach ($field in @('callsPerMinute','tokensPerMinute','monthlyCallQuota','monthlyGroupTokenQuota')) {
            Add-ApimTierDifference $findings source $tier.name "caller.tierCatalog.$field" $tier[$field] $compiled[0][$field]
        }
    }
    $named = @($catalog | Where-Object { $_.name.StartsWith('byok-group-', [StringComparison]::Ordinal) })
    foreach ($tier in $catalog) {
        if ($tier.name.StartsWith('byok-group-', [StringComparison]::Ordinal)) {
            Add-ApimTierDifference $findings source $tier.name 'catalog.hasMonthlyGroupTokenQuota' $true ($null -ne $tier.monthlyGroupTokenQuota)
        } elseif ($tier.name -ceq 'byok-agentic') {
            Add-ApimTierDifference $findings source $tier.name 'catalog.monthlyGroupTokenQuota' $null $tier.monthlyGroupTokenQuota
        }
    }
    Add-ApimTierDifference $findings source 'byok-agentic' 'jwtMapping.present' $false $mapped.Contains('byok-agentic')
    if (@($projected | Where-Object { $null -ne $_.monthlyGroupTokenQuota }).Count) {
        Add-ApimTierDifference $findings source '' 'caller.monthlyGroupQuotasEnabled' $true $caller.monthlyGroupQuotasEnabled
    }
    foreach ($issuer in @('entra','okta')) {
        if (-not $caller.jwtTiering[$issuer].enabled) { continue }
        foreach ($legacy in @('byok-standard','byok-power')) {
            if (-not $names.Contains($legacy)) { continue }
            Add-ApimTierDifference $findings source $legacy "$issuer.legacyMapping.present" $true `
                (@($caller.jwtTiering[$issuer].mappings | Where-Object { $_.tier -ceq $legacy }).Count -gt 0)
        }
    }
    if ($named.Count) {
        Add-ApimTierDifference $findings source '' 'caller.keyEnabled' $true $caller.keyEnabled
        Add-ApimTierDifference $findings source '' 'caller.hasTieredIssuer' $true ($caller.jwtTiering.entra.enabled -or $caller.jwtTiering.okta.enabled)
        foreach ($issuer in @('entra','okta')) {
            if (-not $caller.jwtTiering[$issuer].enabled) { continue }
            foreach ($tier in $named) {
                $matches = @($caller.jwtTiering[$issuer].mappings | Where-Object {
                    $_.claimValue -ceq $tier.displayName -and $_.tier -ceq $tier.name
                })
                Add-ApimTierDifference $findings source $tier.name "$issuer.namedGroupMappingCount" 1 $matches.Count
            }
        }
    }
    [ordered]@{
        catalog = $catalog; caller = $caller; projectedCatalog = $projected
        nativePolicies = @($rendered.nativePolicies.value)
        callerPolicy = $rendered.callerPolicy.value
        configuration = ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($rendered.callerConfiguration.value)) | ConvertFrom-Json -AsHashtable -Depth 100)
        sourceHashes = $hashes; sourceFindings = @($findings.ToArray())
    }
}

function Invoke-ApimTierConsistencyGet {
    param(
        $Context, [ValidateSet('Products','ProductPolicy','CallerLimits')][string]$Resource,
        [string]$Name = '', [string]$NextLink = '', [string]$ResourcePrefix = ''
    )
    if ($ResourcePrefix -cnotmatch '\A[A-Za-z0-9_.-]{0,32}\z' -or
        ($Resource -ceq 'ProductPolicy' -and $Name -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z') -or
        ($Resource -cne 'ProductPolicy' -and $Name) -or ($NextLink -and $Resource -cne 'Products')) {
        throw 'Tier checks accept only exact product-policy, caller-fragment or product-inventory GET requests.'
    }
    $collection = $Context.target.serviceUrl + '/products'
    $url = switch -CaseSensitive ($Resource) {
        'Products' { $collection + '?api-version=2024-05-01' }
        'ProductPolicy' { $collection + '/' + $Name + '/policies/policy?api-version=2024-05-01&format=xml' }
        'CallerLimits' { $Context.target.serviceUrl + '/policyFragments/' + $ResourcePrefix + 'byok-apply-caller-limits?api-version=2024-05-01&format=xml' }
    }
    if ($NextLink) {
        $next = [uri]$NextLink
        if (-not $next.IsAbsoluteUri -or $next.Scheme -cne 'https' -or
            $next.GetLeftPart([UriPartial]::Path) -ine $collection -or $next.UserInfo -or $next.Fragment) {
            throw 'APIM returned a product continuation link outside the exact approved collection.'
        }
        $url = $NextLink
    }
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $url)
    try {
        $response = $Context.client.SendAsync($request).GetAwaiter().GetResult()
        try {
            $status = [int]$response.StatusCode
            if ($status -notin @(200,404) -or ($status -eq 404 -and $Resource -ceq 'Products')) {
                throw "Tier-check GET $Resource failed with HTTP $status; response suppressed and no retry made."
            }
            $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            try {
                $jsonDocument = [Text.Json.JsonDocument]::Parse($text)
                $jsonDocument.Dispose()
            } catch [Text.Json.JsonException] {
                throw "Tier-check GET $Resource returned malformed JSON; raw response suppressed."
            }
            $body = ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 -ErrorAction Stop
            if ($status -eq 404 -and $body.error.code -cnotin @('ResourceNotFound','NotFound','EntityNotFound')) {
                throw 'APIM policy absence could not be verified.'
            }
            @{status = $status; body = $body}
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Get-ApimTierConsistencySnapshot {
    param($Context, $Expected)
    if ($Context.target.apimName -cne $Expected.caller.apimName) { throw 'Caller parameters target a different APIM service.' }
    $serviceId = ([uri]$Context.target.serviceUrl).AbsolutePath
    $products = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $links = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $next = ''
    do {
        $result = Invoke-ApimTierConsistencyGet $Context Products -NextLink $next
        if ($result.body -isnot [Collections.IDictionary] -or -not $result.body.Contains('value') -or $result.body.value -isnot [array]) {
            throw 'APIM returned an incomplete product collection.'
        }
        foreach ($product in $result.body.value) {
            if ($product.name -isnot [string] -or $product.name -cnotmatch '\A[A-Za-z0-9._-]{1,256}\z' -or
                $product.id -ine ($serviceId + '/products/' + $product.name) -or
                $product.properties -isnot [Collections.IDictionary] -or -not $seen.Add($product.name)) {
                throw 'APIM returned duplicate, incomplete or out-of-scope product metadata.'
            }
            $products.Add($product)
        }
        $next = [string]$result.body.nextLink
        if ($next -and -not $links.Add($next)) { throw 'APIM repeated a product continuation link.' }
    } while ($next)
    $policies = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($tier in $Expected.nativePolicies) {
        if (-not @($products | Where-Object { $_.name -ceq $tier.name }).Count) { continue }
        $result = Invoke-ApimTierConsistencyGet $Context ProductPolicy -Name $tier.name
        if ($result.status -eq 404) { $policies[$tier.name] = $null; continue }
        if ($result.body.id -ine ($serviceId + '/products/' + $tier.name + '/policies/policy') -or
            $result.body.properties.value -isnot [string]) { throw 'APIM returned incomplete or out-of-scope native policy content.' }
        $policies[$tier.name] = $result.body.properties.value
    }
    $fragment = Invoke-ApimTierConsistencyGet $Context CallerLimits -ResourcePrefix $Expected.caller.resourcePrefix
    $value = $null
    if ($fragment.status -eq 200) {
        if ($fragment.body.id -ine ($serviceId + '/policyFragments/' + $Expected.caller.resourcePrefix + 'byok-apply-caller-limits') -or
            $fragment.body.properties.value -isnot [string]) { throw 'APIM returned incomplete or out-of-scope caller policy content.' }
        $value = $fragment.body.properties.value
    }
    @{products = @($products.ToArray()); nativePolicies = $policies; callerPolicy = $value}
}

function Get-ApimTierLimitAttribute {
    param([Xml.XmlElement]$Limiter, [string]$Attribute)
    if (-not $Limiter.HasAttribute($Attribute)) { return $null }
    $value = $Limiter.GetAttribute($Attribute)
    if ($Limiter.LocalName -cne 'llm-token-limit' -or $Attribute -cne 'counter-key' -or
        $value -cne '@((string)context.Variables["byokGroupMonthlyCounterKey"])') { return $value }
    $setters = @($Limiter.SelectNodes('preceding-sibling::set-variable[@name="byokGroupMonthlyCounterKey"]'))
    if ($setters.Count -ne 1) { return $value }
    $previous = $Limiter
    foreach ($name in @('byokGroupMonthlyQuotaStartedUtc','byokGroupMonthlyTokenQuota','byokGroupMonthlyCounterKey')) {
        $previous = $previous.PreviousSibling
        while ($null -ne $previous -and $previous.NodeType -eq [Xml.XmlNodeType]::Whitespace) { $previous = $previous.PreviousSibling }
        if ($previous -isnot [Xml.XmlElement] -or $previous.LocalName -cne 'set-variable' -or
            $previous.GetAttribute('name') -cne $name -or $previous.Attributes.Count -ne 2 -or $previous.HasChildNodes) {
            return $value
        }
    }
    $setters[0].GetAttribute('value')
}

function Compare-ApimTierLimitNodes {
    param([Xml.XmlNode]$Expected, [AllowNull()][Xml.XmlNode]$Actual, [Collections.Generic.List[object]]$Findings, [string]$Scope, [string]$Tier)
    if ($null -eq $Expected) { throw 'The source renderer did not provide the expected limit container.' }
    foreach ($name in @('rate-limit-by-key','azure-openai-token-limit','quota-by-key','llm-token-limit')) {
        $left = @($Expected.SelectNodes($name))
        $right = @(if ($null -ne $Actual) { $Actual.SelectNodes($name) })
        Add-ApimTierDifference $Findings $Scope $Tier "$name.count" $left.Count $right.Count
        if ($left.Count -ne 1 -or $right.Count -ne 1) { continue }
        $attributes = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
        foreach ($attribute in @($left[0].Attributes) + @($right[0].Attributes)) { $null = $attributes.Add($attribute.Name) }
        foreach ($attribute in $attributes) {
            $expectedValue = Get-ApimTierLimitAttribute $left[0] $attribute
            $actualValue = Get-ApimTierLimitAttribute $right[0] $attribute
            if ($expectedValue -ceq $actualValue) { continue }
            Add-ApimTierDifference $Findings $Scope $Tier "$name.$attribute" `
                (ConvertTo-ApimTierReportedValue $attribute $expectedValue) (ConvertTo-ApimTierReportedValue $attribute $actualValue)
        }
    }
}

function Get-ApimTierBranchMap {
    param([Xml.XmlDocument]$Document, [Collections.Generic.List[object]]$Findings)
    $result = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($branch in $Document.SelectNodes('/fragment/choose/when[contains(@condition, "jwt")]/choose[2]/when')) {
        $condition = $branch.GetAttribute('condition')
        $literal = [regex]::Match($condition, '\A@\(\(string\)context\.Variables\["byokCallerTier"\] == "(?<tier>__flat__|[a-z][a-z0-9-]{0,79})"\)\z')
        $tier = if ($literal.Success) { $literal.Groups['tier'].Value } else { '' }
        if (-not $tier) {
            $encoded = [regex]::Match($condition, '\A@\(\(string\)context\.Variables\["byokCallerTier"\] == System\.Text\.Encoding\.UTF8\.GetString\(Convert\.FromBase64String\("(?<tier>[A-Za-z0-9+/=]{1,256})"\)\)\)\z')
            if ($encoded.Success) {
                try { $tier = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($encoded.Groups['tier'].Value)) }
                catch [FormatException], [Text.DecoderFallbackException] { $tier = '' }
            }
        }
        if ($tier -cnotmatch '\A(?:__flat__|[a-z][a-z0-9-]{0,79})\z') {
            Add-ApimTierDifference $Findings jwt '' 'branch.condition' 'Canonical tier condition' (Get-ApimTierTextHash $condition)
            continue
        }
        if ($result.ContainsKey($tier)) {
            Add-ApimTierDifference $Findings jwt $tier 'branch.count' 1 2
            continue
        }
        $result[$tier] = $branch
    }
    return ,$result
}

function Read-ApimTierSelectorConfiguration {
    param([Xml.XmlDocument]$Document, [Collections.Generic.List[object]]$Findings, [bool]$Required)
    $nodes = @($Document.SelectNodes('//set-variable[@name="byokCallerTier"]'))
    Add-ApimTierDifference $Findings jwt '' 'selector.count' $(if ($Required) { 1 } else { 0 }) $nodes.Count
    if ($nodes.Count -ne 1) { return $null }
    $expression = $nodes[0].GetAttribute('value')
    $encoded = [regex]::Matches($expression, 'FromBase64String\("(?<config>[A-Za-z0-9+/=]+)"\)')
    if ($encoded.Count -ne 1) {
        Add-ApimTierDifference $Findings jwt '' 'selector.configuration' 'One encoded configuration' (Get-ApimTierTextHash $expression)
        return $null
    }
    try {
        $json = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($encoded[0].Groups['config'].Value))
        $jsonDocument = [Text.Json.JsonDocument]::Parse($json)
        $jsonDocument.Dispose()
    } catch [FormatException], [Text.DecoderFallbackException], [Text.Json.JsonException] {
        Add-ApimTierDifference $Findings jwt '' 'selector.configuration' 'Valid UTF-8 Base64 JSON' (Get-ApimTierTextHash $expression)
        return $null
    }
    $config = ConvertFrom-Json -InputObject $json -AsHashtable -Depth 100 -ErrorAction Stop
    if ($config -isnot [Collections.IDictionary] -or $config.version -ne 1 -or $config.tiers -isnot [array] -or
        $config.tiers.Count -gt 40 -or -not (Test-ApimTierMappings $config -Rendered) -or
        @($config.tiers | Where-Object { $_ -isnot [string] -or $_ -cnotmatch '\A[a-z][a-z0-9-]{0,79}\z' }).Count) {
        Add-ApimTierDifference $Findings jwt '' 'selector.configuration' 'Version 1 tier/mapping schema' (Get-ApimTierTextHash $json)
        return $null
    }
    return $config
}

function Get-ApimTierConsistencyReport {
    param($Expected, $Snapshot, $Target)
    $findings = [Collections.Generic.List[object]]::new()
    foreach ($finding in $Expected.sourceFindings) { $findings.Add($finding) }
    $nativeNames = @($Expected.nativePolicies.name)
    $unmanaged = @($Snapshot.products | Where-Object { $_.name -cnotin $nativeNames } | ForEach-Object { $_.name } | Sort-Object -CaseSensitive)
    foreach ($name in $unmanaged) {
        if ($name.StartsWith('byok-group-', [StringComparison]::OrdinalIgnoreCase)) {
            Add-ApimTierDifference $findings native $name 'catalog.entry' 'Catalog-managed BYOK-GROUP product' $null
        }
    }
    foreach ($tier in $Expected.nativePolicies) {
        $products = @($Snapshot.products | Where-Object { $_.name -ceq $tier.name })
        Add-ApimTierDifference $findings native $tier.name 'product.count' 1 $products.Count
        if ($products.Count -ne 1) { continue }
        Add-ApimTierDifference $findings native $tier.name 'product.displayName' $tier.displayName $products[0].properties.displayName
        Add-ApimTierDifference $findings native $tier.name 'product.subscriptionRequired' $true $products[0].properties.subscriptionRequired
        Add-ApimTierDifference $findings native $tier.name 'product.state' 'published' $products[0].properties.state
        $value = $Snapshot.nativePolicies[$tier.name]
        Add-ApimTierDifference $findings native $tier.name 'policy.exists' $true ($null -ne $value)
        if ($null -eq $value) { continue }
        $left = Read-ManualPolicyXmlDocument $tier.policy policies
        $right = Read-ManualPolicyXmlDocument $value policies
        Compare-ApimTierLimitNodes $left.SelectSingleNode('/policies/inbound') $right.SelectSingleNode('/policies/inbound') $findings native $tier.name
        Add-ApimTierDifference $findings native $tier.name 'policy.xml' `
            (Get-ApimTierTextHash (Get-ManualPolicyXmlContent $tier.policy policies)) `
            (Get-ApimTierTextHash (Get-ManualPolicyXmlContent $value policies))
    }
    Add-ApimTierDifference $findings jwt '' 'policy.exists' $true ($null -ne $Snapshot.callerPolicy)
    if ($null -ne $Snapshot.callerPolicy) {
        $left = Read-ManualPolicyXmlDocument $Expected.callerPolicy fragment
        $right = Read-ManualPolicyXmlDocument $Snapshot.callerPolicy fragment
        $tiering = $Expected.caller.jwtTiering.entra.enabled -or $Expected.caller.jwtTiering.okta.enabled
        $config = Read-ApimTierSelectorConfiguration $right $findings $tiering
        if ($null -ne $config) {
            Add-ApimTierDifference $findings jwt '' 'selector.tiers' @($Expected.configuration.tiers) @($config.tiers)
            foreach ($issuer in @('entra','okta')) {
                foreach ($field in @('enabled','claimName')) {
                    Add-ApimTierDifference $findings jwt '' "$issuer.$field" $Expected.configuration[$issuer][$field] $config[$issuer][$field]
                }
                $claimValues = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
                foreach ($mapping in @($Expected.configuration[$issuer].mappings) + @($config[$issuer].mappings)) { $null = $claimValues.Add($mapping.claimValue) }
                foreach ($claim in $claimValues) {
                    $expectedMapping = @($Expected.configuration[$issuer].mappings | Where-Object { $_.claimValue -ceq $claim })
                    $actualMapping = @($config[$issuer].mappings | Where-Object { $_.claimValue -ceq $claim })
                    Add-ApimTierDifference $findings jwt '' "$issuer.mapping[$claim]" `
                        $(if ($expectedMapping.Count) { $expectedMapping[0].tier } else { $null }) `
                        $(if ($actualMapping.Count) { $actualMapping[0].tier } else { $null })
                }
            }
        }
        if ($tiering) {
            $expectedBranches = Get-ApimTierBranchMap $left $findings
            $actualBranches = Get-ApimTierBranchMap $right $findings
            foreach ($name in $expectedBranches.Keys) {
                Add-ApimTierDifference $findings jwt $name 'branch.exists' $true $actualBranches.ContainsKey($name)
                if ($actualBranches.ContainsKey($name)) { Compare-ApimTierLimitNodes $expectedBranches[$name] $actualBranches[$name] $findings jwt $name }
            }
            foreach ($name in $actualBranches.Keys) {
                if (-not $expectedBranches.ContainsKey($name)) { Add-ApimTierDifference $findings jwt $name 'branch.expected' $false $true }
            }
        }
        $expectedPools = $left.SelectNodes('//llm-token-limit').Count
        Add-ApimTierDifference $findings jwt '' 'monthly.policyCount' $expectedPools $right.SelectNodes('//llm-token-limit').Count
        $selectedPools = $right.SelectNodes('/fragment/choose/when[contains(@condition, "jwt")]/choose[2]/when/llm-token-limit').Count
        Add-ApimTierDifference $findings jwt '' 'monthly.outsideSelectedTier' 0 ($right.SelectNodes('//llm-token-limit').Count - $selectedPools)
        Add-ApimTierDifference $findings jwt '' 'policy.xml' `
            (Get-ApimTierTextHash (Get-ManualPolicyXmlContent $Expected.callerPolicy fragment)) `
            (Get-ApimTierTextHash (Get-ManualPolicyXmlContent $Snapshot.callerPolicy fragment))
    }
    $jwtNames = if ($Expected.caller.jwtTiering.entra.enabled -or $Expected.caller.jwtTiering.okta.enabled) { @($Expected.projectedCatalog.name) } else { @() }
    [ordered]@{
        version = 1; kind = 'apim-tier-consistency'; status = $(if ($findings.Count) { 'Drift' } else { 'Consistent' })
        checkedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        target = [ordered]@{cloudName = $Target.cloudName; subscriptionId = $Target.subscriptionId; resourceGroup = $Target.resourceGroup; apimName = $Target.apimName}
        sourceHashes = $Expected.sourceHashes
        summary = [ordered]@{
            catalogNativeTiers = $Expected.nativePolicies.Count; catalogJwtTiers = $jwtNames.Count
            expectedMonthlyNativePools = @($Expected.catalog | Where-Object { $null -ne $_.monthlyGroupTokenQuota }).Count
            expectedMonthlyJwtPools = (Read-ManualPolicyXmlDocument $Expected.callerPolicy fragment).SelectNodes('//llm-token-limit').Count
            observedProducts = $Snapshot.products.Count; unmanagedProducts = $unmanaged
            nativeOnlyTiers = @($nativeNames | Where-Object { $_ -cnotin $jwtNames })
            driftCount = $findings.Count
        }
        findings = @($findings.ToArray())
        scope = [ordered]@{
            managementRequests = 'GET only'; azureWrites = 0; modelRequests = 0; subscriptionKeyReads = 0
            provesRuntimeAccounting = $false; verifiesDirectoryMembership = $false; verifiesApiBindings = $false
        }
    }
}

function Invoke-ApimTierConsistencyAudit {
    param($Context, $Expected)
    $started = [DateTimeOffset]::UtcNow.ToString('o')
    $snapshot = Get-ApimTierConsistencySnapshot $Context $Expected
    $report = Get-ApimTierConsistencyReport $Expected $snapshot $Context.target
    foreach ($source in $Expected.sourceHashes) {
        if ((Get-FileHash -LiteralPath $source.path -Algorithm SHA256).Hash -cne $source.sha256) {
            throw 'Tier-check source changed during inspection; regenerate inputs and rerun instead of trusting a mixed baseline.'
        }
    }
    $report['startedUtc'] = $started
    return $report
}

function Save-ApimTierConsistencyReport {
    param($Report, [string]$Path)
    if ($Report.kind -cne 'apim-tier-consistency' -or $Report.status -cnotin @('Consistent','Drift') -or
        ($Report.status -ceq 'Consistent' -and $Report.findings.Count -ne 0) -or
        ($Report.status -ceq 'Drift' -and $Report.findings.Count -eq 0)) { throw 'Cannot save an incomplete or inconsistent tier-check result.' }
    Save-ManualPolicyJson $Path $Report
    [ordered]@{
        status = $Report.status; nativeTiers = $Report.summary.catalogNativeTiers; jwtTiers = $Report.summary.catalogJwtTiers
        driftCount = $Report.summary.driftCount; reportPath = $Path; exitCode = $(if ($Report.status -ceq 'Consistent') { 0 } else { 2 })
    }
}
