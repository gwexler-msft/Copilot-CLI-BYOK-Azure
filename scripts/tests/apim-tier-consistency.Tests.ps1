#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\apim-tier-consistency.ps1')

function Assert-Condition([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Fails([scriptblock]$Action, [string]$Pattern) {
    $message = $null
    try { & $Action } catch { $message = $_.Exception.Message }
    if (-not $message -or $message -notmatch $Pattern) { throw "Expected failure '$Pattern'; actual: $message" }
}
function Copy-Value($Value) { ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 100) -AsHashtable -Depth 100 }
function New-Snapshot($Expected) {
    $policies = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $products = @(
        foreach ($tier in $Expected.nativePolicies) {
            $policies[$tier.name] = $tier.policy
            @{id = $serviceId + '/products/' + $tier.name; name = $tier.name; properties = @{
                displayName = $tier.displayName; subscriptionRequired = $true; state = 'published'
                primaryKey = 'synthetic-never-report'; secondaryKey = 'synthetic-never-report'
            }}
        }
        foreach ($name in @('byok-jwt','preserved-legacy')) {
            @{id = $serviceId + '/products/' + $name; name = $name; properties = @{displayName = $name}}
        }
    )
    @{products = $products; nativePolicies = $policies; callerPolicy = $Expected.callerPolicy}
}
function Edit-Native($Snapshot, [string]$Name, [scriptblock]$Edit) {
    [xml]$document = $Snapshot.nativePolicies[$Name]
    & $Edit $document
    $Snapshot.nativePolicies[$Name] = $document.OuterXml
}
function Edit-Caller($Snapshot, [scriptblock]$Edit) {
    [xml]$document = $Snapshot.callerPolicy
    & $Edit $document
    $Snapshot.callerPolicy = $document.OuterXml
}
function Get-TestBranch([xml]$Document, [string]$Name) {
    $condition = '@((string)context.Variables["byokCallerTier"] == "' + $Name + '")'
    @($Document.SelectNodes('/fragment/choose/when[contains(@condition, "jwt")]/choose[2]/when') |
        Where-Object { $_.GetAttribute('condition') -ceq $condition })[0]
}
function Edit-Configuration($Snapshot, [scriptblock]$ConfigurationEdit) {
    Edit-Caller $Snapshot {
        param($document)
        $node = $document.SelectSingleNode('//set-variable[@name="byokCallerTier"]')
        $value = $node.GetAttribute('value')
        $match = [regex]::Match($value, 'FromBase64String\("(?<config>[A-Za-z0-9+/=]+)"\)')
        $configuration = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($match.Groups['config'].Value)) | ConvertFrom-Json -AsHashtable -Depth 100
        & $ConfigurationEdit $configuration
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $configuration -Depth 100 -Compress)))
        $node.SetAttribute('value', $value.Replace($match.Groups['config'].Value, $encoded))
    }
}

if (-not ('ApimTierConsistencyFixture.State' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
namespace ApimTierConsistencyFixture {
    public sealed class State {
        public Dictionary<string, string> Bodies = new();
        public Dictionary<string, int> Statuses = new();
        public List<string> Requests = new();
    }
    public sealed class Handler : HttpMessageHandler {
        readonly State state;
        public Handler(State value) { state = value; }
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            if (request.Method != HttpMethod.Get) throw new Exception("A tier check attempted a write.");
            state.Requests.Add(request.Method + " " + request.RequestUri.AbsoluteUri);
            string key = request.RequestUri.PathAndQuery;
            if (!state.Bodies.ContainsKey(key)) throw new Exception("Unexpected tier-check request: " + key);
            int status = state.Statuses.ContainsKey(key) ? state.Statuses[key] : 200;
            var response = new HttpResponseMessage((HttpStatusCode)status);
            response.Content = new StringContent(state.Bodies[key], Encoding.UTF8, "application/json");
            return Task.FromResult(response);
        }
    }
}
'@
}
function New-HttpFixture($Snapshot, $Expected) {
    $state = [ApimTierConsistencyFixture.State]::new()
    $first = $serviceId + '/products?api-version=2024-05-01'
    $next = $serviceId + '/products?api-version=2024-05-01&page=2'
    $state.Bodies[$first] = ConvertTo-Json -InputObject @{value = @($Snapshot.products[0]); nextLink = $target.arm + $next} -Depth 30 -Compress
    $state.Bodies[$next] = ConvertTo-Json -InputObject @{value = @($Snapshot.products | Select-Object -Skip 1)} -Depth 30 -Compress
    foreach ($tier in $Expected.nativePolicies) {
        $path = $serviceId + '/products/' + $tier.name + '/policies/policy'
        $key = $path + '?api-version=2024-05-01&format=xml'
        if ($null -eq $Snapshot.nativePolicies[$tier.name]) {
            $state.Statuses[$key] = 404
            $state.Bodies[$key] = '{"error":{"code":"ResourceNotFound"}}'
        } else {
            $state.Bodies[$key] = ConvertTo-Json -InputObject @{id = $path; properties = @{format = 'xml'; value = $Snapshot.nativePolicies[$tier.name]}} -Depth 10 -Compress
        }
    }
    $path = $serviceId + '/policyFragments/' + $Expected.caller.resourcePrefix + 'byok-apply-caller-limits'
    $key = $path + '?api-version=2024-05-01&format=xml'
    $state.Bodies[$key] = ConvertTo-Json -InputObject @{id = $path; properties = @{format = 'xml'; value = $Snapshot.callerPolicy}} -Depth 10 -Compress
    @{state = $state; context = @{target = $target; client = [Net.Http.HttpClient]::new([ApimTierConsistencyFixture.Handler]::new($state))}}
}

$root = Join-Path $PSScriptRoot '..\..'
$catalogPath = Join-Path $root 'infra\apim-tier-catalog.example.json'
$directory = (New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('apim-tier-tests-' + [guid]::NewGuid().ToString('N')))).FullName
$createdFiles = [Collections.Generic.List[string]]::new()
$environmentNames = @('APIM_NAME','ENTRA_TENANT_ID','BYOK_CALLER_AUTH_PREPARATION','BYOK_CALLER_JWT_TIERING','BYOK_CALLER_LIMITS_ONLY','BYOK_CALLER_MONTHLY_GROUP_QUOTAS_ENABLED')
$originalEnvironment = @{}
foreach ($name in $environmentNames) { $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
try {
    $env:APIM_NAME = 'apim-tier-fixture'
    $env:ENTRA_TENANT_ID = '22222222-2222-2222-2222-222222222222'
    $env:BYOK_CALLER_AUTH_PREPARATION = @{entraClientIds = @(); oktaTrust = @{
        issuer = 'https://issuer.example.test/oauth2/fixture'; openIdConfigUrl = 'https://issuer.example.test/oauth2/fixture/.well-known/openid-configuration'
        audience = 'api://fixture'; clientIds = @('fixture-client')
    }} | ConvertTo-Json -Depth 10 -Compress
    $env:BYOK_CALLER_JWT_TIERING = ''
    $env:BYOK_CALLER_LIMITS_ONLY = 'true'
    $env:BYOK_CALLER_MONTHLY_GROUP_QUOTAS_ENABLED = 'true'
    $parametersPath = Join-Path $directory 'caller.parameters.json'
    $createdFiles.Add($parametersPath)
    $diagnostics = & $BicepExecutable build-params (Join-Path $root 'infra\apim-caller-auth.example.gov.bicepparam') --outfile $parametersPath 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Caller test profile compilation failed: $($diagnostics -join [Environment]::NewLine)" }
    $expected = Get-ApimTierExpectedPolicies -CatalogPath $catalogPath -CallerParametersPath $parametersPath -BicepExecutable $BicepExecutable
    $target = New-ManualPolicyServiceTarget AzureUSGovernment '11111111-1111-1111-1111-111111111111' rg-fixture apim-tier-fixture
    $serviceId = ([uri]$target.serviceUrl).AbsolutePath
    $snapshot = New-Snapshot $expected
    $baseline = Get-ApimTierConsistencyReport $expected $snapshot $target
    Assert-Condition ($baseline.status -ceq 'Consistent' -and $baseline.findings.Count -eq 0 -and
        $baseline.summary.catalogNativeTiers -eq 7 -and $baseline.summary.catalogJwtTiers -eq 6 -and
        $baseline.summary.expectedMonthlyNativePools -eq 6 -and $baseline.summary.expectedMonthlyJwtPools -eq 6 -and
        ($baseline.summary.nativeOnlyTiers -join ',') -ceq 'byok-agentic' -and $baseline.summary.unmanagedProducts.Count -eq 2) 'The full synthetic catalog must match, preserving Agentic and unrelated legacy products.'
    Write-Output 'PASS: seven native / six JWT examples and six shared pools match without adopting unmanaged products.'

    $expandedSnapshot = New-Snapshot $expected
    Edit-Caller $expandedSnapshot {
        param($x)
        foreach ($limiter in $x.SelectNodes('//llm-token-limit')) {
            $setter = $limiter.SelectSingleNode('preceding-sibling::set-variable[@name="byokGroupMonthlyCounterKey"]')
            $limiter.SetAttribute('counter-key', $setter.GetAttribute('value'))
        }
    }
    $expandedExpected = Copy-Value $expected
    $expandedExpected.callerPolicy = $expandedSnapshot.callerPolicy
    foreach ($comparison in @(
        @{expected=$expected;snapshot=$expandedSnapshot},
        @{expected=$expandedExpected;snapshot=(New-Snapshot $expected)}
    )) {
        $report = Get-ApimTierConsistencyReport $comparison.expected $comparison.snapshot $target
        Assert-Condition ($report.status -ceq 'Drift' -and $report.findings.Count -eq 1 -and
            $report.findings[0].field -ceq 'policy.xml') 'Equivalent direct/compact keys must retain strict source XML drift without falsely reporting different monthly pools.'
    }
    Write-Output 'PASS: direct and compact monthly keys compare equally in both directions while full-policy XML drift remains explicit.'

    $cases = @(
        @{name = 'native-rpm'; field = 'rate-limit-by-key.calls'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//rate-limit-by-key').SetAttribute('calls','61')}}},
        @{name = 'native-tpm'; field = 'azure-openai-token-limit.tokens-per-minute'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//azure-openai-token-limit').SetAttribute('tokens-per-minute','150001')}}},
        @{name = 'native-calls'; field = 'quota-by-key.calls'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//quota-by-key').SetAttribute('calls','50001')}}},
        @{name = 'native-window'; field = 'quota-by-key.renewal-period'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//quota-by-key').SetAttribute('renewal-period','86400')}}},
        @{name = 'native-individual-key'; field = 'rate-limit-by-key.counter-key'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//rate-limit-by-key').SetAttribute('counter-key','@(context.User.Id)')}}},
        @{name = 'native-monthly-amount'; field = 'llm-token-limit.token-quota'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//llm-token-limit').SetAttribute('token-quota','89999999')}}},
        @{name = 'native-monthly-period'; field = 'llm-token-limit.token-quota-period'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//llm-token-limit').SetAttribute('token-quota-period','Daily')}}},
        @{name = 'native-monthly-key'; field = 'llm-token-limit.counter-key'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $x.SelectSingleNode('//llm-token-limit').SetAttribute('counter-key','synthetic-never-report')}}},
        @{name = 'native-missing-policy'; field = 'policy.exists'; edit = {param($s) $s.nativePolicies['byok-group-one-std'] = $null}},
        @{name = 'native-missing-product'; field = 'product.count'; edit = {param($s) $s.products = @($s.products | Where-Object name -CNE 'byok-group-one-std')}},
        @{name = 'native-admission'; field = 'product.subscriptionRequired'; edit = {param($s) ($s.products | Where-Object name -CEQ 'byok-group-one-std').properties.subscriptionRequired = $false}},
        @{name = 'native-display-name'; field = 'product.displayName'; edit = {param($s) ($s.products | Where-Object name -CEQ 'byok-group-one-std').properties.displayName = 'BYOK-GROUP-ONE-PW'}},
        @{name = 'native-duplicate'; field = 'rate-limit-by-key.count'; edit = {param($s) Edit-Native $s byok-group-one-std {param($x) $node=$x.SelectSingleNode('//rate-limit-by-key'); $null=$node.ParentNode.AppendChild($node.CloneNode($true))}}},
        @{name = 'native-inbound-missing'; field = 'rate-limit-by-key.count'; edit = {param($s) $s.nativePolicies['byok-group-one-std'] = '<policies />'}},
        @{name = 'jwt-monthly-amount'; field = 'llm-token-limit.token-quota'; edit = {param($s) Edit-Caller $s {param($x) (Get-TestBranch $x byok-group-one-std).SelectSingleNode('llm-token-limit').SetAttribute('token-quota','80000000')}}},
        @{name = 'jwt-monthly-key'; field = 'llm-token-limit.counter-key'; edit = {param($s) Edit-Caller $s {param($x) (Get-TestBranch $x byok-group-one-std).SelectSingleNode('llm-token-limit').SetAttribute('counter-key','@((string)context.Variables["callerPrincipalKey"])')}}},
        @{name = 'jwt-monthly-key-setter'; field = 'llm-token-limit.counter-key'; edit = {param($s) Edit-Caller $s {param($x) (Get-TestBranch $x byok-group-one-std).SelectSingleNode('set-variable[@name="byokGroupMonthlyCounterKey"]').SetAttribute('value','synthetic-never-report')}}},
        @{name = 'jwt-monthly-key-setter-missing'; field = 'llm-token-limit.counter-key'; edit = {param($s) Edit-Caller $s {param($x) $node=(Get-TestBranch $x byok-group-one-std).SelectSingleNode('set-variable[@name="byokGroupMonthlyCounterKey"]'); $null=$node.ParentNode.RemoveChild($node)}}},
        @{name = 'jwt-monthly-key-setter-duplicate'; field = 'llm-token-limit.counter-key'; edit = {param($s) Edit-Caller $s {param($x) $branch=Get-TestBranch $x byok-group-one-std; $node=$branch.SelectSingleNode('set-variable[@name="byokGroupMonthlyCounterKey"]'); $null=$branch.InsertBefore($node.CloneNode($true),$node)}}},
        @{name = 'jwt-monthly-key-setter-reordered'; field = 'llm-token-limit.counter-key'; edit = {param($s) Edit-Caller $s {param($x) $branch=Get-TestBranch $x byok-group-one-std; $node=$branch.SelectSingleNode('set-variable[@name="byokGroupMonthlyCounterKey"]'); $null=$branch.AppendChild($node)}}},
        @{name = 'jwt-tpm'; field = 'azure-openai-token-limit.tokens-per-minute'; edit = {param($s) Edit-Caller $s {param($x) (Get-TestBranch $x byok-group-one-std).SelectSingleNode('azure-openai-token-limit').SetAttribute('tokens-per-minute','150001')}}},
        @{name = 'jwt-branch-missing'; field = 'branch.exists'; edit = {param($s) Edit-Caller $s {param($x) $node=Get-TestBranch $x byok-group-one-std; $null=$node.ParentNode.RemoveChild($node)}}},
        @{name = 'jwt-branch-duplicate'; field = 'branch.count'; edit = {param($s) Edit-Caller $s {param($x) $node=Get-TestBranch $x byok-group-one-std; $null=$node.ParentNode.AppendChild($node.CloneNode($true))}}},
        @{name = 'jwt-agentic'; field = 'branch.expected'; edit = {param($s) Edit-Caller $s {param($x) $node=(Get-TestBranch $x byok-group-one-std).CloneNode($true); $node.SetAttribute('condition','@((string)context.Variables["byokCallerTier"] == "byok-agentic")'); $null=(Get-TestBranch $x byok-group-one-std).ParentNode.AppendChild($node)}}},
        @{name = 'jwt-double-accounting'; field = 'monthly.outsideSelectedTier'; edit = {param($s) Edit-Caller $s {param($x) $pool=(Get-TestBranch $x byok-group-one-std).SelectSingleNode('llm-token-limit'); $null=$x.SelectSingleNode('/fragment/choose/when[not(contains(@condition,"jwt"))]').AppendChild($pool.CloneNode($true))}}},
        @{name = 'jwt-missing-policy'; field = 'policy.exists'; edit = {param($s) $s.callerPolicy = $null}},
        @{name = 'jwt-mapping-case'; field = 'entra.mapping[BYOK-GROUP-ONE-STD]'; edit = {param($s) Edit-Configuration $s {param($c) ($c.entra.mappings | Where-Object claimValue -CEQ 'BYOK-GROUP-ONE-STD').claimValue = 'byok-group-one-std'}}},
        @{name = 'jwt-mapping-tier'; field = 'okta.mapping[BYOK-GROUP-ONE-STD]'; edit = {param($s) Edit-Configuration $s {param($c) ($c.okta.mappings | Where-Object claimValue -CEQ 'BYOK-GROUP-ONE-STD').tier = 'byok-group-one-pw'}}},
        @{name = 'jwt-mapping-duplicate'; field = 'selector.configuration'; edit = {param($s) Edit-Configuration $s {param($c) $c.entra.mappings += @($c.entra.mappings[0])}}},
        @{name = 'jwt-disabled-issuer'; field = 'entra.enabled'; edit = {param($s) Edit-Configuration $s {param($c) $c.entra.enabled = $false}}},
        @{name = 'jwt-selector-guard'; field = 'policy.xml'; edit = {param($s) Edit-Caller $s {param($x) $node=$x.SelectSingleNode('//set-variable[@name="byokCallerTier"]'); $node.SetAttribute('value',$node.GetAttribute('value')+' /* synthetic-never-report */')}}},
        @{name = 'jwt-label'; field = 'policy.xml'; edit = {param($s) Edit-Caller $s {param($x) (Get-TestBranch $x byok-group-one-std).SelectSingleNode('preceding-sibling::comment()[1]').Value = ' changed group label '}}},
        @{name = 'jwt-unrecognized-condition'; field = 'branch.condition'; edit = {param($s) Edit-Caller $s {param($x) (Get-TestBranch $x byok-group-one-std).SetAttribute('condition','@(true /* synthetic-never-report */)')}}},
        @{name = 'native-unmodeled-group'; field = 'catalog.entry'; edit = {param($s) $s.products += @{name='byok-group-unreviewed-pw'; properties=@{}}}},
        @{name = 'legacy-standard-missing-monthly'; field = 'llm-token-limit.count'; edit = {param($s) Edit-Native $s byok-standard {param($x) $node=$x.SelectSingleNode('//llm-token-limit'); $null=$node.ParentNode.RemoveChild($node)}}},
        @{name = 'legacy-power-monthly-amount'; field = 'llm-token-limit.token-quota'; edit = {param($s) Edit-Caller $s {param($x) (Get-TestBranch $x byok-power).SelectSingleNode('llm-token-limit').SetAttribute('token-quota','18000001')}}},
        @{name = 'agentic-unexpected-monthly'; field = 'llm-token-limit.count'; edit = {param($s) Edit-Native $s byok-agentic {param($x) [xml]$group=$expected.nativePolicies[3].policy; $null=$x.SelectSingleNode('/policies/inbound').AppendChild($x.ImportNode($group.SelectSingleNode('//llm-token-limit'),$true))}}}
    )
    foreach ($case in $cases) {
        $snapshot = New-Snapshot $expected
        & $case.edit $snapshot
        $report = Get-ApimTierConsistencyReport $expected $snapshot $target
        Assert-Condition ($report.status -ceq 'Drift' -and @($report.findings | Where-Object field -CEQ $case.field).Count -gt 0) "Expected explicit drift for $($case.name)/$($case.field)."
        Assert-Condition ((ConvertTo-Json -InputObject $report -Depth 100) -cnotmatch 'synthetic-never-report') 'Reports must not copy policy bodies, credentials or unrecognized expression text.'
    }
    Write-Output "PASS: $($cases.Count) targeted policy/mapping/placement/legacy drift mutations produce explicit findings without exposing raw policy data."

    $snapshot = New-Snapshot $expected
    $snapshot.nativePolicies['byok-group-one-std'] = '<policies><inbound>'
    Assert-Fails { Get-ApimTierConsistencyReport $expected $snapshot $target } 'well-formed encoded XML'
    $snapshot.nativePolicies['byok-group-one-std'] = '<!DOCTYPE policies [<!ENTITY secret SYSTEM "file:///not-read">]><policies>&secret;</policies>'
    Assert-Fails { Get-ApimTierConsistencyReport $expected $snapshot $target } 'well-formed encoded XML'
    $snapshot = New-Snapshot $expected
    Edit-Caller $snapshot {
        param($x)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('byok-group-one-std'))
        (Get-TestBranch $x byok-group-one-std).SetAttribute('condition','@((string)context.Variables["byokCallerTier"] == System.Text.Encoding.UTF8.GetString(Convert.FromBase64String("'+$encoded+'")))')
    }
    $legacyRendering = Get-ApimTierConsistencyReport $expected $snapshot $target
    Assert-Condition ($legacyRendering.status -ceq 'Drift' -and
        @($legacyRendering.findings | Where-Object field -CEQ 'policy.xml').Count -eq 1 -and
        @($legacyRendering.findings | Where-Object field -CEQ 'branch.exists').Count -eq 0) 'Known old Base64 conditions must be understood but reported as stale source XML, not missing tiers.'
    Write-Output 'PASS: malformed/DTD XML fails closed; legacy branch encoding is understood without silently adopting stale policy text.'

    $fixture = New-HttpFixture (New-Snapshot $expected) $expected
    try {
        $report = Invoke-ApimTierConsistencyAudit $fixture.context $expected
        Assert-Condition ($report.status -ceq 'Consistent' -and $fixture.state.Requests.Count -eq 10 -and
            @($fixture.state.Requests | Where-Object { $_ -cnotmatch '\AGET ' -or $_ -match '/subscriptions/[^/]+/subscriptions|listSecrets|/users|/groups' }).Count -eq 0) 'Paged synthetic inspection must use only the ten expected product/policy GETs, never subscription secrets or directory endpoints.'
    } finally { $fixture.context.client.Dispose() }
    foreach ($case in @('foreign-page','repeat-page','incomplete','duplicate-product','wrong-id','http-error','bad-json','missing-policy','unverified-not-found')) {
        $snapshot = New-Snapshot $expected
        $fixture = New-HttpFixture $snapshot $expected
        $first = $serviceId + '/products?api-version=2024-05-01'
        $second = $serviceId + '/products?api-version=2024-05-01&page=2'
        $policy = $serviceId + '/products/byok-group-one-std/policies/policy?api-version=2024-05-01&format=xml'
        try {
            switch ($case) {
                'foreign-page' { $fixture.state.Bodies[$first] = '{"value":[],"nextLink":"https://unapproved.example/products"}' }
                'repeat-page' { $fixture.state.Bodies[$second] = ConvertTo-Json -InputObject @{value=@();nextLink=$target.arm+$second} -Compress }
                'incomplete' { $fixture.state.Bodies[$first] = '{}' }
                'duplicate-product' { $fixture.state.Bodies[$first] = ConvertTo-Json -InputObject @{value=@($snapshot.products[0],$snapshot.products[0])} -Depth 20 -Compress }
                'wrong-id' { $bad=Copy-Value $snapshot.products[0]; $bad.id='/subscriptions/other/products/fake'; $fixture.state.Bodies[$first]=ConvertTo-Json -InputObject @{value=@($bad)} -Depth 20 -Compress }
                'http-error' { $fixture.state.Statuses[$policy]=403; $fixture.state.Bodies[$policy]='synthetic-never-report' }
                'bad-json' { $fixture.state.Bodies[$policy]='synthetic-never-report' }
                'missing-policy' { $fixture.state.Statuses[$policy]=404; $fixture.state.Bodies[$policy]='{"error":{"code":"ResourceNotFound"}}' }
                'unverified-not-found' { $fixture.state.Statuses[$policy]=404; $fixture.state.Bodies[$policy]='{"error":{"code":"Unauthorized"}}' }
            }
            if ($case -ceq 'missing-policy') {
                $report=Invoke-ApimTierConsistencyAudit $fixture.context $expected
                Assert-Condition ($report.status -ceq 'Drift' -and @($report.findings | Where-Object field -CEQ 'policy.exists').Count -eq 1) 'A verified missing policy must be drift, not success.'
            } else {
                Assert-Fails { Invoke-ApimTierConsistencyAudit $fixture.context $expected } 'continuation|incomplete|duplicate|out-of-scope|HTTP 403|malformed JSON|absence'
            }
        } finally { $fixture.context.client.Dispose() }
    }
    Write-Output 'PASS: paged GET-only transport, verified absence, forbidden redirects/pages, partial inventories and HTTP/JSON failures are explicit.'

    $baseParameters = Read-ApimTierJson $parametersPath
    foreach ($case in @('stale-caller','monthly-off','missing-group-mapping','legacy-mapping-removed','agentic-mapped','prefix','source-change')) {
        $parameters = Copy-Value $baseParameters
        switch ($case) {
            'stale-caller' { $parameters.parameters.tierCatalog.value[3].callsPerMinute=61 }
            'monthly-off' { $parameters.parameters.monthlyGroupQuotasEnabled.value=$false }
            'missing-group-mapping' { $parameters.parameters.jwtTiering.value.entra.mappings=@($parameters.parameters.jwtTiering.value.entra.mappings | Where-Object tier -CNE 'byok-group-one-std') }
            'legacy-mapping-removed' { $parameters.parameters.jwtTiering.value.entra.mappings=@($parameters.parameters.jwtTiering.value.entra.mappings | Where-Object tier -CNE 'byok-power') }
            'agentic-mapped' { $parameters.parameters.jwtTiering.value.entra.mappings[0].tier='byok-agentic'; $parameters.parameters.jwtTiering.value.okta.mappings[0].tier='byok-agentic' }
            'prefix' { $parameters.parameters.resourcePrefix.value='audit-' }
        }
        $path=Join-Path $directory ($case+'.json'); $createdFiles.Add($path); Save-ManualPolicyJson $path $parameters
        $custom=Get-ApimTierExpectedPolicies -CatalogPath $catalogPath -CallerParametersPath $path -BicepExecutable $BicepExecutable
        if ($case -ceq 'source-change') {
            Add-Content -LiteralPath $path -Value ' '
            $fixture=New-HttpFixture (New-Snapshot $custom) $custom
            try { Assert-Fails { Invoke-ApimTierConsistencyAudit $fixture.context $custom } 'source changed' }
            finally { $fixture.context.client.Dispose() }
        } else {
            $report=Get-ApimTierConsistencyReport $custom (New-Snapshot $custom) $target
            if ($case -ceq 'prefix') {
                Assert-Condition ($report.status -ceq 'Consistent' -and $custom.callerPolicy.Contains('{{audit-jwt-')) 'Namespace prefixes must apply to named values, not product IDs or shared monthly keys.'
                $fixture=New-HttpFixture (New-Snapshot $custom) $custom
                try { Assert-Condition ((Invoke-ApimTierConsistencyAudit $fixture.context $custom).status -ceq 'Consistent') 'Prefixed caller fragments must be requested explicitly.' }
                finally { $fixture.context.client.Dispose() }
            } else {
                Assert-Condition ($report.status -ceq 'Drift' -and @($report.findings | Where-Object scope -CEQ 'source').Count -gt 0) "Source readiness must not silently accept $case."
            }
        }
    }
    $malformed=Join-Path $directory 'invalid.json'; $createdFiles.Add($malformed)
    Save-ManualPolicyJson $malformed @{parameters=@{}}
    Assert-Fails { Get-ApimTierExpectedPolicies -CatalogPath $catalogPath -CallerParametersPath $malformed -BicepExecutable $BicepExecutable } 'explicit apimName'
    $changedCatalog=Join-Path $directory 'catalog.json'; $createdFiles.Add($changedCatalog)
    $catalog=Read-ApimTierJson $catalogPath -RootKind Array
    $catalog[3].monthlyGroupTokenQuota=$null
    Save-ManualPolicyJson $changedCatalog $catalog
    $custom=Get-ApimTierExpectedPolicies -CatalogPath $changedCatalog -CallerParametersPath $parametersPath -BicepExecutable $BicepExecutable
    Assert-Condition (@($custom.sourceFindings | Where-Object field -CEQ 'catalog.hasMonthlyGroupTokenQuota').Count -eq 1) 'Removing a named pool must not become a clean baseline.'
    $legacyCatalogPath=Join-Path $directory 'legacy-catalog.json'; $createdFiles.Add($legacyCatalogPath)
    $legacyCatalog=Copy-Value @($expected.catalog | Where-Object { -not $_.name.StartsWith('byok-group-',[StringComparison]::Ordinal) })
    foreach ($tier in $legacyCatalog) { $tier.monthlyGroupTokenQuota=$null }
    Save-ManualPolicyJson $legacyCatalogPath $legacyCatalog
    $flat=Copy-Value $baseParameters
    $flat.parameters.jwtTiering.value=@{entra=@{enabled=$false;mappings=@()};okta=@{enabled=$false;claimName='byok_tier';mappings=@()}}
    $flat.parameters.tierCatalog.value=@()
    $flatPath=Join-Path $directory 'flat-caller.json'; $createdFiles.Add($flatPath); Save-ManualPolicyJson $flatPath $flat
    $custom=Get-ApimTierExpectedPolicies -CatalogPath $legacyCatalogPath -CallerParametersPath $flatPath -BicepExecutable $BicepExecutable
    $flatReport=Get-ApimTierConsistencyReport $custom (New-Snapshot $custom) $target
    Assert-Condition ($flatReport.status -ceq 'Consistent' -and $flatReport.summary.catalogJwtTiers -eq 0 -and $flatReport.summary.expectedMonthlyJwtPools -eq 0) 'A legacy-only flat profile must not acquire implicit JWT or group tiers.'
    $resizedCatalogPath=Join-Path $directory 'resized-catalog.json'; $createdFiles.Add($resizedCatalogPath)
    $resizedCatalog=Copy-Value $expected.catalog
    ($resizedCatalog | Where-Object name -CEQ 'byok-group-one-std').monthlyGroupTokenQuota=80000000
    Save-ManualPolicyJson $resizedCatalogPath $resizedCatalog
    $resized=Copy-Value $baseParameters
    ($resized.parameters.tierCatalog.value | Where-Object name -CEQ 'byok-group-one-std').monthlyGroupTokenQuota=80000000
    $resizedPath=Join-Path $directory 'resized-caller.json'; $createdFiles.Add($resizedPath); Save-ManualPolicyJson $resizedPath $resized
    $custom=Get-ApimTierExpectedPolicies -CatalogPath $resizedCatalogPath -CallerParametersPath $resizedPath -BicepExecutable $BicepExecutable
    $resizedReport=Get-ApimTierConsistencyReport $custom (New-Snapshot $custom) $target
    [xml]$resizedCaller=$custom.callerPolicy
    $resizedStandardPool=(Get-TestBranch $resizedCaller 'byok-group-one-std').SelectSingleNode('llm-token-limit')
    $unchangedPowerPool=(Get-TestBranch $resizedCaller 'byok-group-one-pw').SelectSingleNode('llm-token-limit')
    Assert-Condition ($resizedReport.status -ceq 'Consistent' -and
        ($custom.nativePolicies | Where-Object name -CEQ 'byok-group-one-std').policy.Contains('token-quota="80000000"') -and
        ($custom.nativePolicies | Where-Object name -CEQ 'byok-group-one-pw').policy.Contains('token-quota="4000000"') -and
        $resizedStandardPool.GetAttribute('token-quota') -ceq '80000000' -and
        $unchangedPowerPool.GetAttribute('token-quota') -ceq '4000000') 'Independent synthetic adjustments must reach both native and JWT policies without changing the paired group.'
    Write-Output 'PASS: source readiness, legacy flat mode, independent group adjustments, namespace prefixes and mid-scan source changes are covered.'

    foreach ($status in @('Consistent','Drift')) {
        $snapshot=New-Snapshot $expected
        if ($status -ceq 'Drift') { $snapshot.nativePolicies['byok-group-one-std']=$null }
        $report=Get-ApimTierConsistencyReport $expected $snapshot $target
        $path=Join-Path $directory ($status+'-report.json'); $createdFiles.Add($path)
        $completion=Save-ApimTierConsistencyReport $report $path
        Assert-Condition ($completion.exitCode -eq $(if($status -ceq 'Consistent'){0}else{2}) -and
            (Read-ApimTierJson $path).status -ceq $status) 'CLI completion must save the structured report and return the required pass/drift exit code.'
        Assert-Fails { Save-ApimTierConsistencyReport $report $path } 'already exists'
    }
    $cli=Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\check-apim-tier-consistency.ps1') -Raw
    Assert-Condition ($cli.Contains('exit $completion.exitCode') -and $cli -cnotmatch 'deployment group|listSecrets|regenerate-key|--method (put|post|delete)') 'The CLI must propagate its tested completion code without a mutation surface.'
    Write-Output 'PASS: reports are create-once, pass exits 0, drift exits 2, inspection errors throw and no repair/key/model operation exists.'
} finally {
    foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name], 'Process') }
    foreach ($path in $createdFiles) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force } }
    Remove-Item -LiteralPath $directory -Force
}
