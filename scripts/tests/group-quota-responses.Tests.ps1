#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\..'
. (Join-Path $root 'scripts\manual-policy-rollout-helpers.ps1')
. (Join-Path $root 'scripts\apim-group-quota-responses.ps1')
. (Join-Path $PSScriptRoot 'caller-tier-rendering-helpers.ps1')
$directory = Join-Path $root ('.tools\group-quota-response-tests\' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $directory
$owned = [Collections.Generic.List[string]]::new()

function Assert-QuotaResponse([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-QuotaResponseFailure([scriptblock]$Action, [string]$Message) {
    $failed = $false
    try { $null = & $Action } catch { $failed = $true }
    Assert-QuotaResponse $failed $Message
}

function Build-QuotaFixture([string]$Source, [string]$Name, [switch]$Template) {
    $path = Join-Path $directory $Name
    $owned.Add($path)
    if ($Template) { & $BicepExecutable build (Join-Path $root $Source) --outfile $path }
    else { & $BicepExecutable build-params (Join-Path $root $Source) --outfile $path }
    if ($LASTEXITCODE) { throw "Quota-response fixture did not compile: $Source" }
    Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -Depth 100
}

try {
    $package = (Build-QuotaFixture 'samples\byok-proxy\caller-policies.bicepparam' 'package.json').parameters.callerPackage.value
    $monthly = (Build-QuotaFixture 'scripts\tests\monthly-group-quota-render.bicepparam' 'monthly.json').parameters
    $monthlyCount = @($monthly.nativePolicies.value | Where-Object { $_.policy -match 'token-quota-period="Monthly"' }).Count
    $consumers = (Build-QuotaFixture 'scripts\tests\group-quota-response-render.bicepparam' 'consumers.json').parameters.consumers.value
    $alertTemplate = Build-QuotaFixture 'infra\modules\apim-group-quota-alerts.bicep' 'alerts.json' -Template
    Assert-QuotaResponse ($package.monthlyGroupQuotaResponses.version -eq 1 -and
        ($package.monthlyGroupQuotaResponses.thresholds -join ',') -ceq '75,85,95' -and
        $package.monthlyGroupQuotaResponses.warnings -cnotmatch '__BYOK_' -and
        $package.monthlyGroupQuotaResponses.error -cnotmatch '__BYOK_') 'The shared response package must be complete and use the requested thresholds.'
    $warningDocument = Read-ManualPolicyXmlDocument ('<fragment>' + $package.monthlyGroupQuotaResponses.warnings + '</fragment>') fragment
    $errorDocument = Read-ManualPolicyXmlDocument ('<fragment>' + $package.monthlyGroupQuotaResponses.error + '</fragment>') fragment

    function New-QuotaMetadata([string]$Group, [int]$Quota) {
        $counter = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('byok:group-monthly-tokens:' + $Group.ToLowerInvariant()))
        [xml]('<fragment>' + $package.tiering.groupMonthlyTokenQuotaTemplate.
            Replace('__BYOK_GROUP_COUNTER_KEY__', $counter).
            Replace('__BYOK_GROUP_TOKEN_QUOTA__', [string]$Quota).
            Replace('__BYOK_GROUP_NAME__', (Get-CallerTierCommentLabel $Group.ToLowerInvariant())) + '</fragment>')
    }

    $metadataDocument = New-QuotaMetadata 'byok-group-one-std' 90000000
    $expressions = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    foreach ($document in @($warningDocument, $errorDocument, $metadataDocument)) {
        foreach ($node in $document.SelectNodes('//@* | //value | //set-body')) {
            $text = if ($node -is [Xml.XmlAttribute]) { $node.Value } else { $node.InnerText }
            if ($text.StartsWith('@', [StringComparison]::Ordinal) -and -not $expressions.ContainsKey($text)) {
                $expressions[$text] = $expressions.Count
            }
        }
    }
    Assert-QuotaResponse (@($expressions.Keys | Where-Object { $_ -match 'System\.Globalization|\.Kind\b|\.ToUniversalTime\s*\(' }).Count -eq 0) 'Gateway expressions must not require globalization types or DateTime members absent from the APIM whitelist.'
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
namespace GroupQuotaResponseFixture {
    public sealed class Response {
        public int StatusCode = 200;
        public string Reason = "OK";
        public byte[] Body = System.Text.Encoding.UTF8.GetBytes("data: {\"id\":\"original\"}\n\ndata: [DONE]\n\n");
        public Dictionary<string,string[]> Headers = new Dictionary<string,string[]>(StringComparer.OrdinalIgnoreCase);
    }
    public sealed class Error {
        public string PolicyId;
        public string Reason;
    }
    public sealed class Subscription {
        public string Id = "synthetic-native-subscription";
    }
    public sealed class Context {
        public Subscription Subscription = new Subscription();
        public Dictionary<string,object> Variables = new Dictionary<string,object>(StringComparer.Ordinal);
        public Dictionary<string,string> RequestHeaders = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
        public Response Response = new Response();
        public Error LastError;
        public DateTime UtcNow = new DateTime(2026,10,26,12,0,0,DateTimeKind.Utc);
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

    function Invoke-QuotaExpression([string]$Text, $Context) {
        if (-not $Text.StartsWith('@', [StringComparison]::Ordinal)) { return $Text }
        if (-not $expressions.ContainsKey($Text)) {
            # Counter literals and scalar allowance setters vary with each rendered group.
            if ($Text -cmatch '\A@\((?<quota>[0-9]{1,10})\)\z') { return [int]$Matches.quota }
            if ($Text -cmatch '\A@\(System\.Text\.Encoding\.UTF8\.GetString\(Convert\.FromBase64String\("(?<counter>[A-Za-z0-9+/=]+)"\)\)\)\z') {
                return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches.counter))
            }
            throw 'The interpreter encountered an uncompiled policy expression.'
        }
        [GroupQuotaResponseFixture.Expressions]::Evaluate($expressions[$Text], $Context)
    }

    function Invoke-QuotaStatements([Xml.XmlNode]$Parent, $Context, $Evidence) {
        foreach ($node in $Parent.ChildNodes) {
            if ($node -isnot [Xml.XmlElement]) { continue }
            switch ($node.LocalName) {
                'choose' {
                    $branch = $null
                    foreach ($when in $node.SelectNodes('when')) {
                        if (Invoke-QuotaExpression $when.GetAttribute('condition') $Context) { $branch = $when; break }
                    }
                    if ($null -eq $branch) { $branch = $node.SelectSingleNode('otherwise') }
                    if ($null -ne $branch) { Invoke-QuotaStatements $branch $Context $Evidence }
                }
                'set-variable' { $Context.Variables[$node.GetAttribute('name')] = Invoke-QuotaExpression $node.GetAttribute('value') $Context }
                'set-header' {
                    $name = $node.GetAttribute('name')
                    if ($node.GetAttribute('exists-action') -ceq 'delete') { $null = $Context.Response.Headers.Remove($name) }
                    else { $Context.Response.Headers[$name] = [string[]]@((Invoke-QuotaExpression $node.SelectSingleNode('value').InnerText $Context)) }
                }
                'set-status' { $Context.Response.StatusCode = [int]$node.GetAttribute('code'); $Context.Response.Reason = $node.GetAttribute('reason') }
                'set-body' { $Context.Response.Body = [Text.Encoding]::UTF8.GetBytes([string](Invoke-QuotaExpression $node.InnerText $Context)) }
                'emit-metric' {
                    $dimensions = [ordered]@{}
                    foreach ($dimension in $node.SelectNodes('dimension')) { $dimensions[$dimension.GetAttribute('name')] = Invoke-QuotaExpression $dimension.GetAttribute('value') $Context }
                    $Evidence.metrics.Add(@{name=$node.GetAttribute('name');value=$node.GetAttribute('value');dimensions=$dimensions})
                }
                'trace' { $Evidence.logs.Add(@{severity=$node.GetAttribute('severity');message=$node.SelectSingleNode('message').InnerText}) }
                default { throw "Unsupported response statement in executable fixture: $($node.LocalName)" }
            }
        }
    }

    function New-QuotaContext([int]$Quota = 90000000, [long]$Remaining = 90000000, [string]$Group = 'byok-group-one-std', [string]$AuthMethod = 'subscriptionKey') {
        $context = [GroupQuotaResponseFixture.Context]::new()
        $metadata = New-QuotaMetadata $Group $Quota
        foreach ($setter in $metadata.SelectNodes('/fragment/set-variable')) {
            $context.Variables[$setter.GetAttribute('name')] = Invoke-QuotaExpression $setter.GetAttribute('value') $context
        }
        Assert-QuotaResponse ((Invoke-QuotaExpression $metadata.SelectSingleNode('/fragment/llm-token-limit').GetAttribute('counter-key') $context) -ceq
            $context.Variables['byokGroupMonthlyCounterKey']) 'The actual compact limiter expression must resolve to its canonical counter metadata.'
        $context.Variables['byokGroupMonthlyTokensRemaining'] = $Remaining
        $context.Variables['callerAuthMethod'] = $AuthMethod
        if ($AuthMethod -cne 'subscriptionKey') { $context.Subscription = $null }
        $context.RequestHeaders['x-byok-group'] = 'untrusted-different-group'
        $context.Response.Headers['Content-Type'] = [string[]]@('text/event-stream')
        $context.Response.Headers['x-byok-calls-remaining'] = [string[]]@('17')
        $context.Response.Headers['x-byok-group-monthly-tokens-remaining'] = [string[]]@([string]$Remaining)
        return $context
    }

    function New-QuotaEvidence {
        @{metrics=[Collections.Generic.List[object]]::new();logs=[Collections.Generic.List[object]]::new()}
    }

    foreach ($quota in @(100, 12345, 90000000, [int]::MaxValue)) {
        foreach ($threshold in @(75, 85, 95)) {
            $at = [long][math]::Ceiling(([decimal]$quota * $threshold) / 100)
            foreach ($used in @(($at - 1), $at)) {
                $context = New-QuotaContext $quota ($quota - $used)
                $body = [Convert]::ToBase64String($context.Response.Body)
                $evidence = New-QuotaEvidence
                Invoke-QuotaStatements $warningDocument.DocumentElement $context $evidence
                Invoke-QuotaStatements $warningDocument.DocumentElement $context $evidence
                $expected = if ($used * 100 -ge [long]$quota * 95) {95} elseif ($used * 100 -ge [long]$quota * 85) {85} elseif ($used * 100 -ge [long]$quota * 75) {75} else {0}
                Assert-QuotaResponse ($context.Response.StatusCode -eq 200 -and
                    [Convert]::ToBase64String($context.Response.Body) -ceq $body -and
                    $context.Response.Headers['Content-Type'][0] -ceq 'text/event-stream' -and
                    $context.Response.Headers['x-byok-calls-remaining'][0] -ceq '17' -and
                    $context.Response.Headers['x-byok-group-monthly-tokens-remaining'][0] -ceq [string]($quota - $used)) 'Warnings must preserve status, SSE bytes and existing headers.'
                Assert-QuotaResponse ($context.Response.Headers['x-byok-group-monthly-token-limit'][0] -ceq [string]$quota -and
                    $context.Response.Headers['x-byok-group-monthly-group'][0] -ceq 'byok-group-one-std' -and
                $context.Response.Headers['x-byok-group-monthly-pool-surface'][0] -ceq 'native' -and
                $context.Response.Headers['x-byok-group-monthly-reset-utc'][0] -ceq '2026-11-01T00:00:00Z' -and
                    $evidence.logs.Count -eq 0) 'Warnings must use trusted, dynamically configured group metadata.'
                if ($expected) {
                    Assert-QuotaResponse ($context.Response.Headers['x-byok-group-monthly-warning'][0] -ceq [string]$expected -and
                        $evidence.metrics.Count -eq 1 -and
                        $evidence.metrics[0].name -ceq $package.monthlyGroupQuotaResponses.metricName -and
                        $evidence.metrics[0].dimensions.threshold_percent -ceq [string]$expected -and
                        $evidence.metrics[0].dimensions.token_limit -ceq [string]$quota -and
                        $evidence.metrics[0].dimensions.quota_period -ceq '2026-10' -and
                        $evidence.metrics[0].dimensions.pool_surface -ceq 'native' -and
                        $evidence.metrics[0].dimensions.Count -eq 5) 'Exact threshold boundaries must emit only the highest warning once across inherited scopes.'
                } else {
                    Assert-QuotaResponse (-not $context.Response.Headers.ContainsKey('x-byok-group-monthly-warning') -and $evidence.metrics.Count -eq 0) 'No early warning may appear below 75%.'
                }
            }
        }
    }
    Write-Output 'PASS: exact one-token 75/85/95 boundaries, independently varied allowances and inherited-scope deduplication preserve successful/SSE responses.'

    foreach ($remaining in @(-1L, [long]::MinValue, 90000001L, [long]::MaxValue)) {
        $context = New-QuotaContext 90000000 $remaining
        $evidence = New-QuotaEvidence
        Invoke-QuotaStatements $warningDocument.DocumentElement $context $evidence
        $percent = [double]::Parse($context.Response.Headers['x-byok-group-monthly-usage-percent-estimate'][0], [Globalization.CultureInfo]::InvariantCulture)
        Assert-QuotaResponse ($percent -eq $(if ($remaining -lt 0) {100} else {0}) -and $evidence.logs.Count -eq 0) 'Estimated-counter bounds must not overflow or fabricate an exact remaining balance.'
    }
    foreach ($invalid in @('missing', 'not-a-number', '1.25', '9223372036854775808', '-9223372036854775809', ' 1', "1`n")) {
        $context = New-QuotaContext
        $body = [Convert]::ToBase64String($context.Response.Body)
        if ($invalid -ceq 'missing') { $null = $context.Variables.Remove('byokGroupMonthlyTokensRemaining') }
        else { $context.Variables['byokGroupMonthlyTokensRemaining'] = $invalid }
        $evidence = New-QuotaEvidence
        Invoke-QuotaStatements $warningDocument.DocumentElement $context $evidence
        Assert-QuotaResponse ($evidence.logs.Count -eq 1 -and $evidence.logs[0].severity -ceq 'error' -and
            $evidence.metrics.Count -eq 0 -and -not $context.Response.Headers.ContainsKey('x-byok-group-monthly-warning') -and
            [Convert]::ToBase64String($context.Response.Body) -ceq $body) 'Missing or invalid estimates must be diagnosed, never silently treated as zero usage.'
    }

    foreach ($case in @(
        @{date='2024-02-28T23:59:59Z';reset='2024-03-01T00:00:00Z';period='2024-02'},
        @{date='2024-02-29T23:59:59Z';reset='2024-03-01T00:00:00Z';period='2024-02'},
        @{date='2025-02-28T23:59:59Z';reset='2025-03-01T00:00:00Z';period='2025-02'},
        @{date='2026-12-31T23:59:59Z';reset='2027-01-01T00:00:00Z';period='2026-12'}
    )) {
        $context = New-QuotaContext 80000000 100
        $context.UtcNow = [DateTime]::Parse($case.date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        $context.Variables['byokGroupMonthlyQuotaStartedUtc'] = $context.UtcNow
        $context.Response.StatusCode = 403
        $context.LastError = [GroupQuotaResponseFixture.Error]@{PolicyId='byok-group-monthly-byok-group-one-std';Reason='QuotaExceeded'}
        $evidence = New-QuotaEvidence
        Invoke-QuotaStatements $errorDocument.DocumentElement $context $evidence
        $bodyText = [Text.Encoding]::UTF8.GetString($context.Response.Body)
        $body = $bodyText | ConvertFrom-Json -AsHashtable
        Assert-QuotaResponse ($body.Keys.Count -eq 1 -and $body.error.code -ceq 'GroupMonthlyTokenQuotaExceeded' -and
            $body.error.type -ceq 'insufficient_quota' -and $body.error.ContainsKey('param') -and $null -eq $body.error.param -and
            $body.error.group -ceq 'byok-group-one-std' -and $body.error.token_limit -eq 80000000 -and
            $bodyText.Contains('"reset_at_utc":"' + $case.reset + '"') -and $body.error.quota_period -ceq $case.period -and
            $body.error.retry_after_source -ceq 'calendar_reset_estimate' -and $body.error.retry_after_seconds -gt 0 -and
            $body.error.message.Contains('80,000,000 tokens per UTC calendar month') -and
            $body.error.message.Contains($case.reset) -and -not $body.error.ContainsKey('remaining_tokens') -and
            $context.Response.StatusCode -eq 403 -and $context.Response.Headers['Content-Type'][0] -ceq 'application/json' -and
            $context.Response.Headers['x-byok-group-monthly-tokens-remaining'][0] -ceq '100' -and
            $context.Response.Headers['Retry-After'][0] -ceq [string]$body.error.retry_after_seconds) 'Monthly exhaustion JSON must be client-compatible, dynamic and UTC/leap/year correct without claiming zero remaining.'
    }
    foreach ($source in @('variable', 'header')) {
        $context = New-QuotaContext
        $context.Response.StatusCode = 403
        $context.LastError = [GroupQuotaResponseFixture.Error]@{PolicyId='byok-group-monthly-byok-group-one-std';Reason='QuotaExceeded'}
        $context.Response.Headers['Retry-After'] = [string[]]@('29')
        if ($source -ceq 'variable') { $context.Variables['byokGroupMonthlyRetryAfter'] = 17 }
        $evidence = New-QuotaEvidence
        Invoke-QuotaStatements $errorDocument.DocumentElement $context $evidence
        Invoke-QuotaStatements $errorDocument.DocumentElement $context $evidence
        $body = [Text.Encoding]::UTF8.GetString($context.Response.Body) | ConvertFrom-Json -AsHashtable
        Assert-QuotaResponse ($body.error.retry_after_seconds -eq $(if ($source -ceq 'variable') {17} else {29}) -and
            $body.error.retry_after_source -ceq ('apim_' + $source) -and $evidence.logs.Count -eq 0) 'Platform retry metadata must take precedence and inherited error handlers must not run twice.'
    }
    $context = New-QuotaContext
    $context.Variables['byokGroupMonthlyQuotaStartedUtc'] = [DateTime]::Parse('2026-10-31T23:59:59Z', $null, [Globalization.DateTimeStyles]::RoundtripKind)
    $context.UtcNow = [DateTime]::Parse('2026-11-01T00:00:00Z', $null, [Globalization.DateTimeStyles]::RoundtripKind)
    $context.Response.StatusCode = 403
    $context.LastError = [GroupQuotaResponseFixture.Error]@{PolicyId='byok-group-monthly-byok-group-one-std';Reason='QuotaExceeded'}
    $context.Variables['byokGroupMonthlyRetryAfter'] = 2592000
    $evidence = New-QuotaEvidence
    Invoke-QuotaStatements $errorDocument.DocumentElement $context $evidence
    $bodyText = [Text.Encoding]::UTF8.GetString($context.Response.Body)
    $body = $bodyText | ConvertFrom-Json -AsHashtable
    Assert-QuotaResponse ($bodyText.Contains('"reset_at_utc":"2026-12-01T00:00:00Z"') -and $body.error.quota_period -ceq '2026-11') 'Platform retry timing must correct a quota-evaluation month-boundary race.'
    Write-Output 'PASS: owned 403 JSON, dynamic cap, provider retry precedence, UTC/leap/year rollover and boundary-race correction.'

    $previousCulture = [Globalization.CultureInfo]::CurrentCulture
    try {
        foreach ($culture in @('en-US', 'fr-FR', 'th-TH', 'ar-SA')) {
            [Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo($culture)
            foreach ($remaining in @('+009900', '-1', '-9223372036854775808', '+9223372036854775807')) {
                $context = New-QuotaContext 40000 9900
                $context.Variables['byokGroupMonthlyTokensRemaining'] = $remaining
                $evidence = New-QuotaEvidence
                Invoke-QuotaStatements $warningDocument.DocumentElement $context $evidence
                $expectedPercent = if ($remaining -ceq '+009900') {'75.25'} elseif ($remaining.StartsWith('-')) {'100.0'} else {'0.0'}
                Assert-QuotaResponse ($context.Response.Headers['x-byok-group-monthly-usage-percent-estimate'][0] -ceq $expectedPercent -and
                    $context.Response.Headers['x-byok-group-monthly-token-limit'][0] -ceq '40000' -and
                    $context.Response.Headers['x-byok-group-monthly-period'][0] -ceq '2026-10' -and
                    $context.Response.Headers['x-byok-group-monthly-reset-utc'][0] -ceq '2026-11-01T00:00:00Z' -and
                    $evidence.logs.Count -eq 0) "Numeric and UTC warning metadata must be invariant under $culture."
            }
            $context = New-QuotaContext 40000 9900
            $context.Response.StatusCode = 403
            $context.LastError = [GroupQuotaResponseFixture.Error]@{PolicyId='byok-group-monthly-byok-group-one-std';Reason='QuotaExceeded'}
            $context.Variables['byokGroupMonthlyRetryAfter'] = '00017'
            $evidence = New-QuotaEvidence
            Invoke-QuotaStatements $errorDocument.DocumentElement $context $evidence
            $bodyText = [Text.Encoding]::UTF8.GetString($context.Response.Body)
            Assert-QuotaResponse ($bodyText.Contains('40,000 tokens per UTC calendar month') -and
                $bodyText.Contains('"quota_period":"2026-10"') -and $bodyText.Contains('"reset_at_utc":"2026-11-01T00:00:00Z"') -and
                $bodyText.Contains('"retry_after_seconds":17') -and $context.Response.Headers['Retry-After'][0] -ceq '17' -and
                $evidence.logs.Count -eq 0) "Error messages and retry metadata must be invariant under $culture."
        }
    } finally { [Globalization.CultureInfo]::CurrentCulture = $previousCulture }
    Write-Output 'PASS: invariant warning/error numbers, signed counter strings, Gregorian UTC dates and retry parsing across four cultures using APIM-supported types.'

    foreach ($case in @(
        @{status=401;id='validate-jwt';reason='TokenSignatureInvalid'},
        @{status=403;id='group-entitlement';reason='Forbidden'},
        @{status=403;id='individual-calls';reason='QuotaExceeded'},
        @{status=403;id='';reason='BackendForbidden'},
        @{status=429;id='individual-tpm';reason='RateLimitExceeded'},
        @{status=429;id='byok-group-monthly-byok-group-one-std';reason='RateLimitExceeded'},
        @{status=500;id='byok-group-monthly-byok-group-one-std';reason='ExpressionValueEvaluationFailure'},
        @{status=403;id='byok-group-monthly-byok-group-one-std';reason='ExpressionValueEvaluationFailure'}
    )) {
        $context = New-QuotaContext
        $context.Response.StatusCode = $case.status
        $context.LastError = [GroupQuotaResponseFixture.Error]@{PolicyId=$case.id;Reason=$case.reason}
        $body = [Convert]::ToBase64String($context.Response.Body)
        $headers = $context.Response.Headers.Count
        $evidence = New-QuotaEvidence
        Invoke-QuotaStatements $errorDocument.DocumentElement $context $evidence
        Assert-QuotaResponse ($context.Response.StatusCode -eq $case.status -and
            [Convert]::ToBase64String($context.Response.Body) -ceq $body -and
            $context.Response.Headers.Count -eq $headers -and $evidence.logs.Count -eq 0 -and $evidence.metrics.Count -eq 0) 'Authentication, entitlement, individual quotas, backend 403, 429 and expression errors must remain unchanged.'
    }
    $context = [GroupQuotaResponseFixture.Context]::new()
    $evidence = New-QuotaEvidence
    Invoke-QuotaStatements $warningDocument.DocumentElement $context $evidence
    Assert-QuotaResponse ($context.Response.Headers.Count -eq 0 -and $evidence.logs.Count -eq 0) 'Legacy callers without monthly metadata must remain untouched.'
    $context = New-QuotaContext
    $null = $context.Variables.Remove('byokGroupMonthlyTokenQuota')
    $context.Response.StatusCode = 403
    $context.LastError = [GroupQuotaResponseFixture.Error]@{PolicyId='byok-group-monthly-byok-group-one-std';Reason='QuotaExceeded'}
    $body = [Convert]::ToBase64String($context.Response.Body)
    $evidence = New-QuotaEvidence
    Invoke-QuotaStatements $errorDocument.DocumentElement $context $evidence
    Assert-QuotaResponse ($evidence.logs.Count -eq 1 -and $evidence.logs[0].severity -ceq 'error' -and
        [Convert]::ToBase64String($context.Response.Body) -ceq $body) 'Invalid owned-error metadata must preserve the original error and log explicitly.'
    foreach ($kind in @([DateTimeKind]::Utc, [DateTimeKind]::Local, [DateTimeKind]::Unspecified)) {
        foreach ($status in @(200, 403)) {
            $context = New-QuotaContext 90000000 1000000
            $context.Variables['byokGroupMonthlyQuotaStartedUtc'] = [DateTime]::SpecifyKind($context.UtcNow, $kind)
            $context.Response.StatusCode = $status
            $context.LastError = [GroupQuotaResponseFixture.Error]@{PolicyId='byok-group-monthly-byok-group-one-std';Reason='QuotaExceeded'}
            $body = [Convert]::ToBase64String($context.Response.Body)
            $evidence = New-QuotaEvidence
            $document = if ($status -eq 200) { $warningDocument } else { $errorDocument }
            Invoke-QuotaStatements $document.DocumentElement $context $evidence
            Assert-QuotaResponse ($(if ($status -eq 200) {$evidence.logs.Count -eq 0 -and $evidence.metrics.Count -eq 1} else {$evidence.logs.Count -eq 1 -and $evidence.logs[0].severity -ceq 'information' -and $context.Response.StatusCode -eq 403}) -and
                $(if ($status -eq 200) {[Convert]::ToBase64String($context.Response.Body) -ceq $body} else {$true}) -and
                $context.Response.Headers['x-byok-group-monthly-reset-utc'][0] -ceq '2026-11-01T00:00:00Z') "Internal APIM DateTime values must use their UTC calendar components even when policy scope serialization does not preserve Kind ($kind, $status)."
        }
    }

    foreach ($surfaceCase in @(
        @{auth='subscriptionKey';surface='native'},
        @{auth='entraJwt';surface='jwt'},
        @{auth='oktaJwt';surface='jwt'},
        @{auth='unrecognized';surface='unknown'}
    )) {
        $context = New-QuotaContext 90000000 1000000 'byok-group-one-std' $surfaceCase.auth
        $evidence = New-QuotaEvidence
        Invoke-QuotaStatements $warningDocument.DocumentElement $context $evidence
        Assert-QuotaResponse ($evidence.metrics.Count -eq 1 -and
            $evidence.metrics[0].dimensions.pool_surface -ceq $surfaceCase.surface -and
            $context.Response.Headers['x-byok-group-monthly-pool-surface'][0] -ceq $surfaceCase.surface) 'Native, Entra JWT and Okta JWT warning events must retain an explicit deterministic counter surface.'
    }

    Assert-QuotaResponse ($consumers.Count -eq 7) 'All six OpenAI consumer modes and standalone proxy must be covered.'
    $warningsRaw = $package.monthlyGroupQuotaResponses.warnings.Replace('&quot;', '"').Replace('&amp;', '&')
    $errorRaw = $package.monthlyGroupQuotaResponses.error.Replace('&quot;', '"').Replace('&amp;', '&')
    foreach ($consumer in $consumers) {
        Assert-QuotaResponse ([regex]::Matches($consumer.after, 'id="byok-group-monthly-warning-response"').Count -eq 1 -and
            [regex]::Matches($consumer.after, 'id="byok-group-monthly-error-response"').Count -eq 1) "Missing or duplicated quota response surface: $($consumer.name)"
        $expected = $consumer.before.Replace('</outbound>', $warningsRaw + "`n</outbound>").
            Replace('</on-error>', $errorRaw + "`n</on-error>")
        Assert-QuotaResponse ($expected -ceq $consumer.after) "Quota response composition changed unrelated raw policy text: $($consumer.name)"
    }
    foreach ($policy in $monthly.nativePolicies.value) {
        $document = Read-ManualPolicyXmlDocument $policy.policy policies
        $quotaNode = $document.SelectSingleNode('/policies/inbound/llm-token-limit')
        if ($null -eq $quotaNode) {
            Assert-QuotaResponse ($document.SelectNodes('//*[@id="byok-group-monthly-warning-response" or @id="byok-group-monthly-error-response"]').Count -eq 0) 'Legacy native products must not gain quota handlers.'
            continue
        }
        $quota = [int]$quotaNode.GetAttribute('token-quota')
        Assert-QuotaResponse ($document.SelectSingleNode('/policies/inbound/set-variable[@name="byokGroupMonthlyTokenQuota"]').GetAttribute('value') -ceq "@($quota)" -and
            $document.SelectSingleNode('/policies/inbound/set-variable[@name="byokGroupMonthlyCounterKey"]').GetAttribute('value') -ceq $quotaNode.GetAttribute('counter-key') -and
            $quotaNode.GetAttribute('remaining-quota-tokens-variable-name') -ceq 'byokGroupMonthlyTokensRemaining' -and
            $quotaNode.GetAttribute('retry-after-variable-name') -ceq 'byokGroupMonthlyRetryAfter' -and
            $quotaNode.GetAttribute('id').StartsWith('byok-group-monthly-', [StringComparison]::Ordinal)) 'Native policy metadata must be rendered from the actual group allowance and unchanged counter expression.'
    }
    $statements = Get-ApimGroupQuotaResponseStatements $package
    $apiBefore = '<policies><inbound><base /><set-variable name="retained" value="unchanged" /></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /><trace source="retained" severity="information"><message>Original diagnostics</message></trace></on-error></policies>'
    $apiAfter = New-ApimGroupQuotaResponseApiPolicy $apiBefore $statements
    Assert-ApimGroupQuotaResponseUpgrade -Before $apiBefore -After $apiAfter -RootName policies -MonthlyCount 0 -Handlers -Statements $statements
    $apiUpgraded = New-ApimGroupQuotaResponseApiPolicy $apiAfter $statements
    Assert-QuotaResponse ($apiUpgraded -ceq $apiAfter) 'Replacing an already-current API must be byte-stable.'
    Assert-ApimGroupQuotaResponseUpgrade -Before $apiAfter -After $apiUpgraded -RootName policies -MonthlyCount 0 -Handlers -Statements $statements
    $apiOlder = $apiAfter.Replace('pool_surface', 'legacy_surface')
    $apiRefreshed = New-ApimGroupQuotaResponseApiPolicy $apiOlder $statements
    Assert-ApimGroupQuotaResponseUpgrade -Before $apiOlder -After $apiRefreshed -RootName policies -MonthlyCount 0 -Handlers -Statements $statements
    Assert-QuotaResponseFailure { New-ApimGroupQuotaResponseApiPolicy ($apiBefore.Replace('<on-error>', '<on-error><return-response><set-status code="403" /></return-response>')) $statements } 'An early-exiting baseline needs separate composition review.'
    Assert-QuotaResponseFailure { Assert-ApimGroupQuotaResponseUpgrade -Before $apiBefore -After $apiAfter.Replace('Original diagnostics', 'Changed diagnostics') -RootName policies -MonthlyCount 0 -Handlers -Statements $statements } 'Existing API diagnostics must be preserved.'
    $nativeAfter = @($monthly.nativePolicies.value | Where-Object name -CEQ 'byok-group-one-std')[0].policy
    $nativeBefore = Get-ApimGroupQuotaResponsePriorPolicy -Xml $nativeAfter -RootName policies -MonthlyCount 1 -Handlers -Statements $statements
    Assert-ApimGroupQuotaResponseUpgrade -Before $nativeBefore -After $nativeAfter -RootName policies -MonthlyCount 1 -Handlers -Statements $statements
    foreach ($mutation in @('quota','counter','rpm','metadata','id','provider-variable','remaining-header','comment','handler','duplicate-handler','order','auth')) {
        $changed = Read-ManualPolicyXmlDocument $nativeAfter policies
        $limiter = $changed.SelectSingleNode('/policies/inbound/llm-token-limit')
        switch ($mutation) {
            'quota' { $limiter.SetAttribute('token-quota', '80000000') }
            'counter' { $limiter.SetAttribute('counter-key', '@(context.Subscription.Id)') }
            'rpm' { $changed.SelectSingleNode('/policies/inbound/rate-limit-by-key').SetAttribute('calls', '1') }
            'metadata' { $changed.SelectSingleNode('/policies/inbound/set-variable[@name="byokGroupMonthlyTokenQuota"]').SetAttribute('value', '@(1)') }
            'id' { $limiter.RemoveAttribute('id') }
            'provider-variable' { $limiter.SetAttribute('retry-after-variable-name', 'changed') }
            'remaining-header' { $limiter.SetAttribute('remaining-quota-tokens-header-name', 'x-changed') }
            'comment' { $changed.SelectSingleNode('//comment()').Value = 'changed' }
            'handler' { $changed.SelectSingleNode('/policies/on-error//set-status').SetAttribute('code', '429') }
            'duplicate-handler' { $null = $changed.SelectSingleNode('/policies/outbound').AppendChild($changed.ImportNode($statements.warnings, $true)) }
            'order' { $null = $changed.SelectSingleNode('/policies/outbound').AppendChild($changed.CreateElement('base')) }
            'auth' { $null = $changed.SelectSingleNode('/policies/inbound').AppendChild($changed.CreateElement('validate-jwt')) }
        }
        Assert-QuotaResponseFailure { Assert-ApimGroupQuotaResponseUpgrade -Before $nativeBefore -After $changed.OuterXml -RootName policies -MonthlyCount 1 -Handlers -Statements $statements } "The additive proof accepted an unrelated or malformed $mutation edit."
    }
    $callerBefore = Get-ApimGroupQuotaResponsePriorPolicy -Xml $monthly.jwtPolicy.value -RootName fragment -MonthlyCount $monthlyCount -Statements $statements
    Assert-ApimGroupQuotaResponseUpgrade -Before $callerBefore -After $monthly.jwtPolicy.value -RootName fragment -MonthlyCount $monthlyCount -Statements $statements
    foreach ($mutation in @('counter-value','duplicate-counter','counter-order','counter-reference')) {
        $changed = Read-ManualPolicyXmlDocument $monthly.jwtPolicy.value fragment
        $limiter = $changed.SelectSingleNode('//llm-token-limit')
        $setter = $limiter.SelectSingleNode('preceding-sibling::set-variable[@name="byokGroupMonthlyCounterKey"]')
        switch ($mutation) {
            'counter-value' { $setter.SetAttribute('value', '@("wrong")') }
            'duplicate-counter' { $null = $setter.ParentNode.InsertBefore($setter.CloneNode($true), $setter) }
            'counter-order' { $null = $setter.ParentNode.AppendChild($setter) }
            'counter-reference' { $limiter.SetAttribute('counter-key', '@((string)context.Variables["callerPrincipalKey"])') }
        }
        Assert-QuotaResponseFailure { Assert-ApimGroupQuotaResponseUpgrade -Before $callerBefore -After $changed.OuterXml -RootName fragment -MonthlyCount $monthlyCount -Statements $statements } "The additive proof accepted malformed compact counter metadata: $mutation."
    }
    $service = New-ManualPolicyServiceTarget AzureUSGovernment '00000000-0000-0000-0000-000000000001' fixture fixture
    foreach ($case in @(
        @{kind='Api';name='copilot-byok-foundry';suffix='/apis/copilot-byok-foundry/policies/policy';resource='Policy'},
        @{kind='Product';name='byok-group-one-std';suffix='/products/byok-group-one-std/policies/policy';resource='Policy'},
        @{kind='Product';name='byok-standard';suffix='/products/byok-standard/policies/policy';resource='Policy'},
        @{kind='Product';name='byok-power';suffix='/products/byok-power/policies/policy';resource='Policy'},
        @{kind='Caller';name='fixture-byok-apply-caller-limits';suffix='/policyFragments/fixture-byok-apply-caller-limits';resource='Fragment'},
        @{kind='ServicePolicy';name='';suffix='/policies/policy';resource='Policy'}
    )) {
        $target = New-ApimGroupQuotaResponseTarget $service $case.kind $case.name
        $url = if ($case.resource -ceq 'Fragment') { $target.fragmentUrl } else { $target.policyUrl }
        Assert-QuotaResponse ($target.resource -ceq $case.resource -and $url -ceq ($service.serviceUrl + $case.suffix + '?api-version=2024-05-01')) 'R0 resource URLs must be derived from exact supported resource kinds, never the unrelated router-fragment URL.'
    }
    foreach ($case in @(
        @{kind='Product';name='byok-agentic'}, @{kind='Product';name='byok-group-one-std?changed'},
        @{kind='Api';name='unreviewed-api'}, @{kind='Caller';name='byok-auto-model-routing'},
        @{kind='ServicePolicy';name='override'}
    )) {
        Assert-QuotaResponseFailure { New-ApimGroupQuotaResponseTarget $service $case.kind $case.name } 'Unreviewed or ambiguous R0 resource targets must be rejected.'
    }
    Write-Output 'PASS: exact additive native/JWT/API proof, 12 rejected drift mutations, retained diagnostics and explicit bounded resource URLs.'
    $callerBytes = [Text.Encoding]::UTF8.GetByteCount($monthly.jwtPolicy.value.Replace('{{', '{{' + ('p' * 32)))
    Assert-QuotaResponse ($callerBytes -le 131072) "R0 exceeds the reviewed caller-limits budget: $callerBytes bytes."
    $resources = @($alertTemplate.resources.Values | Where-Object { $_.existing -ne $true })
    Assert-QuotaResponse ($resources.Count -eq 1 -and $resources[0].type -ceq 'Microsoft.Insights/scheduledQueryRules' -and
        $resources[0].properties.autoMitigate -eq $false -and $alertTemplate.parameters.enabled.defaultValue -eq $false -and
        $resources[0].properties.windowSize -ceq 'PT15M' -and $resources[0].properties.evaluationFrequency -ceq 'PT5M' -and
        $alertTemplate.variables.queryTemplate.Contains('max(ObservedThreshold)') -and
        $alertTemplate.variables.queryTemplate.Contains('WarningEvents = 1') -and
        -not $alertTemplate.variables.queryTemplate.Contains('PoolSurface') -and
        $alertTemplate.variables.queryTemplate.Contains('format_datetime(now(), "yyyy-MM")') -and
        -not $alertTemplate.variables.queryTemplate.Contains('sum(ItemCount)')) 'Three dimensioned, stateful, default-disabled calendar-month warning rules must use warning counts, not token totals or row counts.'
    Write-Output "PASS: seven additive API consumers, explicitly capped legacy products, source-coupled metadata, stateful alert safeguards and $callerBytes-byte caller fragment."
} finally {
    foreach ($path in $owned) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop } }
    if ((Test-Path -LiteralPath $directory) -and @(Get-ChildItem -LiteralPath $directory -Force).Count -eq 0) {
        Remove-Item -LiteralPath $directory -ErrorAction Stop
    }
}
