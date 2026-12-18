#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\..'
. (Join-Path $root 'scripts\manual-policy-rollout-helpers.ps1')

function Assert-Cutoff([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-CutoffFailure([scriptblock]$Action, [string]$Message) {
    $failed = $false
    try { $null = & $Action } catch { $failed = $true }
    Assert-Cutoff $failed $Message
}

$fragmentSource = Get-Content (Join-Path $root 'policies\fragments\byok-enforce-group-monthly-cutoff.xml') -Raw
Assert-Cutoff (-not $fragmentSource.Contains('new FormatException')) 'The APIM policy must not reference unsupported System.FormatException expressions.'
$fragment = Read-ManualPolicyXmlDocument $fragmentSource fragment
$expressions = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
foreach ($node in $fragment.SelectNodes('//@* | //value | //set-body')) {
    $text = if ($node -is [Xml.XmlAttribute]) { $node.Value } else { $node.InnerText }
    if ($text.StartsWith('@', [StringComparison]::Ordinal) -and -not $expressions.ContainsKey($text)) {
        $expressions[$text] = $expressions.Count
    }
}
$methods = foreach ($entry in $expressions.GetEnumerator()) {
    $expression = $entry.Key
    $body = $expression.Substring(2, $expression.Length - 3).Replace('DateTime.UtcNow', 'context.UtcNow')
    if ($expression.StartsWith('@(')) { $body = 'return ' + $body + ';' }
    'private static object E' + $entry.Value + '(Context context) {' + $body + '}'
}
$cases = foreach ($entry in $expressions.GetEnumerator()) { 'case ' + $entry.Value + ': return E' + $entry.Value + '(context);' }
$types = @'
using System;
using System.Collections.Generic;
using System.Linq;
namespace GroupMonthlyCutoffFixture {
    public sealed class Product { public string Id; }
    public sealed class Response {
        public int StatusCode = 200;
        public string Reason = "OK";
        public byte[] Body = System.Text.Encoding.UTF8.GetBytes("original");
        public Dictionary<string,string[]> Headers = new Dictionary<string,string[]>(StringComparer.OrdinalIgnoreCase);
    }
    public sealed class Context {
        public Product Product = new Product { Id = "byok-group-two-pwr" };
        public Dictionary<string,object> Variables = new Dictionary<string,object>(StringComparer.Ordinal);
        public Response Response = new Response();
        public DateTime UtcNow = new DateTime(2026,11,7,12,0,0,DateTimeKind.Utc);
    }
    public static class Expressions {
        public static object Evaluate(int id, Context context) {
            switch(id) { __CASES__ default: throw new ArgumentOutOfRangeException("id"); }
        }
        __METHODS__
    }
}
'@.Replace('__CASES__', ($cases -join "`n")).Replace('__METHODS__', ($methods -join "`n"))
$references = @((Get-ChildItem -LiteralPath (Join-Path $PSHOME 'ref') -Filter '*.dll').FullName) + @([Newtonsoft.Json.Linq.JObject].Assembly.Location)
$null = Add-Type -TypeDefinition $types -ReferencedAssemblies $references -CompilerOptions @('/langversion:7.3', '/nowarn:1701')

function Invoke-CutoffExpression([string]$Text, $Context) {
    if (-not $Text.StartsWith('@', [StringComparison]::Ordinal)) { return $Text }
    [GroupMonthlyCutoffFixture.Expressions]::Evaluate($expressions[$Text], $Context)
}

function Invoke-CutoffStatements([Xml.XmlNode]$Parent, $Context, $Evidence) {
    foreach ($node in $Parent.ChildNodes) {
        if ($node -isnot [Xml.XmlElement]) { continue }
        switch ($node.LocalName) {
            'choose' {
                $branch = $null
                foreach ($when in $node.SelectNodes('when')) {
                    if (Invoke-CutoffExpression $when.GetAttribute('condition') $Context) { $branch = $when; break }
                }
                if ($null -eq $branch) { $branch = $node.SelectSingleNode('otherwise') }
                if ($null -ne $branch) { Invoke-CutoffStatements $branch $Context $Evidence }
            }
            'set-variable' { $Context.Variables[$node.GetAttribute('name')] = Invoke-CutoffExpression $node.GetAttribute('value') $Context }
            'return-response' { Invoke-CutoffStatements $node $Context $Evidence }
            'set-status' { $Context.Response.StatusCode = [int]$node.GetAttribute('code'); $Context.Response.Reason = $node.GetAttribute('reason') }
            'set-header' { $Context.Response.Headers[$node.GetAttribute('name')] = [string[]]@((Invoke-CutoffExpression $node.SelectSingleNode('value').InnerText $Context)) }
            'set-body' { $Context.Response.Body = [Text.Encoding]::UTF8.GetBytes([string](Invoke-CutoffExpression $node.InnerText $Context)) }
            'emit-metric' {
                $dimensions = [ordered]@{}
                foreach ($dimension in $node.SelectNodes('dimension')) { $dimensions[$dimension.GetAttribute('name')] = Invoke-CutoffExpression $dimension.GetAttribute('value') $Context }
                $Evidence.metrics.Add(@{name=$node.GetAttribute('name');value=$node.GetAttribute('value');dimensions=$dimensions})
            }
            'trace' { $Evidence.logs.Add($node.SelectSingleNode('message').InnerText) }
            default { throw "Unsupported cutoff statement: $($node.LocalName)" }
        }
    }
}

function New-CutoffState([string]$Period = '2026-11', [array]$Blocked = @(), [string]$Surface = 'native', [array]$Warnings = @()) {
    [ordered]@{version=1;period=$Period;pool_surface=$Surface;blocked=$Blocked;warnings=$Warnings} | ConvertTo-Json -Depth 10 -Compress
}

function Invoke-Cutoff([string]$State, [string]$Method = 'subscriptionKey', [string]$Group = 'byok-group-two-pwr', [DateTime]$UtcNow = [DateTime]::Parse('2026-11-07T12:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)) {
    $encodedState = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($State))
    $documentText = $fragmentSource.Replace('{{byok-group-monthly-cutoff-native-state}}', $encodedState).
        Replace('{{byok-group-monthly-cutoff-jwt-state}}', $encodedState)
    $document = Read-ManualPolicyXmlDocument $documentText fragment
    $context = [GroupMonthlyCutoffFixture.Context]::new()
    $context.UtcNow = $UtcNow
    $context.Product.Id = $Group
    $context.Variables['callerAuthMethod'] = $Method
    if ($Method -ceq 'entraJwt' -or $Method -ceq 'oktaJwt') { $context.Variables['byokCallerTier'] = $Group }
    $context.Response.Headers['Content-Type'] = [string[]]@('application/json')
    $evidence = @{logs=[Collections.Generic.List[string]]::new();metrics=[Collections.Generic.List[object]]::new()}
    Invoke-CutoffStatements $document.DocumentElement $context $evidence
    @{context=$context;evidence=$evidence}
}

foreach ($method in @('subscriptionKey','entraJwt','oktaJwt')) {
    $group = if ($method -ceq 'subscriptionKey') { 'byok-group-two-pwr' } else { 'byok-group-one-std' }
    $surface = if ($method -ceq 'subscriptionKey') { 'native' } else { 'jwt' }
    $blockedState = New-CutoffState '2026-11' @($group) $surface
    $result = Invoke-Cutoff $blockedState $method $group
    $body = [Text.Encoding]::UTF8.GetString($result.context.Response.Body) | ConvertFrom-Json -AsHashtable
    $surface = if ($method -ceq 'subscriptionKey') { 'native' } else { 'jwt' }
    Assert-Cutoff ($result.context.Response.StatusCode -eq 429 -and
        $result.context.Response.Headers['x-byok-group-monthly-reconciled-cutoff'][0] -ceq 'true' -and
        $result.context.Response.Headers['x-ms-error-code'][0] -ceq 'GroupMonthlyTokenQuotaExceeded' -and
        $result.context.Response.Headers['Retry-After'][0] -ceq '2030400' -and
        $result.context.Response.Headers['x-byok-group-monthly-pool-surface'][0] -ceq $surface -and
        $body.error.code -ceq 'GroupMonthlyTokenQuotaExceeded' -and $body.error.enforcement_source -ceq 'reconciled_telemetry') 'Native, Entra JWT and Okta JWT must use the same authoritative monthly decision.'
}

$combinedWarningState = New-CutoffState '2026-11' @() 'native' @(
    [ordered]@{group='byok-group-two-pwr';used_tokens=15300000;token_limit=18000000;warning_threshold_percent=85}
)
$combinedWarning = Invoke-Cutoff $combinedWarningState
$combinedDecision = $combinedWarning.context.Variables['byokGroupMonthlyCutoffDecision'] | ConvertFrom-Json -AsHashtable
Assert-Cutoff ($combinedWarning.context.Response.StatusCode -eq 200 -and
    $combinedDecision.action -ceq 'allow' -and $combinedDecision.reason -ceq 'combined_warning' -and
    $combinedDecision.combined_used_tokens -eq 15300000 -and $combinedDecision.combined_token_limit -eq 18000000 -and
    $combinedDecision.combined_warning_threshold_percent -eq 85 -and $combinedWarning.evidence.metrics.Count -eq 1 -and
    $combinedWarning.evidence.metrics[0].name -ceq 'copilot_byok_group_monthly_warning' -and
    $combinedWarning.evidence.metrics[0].dimensions.group -ceq 'byok-group-two-pwr' -and
    $combinedWarning.evidence.metrics[0].dimensions.threshold_percent -ceq '85') 'A combined 85% state must be available to the outbound warning emitter without blocking the request.'

foreach ($retryCase in @(
    @{period='2026-11';time='2026-11-30T23:59:59Z';expected='1'},
    @{period='2026-12';time='2026-12-31T23:59:59Z';expected='1'}
)) {
    $state = New-CutoffState $retryCase.period @('byok-group-two-pwr') 'native'
    $result = Invoke-Cutoff $state 'subscriptionKey' 'byok-group-two-pwr' ([DateTime]::Parse($retryCase.time, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind))
    Assert-Cutoff ($result.context.Response.Headers['Retry-After'][0] -ceq $retryCase.expected) 'Retry-After must count down to the exact UTC month boundary, including year rollover.'
}

foreach ($case in @(
    @{method='subscriptionKey';group='byok-group-one-std';state=(New-CutoffState '2026-11' @('byok-group-two-pwr') 'native')},
    @{method='entraJwt';group='byok-group-two-pwr';state=(New-CutoffState '2026-11' @('byok-group-one-std') 'jwt')}
)) {
    $result = Invoke-Cutoff $case.state $case.method $case.group
    Assert-Cutoff ($result.context.Response.StatusCode -eq 200 -and
        [Text.Encoding]::UTF8.GetString($result.context.Response.Body) -ceq 'original' -and $result.evidence.logs.Count -eq 0) 'A native or JWT block must not cross into the other independent counter surface.'
}

$legacyFourPropertyState = '{"version":1,"period":"2026-11","pool_surface":"native","blocked":[]}'
$legacyResult = Invoke-Cutoff $legacyFourPropertyState
Assert-Cutoff ($legacyResult.context.Response.StatusCode -eq 200 -and $legacyResult.evidence.logs.Count -eq 0) 'The warning-capable fragment must remain compatible with the prior four-property disabled/current state during rollout.'

foreach ($state in @(
    (New-CutoffState '2026-10' @('byok-group-two-pwr') 'native'),
    (New-CutoffState 'disabled' @())
)) {
    $result = Invoke-Cutoff $state
    Assert-Cutoff ($result.context.Response.StatusCode -eq 200 -and $result.evidence.logs.Count -eq 0) 'A different period or disabled state must preserve the request safely.'
}

foreach ($invalid in @(
    'not-json',
    '{"version":2,"period":"2026-11","pool_surface":"native","blocked":[]}',
    '{"version":1,"period":"2026-11","pool_surface":"jwt","blocked":[]}',
    '{"version":1,"period":"2026-11","pool_surface":"native","blocked":["BYOK-GROUP-TWO-PWR"]}',
    '{"version":1,"period":"2026-11","pool_surface":"native","blocked":["byok-group-two-pwr","byok-group-two-pwr"]}'
)) {
    $result = Invoke-Cutoff $invalid
    Assert-Cutoff ($result.context.Response.StatusCode -eq 200 -and [Text.Encoding]::UTF8.GetString($result.context.Response.Body) -ceq 'original' -and
        $result.evidence.logs.Count -eq 1) "Malformed, mismatched or duplicate state must fail open through the existing platform limiter and emit one diagnostic ($invalid; status=$($result.context.Response.StatusCode); logs=$($result.evidence.logs.Count))."
}

$maxState = New-CutoffState '2026-11' @(1..40 | ForEach-Object {'byok-group-'+$_}) 'native'
$result = Invoke-Cutoff $maxState
Assert-Cutoff ($result.context.Response.StatusCode -eq 200 -and $result.evidence.logs.Count -eq 0) 'The reviewed forty-entry state bound must remain valid and not block an unrelated group.'
$catalog = @(0..39 | ForEach-Object { [pscustomobject]@{name="byok-group-$_";monthlyGroupTokenQuota=90000000} })
$allCatalogBlocked = New-CutoffState '2026-11' @($catalog | Where-Object {$null -ne $_.monthlyGroupTokenQuota} | ForEach-Object name) 'native'
$encodedCatalogState = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($allCatalogBlocked))
Assert-Cutoff ($encodedCatalogState.Length -le 4096) 'The Base64 state for every reviewed monthly pool must remain within the conservative 4096-character named-value budget.'
$overMaxState = New-CutoffState '2026-11' @(1..41 | ForEach-Object {'byok-group-'+$_}) 'native'
$result = Invoke-Cutoff $overMaxState
Assert-Cutoff ($result.context.Response.StatusCode -eq 200 -and $result.evidence.logs.Count -eq 1) 'State above the forty-entry safety bound must fail open with one diagnostic.'

$callerBicep = Get-Content (Join-Path $root 'infra\modules\apim-caller-auth.bicep') -Raw
$foundryBicep = Get-Content (Join-Path $root 'infra\modules\apim-foundry-api.bicep') -Raw
$reconcilerBicep = Get-Content (Join-Path $root 'infra\group-monthly-cutoff-reconciler.bicep') -Raw
$stateBicep = Get-Content (Join-Path $root 'infra\modules\apim-group-quota-cutoff-state.bicep') -Raw
$mainBicep = Get-Content (Join-Path $root 'infra\main.bicep') -Raw
$proxyBicep = Get-Content (Join-Path $root 'samples\byok-proxy\modules\proxy-apim.bicep') -Raw
Assert-Cutoff ($callerBicep.Contains("'byok-enforce-group-monthly-cutoff'") -and
    $stateBicep.Contains('byok-group-monthly-cutoff-native-state') -and
    $stateBicep.Contains('byok-group-monthly-cutoff-jwt-state') -and
    -not $callerBicep.Contains("'byok-group-monthly-cutoff-native-state'") -and
    $foundryBicep.Contains('<include-fragment fragment-id="byok-enforce-group-monthly-cutoff" />') -and
    $mainBicep.Contains("module apimGroupQuotaCutoffState 'modules/apim-group-quota-cutoff-state.bicep'") -and
    $mainBicep.Contains("module apimGroupCallerQuotaCutoffState 'modules/apim-group-caller-quota-cutoff-state.bicep'") -and
    $mainBicep.Contains('apimGroupCallerQuotaCutoffState') -and
    $proxyBicep.Contains("module groupCutoffState '../../../infra/modules/apim-group-quota-cutoff-state.bicep'") -and
    $proxyBicep.Contains("module callerCutoffState '../../../infra/modules/apim-group-caller-quota-cutoff-state.bicep'") -and
    $proxyBicep.Contains("resourcePrefix: 'proxy-'") -and
    $proxyBicep.Contains('dependsOn: [groupCutoffState, callerCutoffState]')) 'The shared native/JWT inference path must compose one cutoff fragment after the matching main or standalone state named values exist.'
Assert-Cutoff ($reconcilerBicep.Contains("param deployReconciler bool = false") -and
    $reconcilerBicep.Contains('param workflowEnabled bool = false') -and
    $reconcilerBicep.Contains('param grantQueryAccess bool = false') -and
    $reconcilerBicep.Contains('param grantNamedValueWrite bool = false') -and
    $stateBicep.Contains('param enabled bool = false') -and
    $stateBicep.Contains('displayName: state.name')) 'Production reconciliation, workflow activation, RBAC grants and state creation must default off; APIM display names must remain identifier-safe.'
Assert-Cutoff ($reconcilerBicep.Contains("frequency: 'Minute'") -and $reconcilerBicep.Contains('interval: recurrenceMinutes') -and
    $reconcilerBicep.Contains('startofmonth(now())') -and $reconcilerBicep.Contains('used_tokens >= token_limit') -and
    $reconcilerBicep.Contains('by Tier') -and
    $reconcilerBicep.Contains('let CombinedWarningRows = Usage') -and
    $reconcilerBicep.Contains('Blocked = make_list(group)') -and
    $reconcilerBicep.Contains('Blocked = toscalar(CombinedBlocked)') -and
    $reconcilerBicep.Contains('Warnings = toscalar(CombinedWarnings)') -and
    $reconcilerBicep.Contains('datatable(PoolSurface:string, SortOrder:int) ["native", 1, "jwt", 2]') -and
    $reconcilerBicep.Contains('"pool_surface", PoolSurface') -and $reconcilerBicep.Contains('retryPolicy: {') -and
    $reconcilerBicep.Contains("type: 'None'")) 'The reconciler must use the reviewed five-minute, no-retry actual-token query contract.'
Assert-Cutoff ($stateBicep.Contains('displayName: state.name') -and
    $reconcilerBicep.Contains('displayName: stateNamedValueNames[0]') -and
    $reconcilerBicep.Contains('displayName: stateNamedValueNames[1]')) 'APIM named-value displayName values must use resource-safe names without spaces.'
Assert-Cutoff ([regex]::Matches($reconcilerBicep, [regex]::Escape("method: 'PUT'")).Count -eq 4 -and
    $reconcilerBicep.Contains('uri: ''${armAudience}${apim.id}/namedValues/${stateNamedValueNames[0]}?api-version=2024-05-01''') -and
    $reconcilerBicep.Contains('uri: ''${armAudience}${apim.id}/namedValues/${stateNamedValueNames[1]}?api-version=2024-05-01''') -and
    $reconcilerBicep.Contains('uri: ''${armAudience}${apim.id}/namedValues/${stateNamedValueNames[2]}?api-version=2024-05-01''') -and
    $reconcilerBicep.Contains("roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '312a565d-c81f-4fd8-895a-4e21e48d571c')") -and
    $reconcilerBicep.Contains('scope: cutoffStates[index]')) 'The reconciler must write only the exact APIM state resource through managed identity and an exact-scope role assignment.'

& $BicepExecutable build (Join-Path $root 'infra\group-monthly-cutoff-reconciler.bicep') --outfile (Join-Path $env:TEMP 'group-monthly-cutoff-reconciler.json')
if ($LASTEXITCODE) { throw 'Cutoff reconciler Bicep did not compile.' }
& $BicepExecutable build (Join-Path $root 'infra\modules\apim-group-quota-cutoff-state.bicep') --outfile (Join-Path $env:TEMP 'apim-group-quota-cutoff-state.json')
if ($LASTEXITCODE) { throw 'Cutoff state Bicep did not compile.' }
Remove-Item (Join-Path $env:TEMP 'group-monthly-cutoff-reconciler.json'),(Join-Path $env:TEMP 'apim-group-quota-cutoff-state.json') -Force
Write-Output 'PASS: combined native/JWT current-month authoritative cutoff, synchronized state surfaces, malformed/stale-state diagnostics, default-off RBAC/workflow and exact-scope managed write.'
