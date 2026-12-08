#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\apim-prompt-telemetry.ps1')
function Assert-Prompt([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-PromptRejected([scriptblock]$Action) {
    $failed = $false
    try { $null = & $Action } catch { $failed = $true }
    if (-not $failed) { throw 'Expected prompt telemetry guard rejection.' }
}
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$directory = Join-Path $root ('.tools\prompt-telemetry-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $directory
$owned = [Collections.Generic.List[string]]::new()
$previous = [Environment]::GetEnvironmentVariable('BYOK_PROMPT_TELEMETRY_BASELINE', 'Process')
$checks = 0
function Build-PromptFixture([string]$Source, [string]$Name, [switch]$Template) {
    $path = Join-Path $directory $Name
    $owned.Add($path)
    if ($Template) { & $BicepExecutable build (Join-Path $root $Source) --outfile $path }
    else { & $BicepExecutable build-params (Join-Path $root $Source) --outfile $path }
    if ($LASTEXITCODE -ne 0) { throw "Prompt telemetry compilation failed: $Source" }
    Read-ApimTierJson $path
}
try {
    $render = (Build-PromptFixture 'scripts\tests\prompt-telemetry-render.bicepparam' 'render.json').parameters
    $tiers = @(Get-ApimPromptTelemetryTiers (Join-Path $root 'infra\apim-tier-catalog.example.json'))
    Assert-Prompt ($tiers.Count -gt 0 -and ($tiers.Count + 1) * 3 * 3 * 2 -gt 0) 'Bound both new counters to every reviewed example tier plus an unattributed bucket.'
    $prepare = Read-ManualPolicyXmlDocument ('<fragment>' + $render.preparation.value + '</fragment>') fragment
    $dispatch = Read-ManualPolicyXmlDocument ('<fragment>' + $render.dispatch.value + '</fragment>') fragment
    $dispatched = Read-ManualPolicyXmlDocument ('<fragment>' + $render.dispatched.value + '</fragment>') fragment
    $accepted = Read-ManualPolicyXmlDocument ('<fragment>' + $render.accepted.value + '</fragment>') fragment
    foreach ($consumer in $render.consumers.value) {
        $restored = $consumer.after
        foreach ($piece in @(
            @{text=([Net.WebUtility]::HtmlDecode($render.preparation.value) + "`n");count=1},
            @{text=([Net.WebUtility]::HtmlDecode($render.dispatch.value) + "`n");count=1},
            @{text=("`n" + [Net.WebUtility]::HtmlDecode($render.dispatched.value));count=2},
            @{text=("`n" + [Net.WebUtility]::HtmlDecode($render.accepted.value));count=1}
        )) {
            Assert-Prompt ([regex]::Matches($restored, [regex]::Escape($piece.text)).Count -eq $piece.count) 'Each owned raw-XML addition must appear exactly at its reviewed insertion points.'
            $restored = $restored.Replace($piece.text, '')
        }
        Assert-Prompt ($restored -ceq $consumer.before) 'Removing only the source additions must restore every original raw byte, expression, gate, limit and stream setting.'
        Assert-Prompt ($consumer.after.IndexOf('name="byokPromptEligible"') -gt $consumer.after.LastIndexOf('<set-query-parameter') -and
            $consumer.after.IndexOf('name="byokPromptDispatched"') -gt $consumer.after.IndexOf('<retry ') -and
            $consumer.after.IndexOf('name="copilot_byok_inference_accepted"') -lt $consumer.after.IndexOf('<base />', $consumer.after.IndexOf('<outbound>'))) 'Preparation must follow all inbound gates; dispatch stays inside the sole backend retry; acceptance precedes inherited outbound transforms.'
        $checks++
    }
    Assert-Prompt ($dispatch.SelectNodes('//emit-metric').Count -eq 0) 'The managed gateway does not support metric emission inside the backend retry; record only a dispatch marker there.'
    Assert-Prompt (-not $prepare.OuterXml.Contains('Structured attachment observation is unknown') -and
        $prepare.OuterXml.Contains('Invalid client file-context metadata')) 'Unknown attachment outcomes must rely on metrics; preserve only the invalid-header diagnostic.'
    $attachmentExpression = $prepare.SelectSingleNode('//set-variable[@name="byokPromptAttachmentObservation"]').GetAttribute('value')
    Assert-Prompt ($attachmentExpression -notmatch '\bcatch\s*\([^)]*\)\s*when\b' -and
        $attachmentExpression -match 'if\s*\(error.Source\s*!=\s*"Newtonsoft.Json"\)\s*\{\s*throw;\s*\}') 'Use an APIM-parser-compatible catch with explicit rethrow of unrelated exceptions, never a catch filter or broad fallback.'
    foreach ($document in @($dispatched, $accepted)) {
        $metric = $document.SelectSingleNode('//emit-metric')
        Assert-Prompt ($metric.namespace -ceq 'copilot.byok.prompt' -and
            ($metric.SelectNodes('dimension').name -join ',') -ceq 'tier,gateway_attachment,client_file_context') 'Use exactly three bounded dimensions, not identities, files, models or arbitrary headers.'
    }
    $expressions = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    foreach ($document in @($prepare, $dispatch, $dispatched, $accepted)) {
        foreach ($node in $document.SelectNodes('//@*')) {
            if ($node.Value.StartsWith('@', [StringComparison]::Ordinal) -and -not $expressions.ContainsKey($node.Value)) {
                $expressions[$node.Value] = $expressions.Count
            }
        }
    }
    $methods = foreach ($entry in $expressions.GetEnumerator()) {
        $body = $entry.Key.Substring(2, $entry.Key.Length - 3)
        if ($entry.Key.StartsWith('@(')) { $body = 'return ' + $body + ';' }
        'private static object E' + $entry.Value + '(Context context) {' + $body + '}'
    }
    $cases = foreach ($entry in $expressions.GetEnumerator()) { 'case ' + $entry.Value + ': return E' + $entry.Value + '(context);' }
    $types = @'
using System;
using System.Collections.Generic;
using System.Linq;
namespace PromptTelemetryFixture {
    public sealed class Body {
        public string Value;
        public int Reads;
        public T As<T>(bool preserveContent) {
            if (!preserveContent || typeof(T) != typeof(string)) { throw new InvalidOperationException("Unexpected body access."); }
            Reads++;
            return (T)(object)Value;
        }
    }
    public sealed class Request {
        public string Method = "POST";
        public Body Body = new Body();
        public Dictionary<string,string[]> Headers = new Dictionary<string,string[]>(StringComparer.OrdinalIgnoreCase);
    }
    public sealed class Operation { public string Id = "chat-completions"; }
    public sealed class Product { public string Id = "byok-group-two-std"; }
    public sealed class Subscription { public string Id = "SENSITIVE_SUBSCRIPTION"; }
    public sealed class Response {
        public int StatusCode = 200;
        public byte[] Body = System.Text.Encoding.UTF8.GetBytes("data: SENSITIVE_STREAM\n\ndata: [DONE]\n\n");
    }
    public sealed class Context {
        public Dictionary<string,object> Variables = new Dictionary<string,object>(StringComparer.Ordinal);
        public Request Request = new Request();
        public Operation Operation = new Operation();
        public Product Product = new Product();
        public Subscription Subscription = new Subscription();
        public Response Response = new Response();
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
    function Invoke-PromptExpression([string]$Text, $Context) {
        if (-not $Text.StartsWith('@', [StringComparison]::Ordinal)) { return $Text }
        if (-not $expressions.ContainsKey($Text)) { throw 'The fixture encountered an uncompiled prompt expression.' }
        [PromptTelemetryFixture.Expressions]::Evaluate($expressions[$Text], $Context)
    }
    function Invoke-PromptStatements([Xml.XmlNode]$Parent, $Context, $Evidence) {
        foreach ($node in $Parent.ChildNodes) {
            if ($node -isnot [Xml.XmlElement]) { continue }
            switch ($node.LocalName) {
                'choose' {
                    foreach ($when in $node.SelectNodes('when')) {
                        if (Invoke-PromptExpression $when.GetAttribute('condition') $Context) {
                            Invoke-PromptStatements $when $Context $Evidence
                            break
                        }
                    }
                }
                'set-variable' { $Context.Variables[$node.GetAttribute('name')] = Invoke-PromptExpression $node.GetAttribute('value') $Context }
                'set-header' {
                    Assert-Prompt ($node.GetAttribute('exists-action') -ceq 'delete' -and $node.GetAttribute('name') -ceq 'x-byok-client-file-context') 'The feature may remove only its own client telemetry header.'
                    $null = $Context.Request.Headers.Remove($node.GetAttribute('name'))
                }
                'emit-metric' {
                    $dimensions = [ordered]@{}
                    foreach ($dimension in $node.SelectNodes('dimension')) { $dimensions[$dimension.name] = Invoke-PromptExpression $dimension.GetAttribute('value') $Context }
                    $Evidence.metrics.Add(@{name=$node.GetAttribute('name');namespace=$node.GetAttribute('namespace');value=1;dimensions=$dimensions})
                }
                'trace' {
                    $metadata = [ordered]@{}
                    foreach ($item in $node.SelectNodes('metadata')) { $metadata[$item.name] = Invoke-PromptExpression $item.GetAttribute('value') $Context }
                    $Evidence.logs.Add(@{message=$node.SelectSingleNode('message').InnerText;metadata=$metadata})
                }
                default { throw ('Unsupported prompt statement: ' + $node.LocalName) }
            }
        }
    }
    function New-PromptContext([string]$Body='{"messages":[{"role":"user","content":"SENSITIVE_TEXT"}]}', [string]$Operation='chat-completions') {
        $context = [PromptTelemetryFixture.Context]::new()
        $context.Request.Body.Value = $Body
        $context.Operation.Id = $Operation
        $context.Request.Headers['preserved-header'] = [string[]]@('preserved')
        $context
    }
    function New-PromptEvidence { @{metrics=[Collections.Generic.List[object]]::new();logs=[Collections.Generic.List[object]]::new()} }
    function Test-PromptBody([string]$Body, [string]$Operation, [string]$Expected) {
        $context = New-PromptContext $Body $Operation
        $evidence = New-PromptEvidence
        $response = $context.Response.Body
        Invoke-PromptStatements $prepare.DocumentElement $context $evidence
        Assert-Prompt ($context.Variables['byokPromptGatewayAttachment'] -ceq $Expected -and $context.Request.Body.Value -ceq $Body -and
            $context.Request.Body.Reads -eq 1 -and [object]::ReferenceEquals($response, $context.Response.Body)) 'Classify without consuming/changing the request or touching the SSE response.'
        Assert-Prompt ($evidence.logs.Count -eq 0) 'Unknown observations must rely on bounded metrics and not emit repetitive traces.'
        $serialized = ConvertTo-Json -InputObject $evidence -Depth 20
        Assert-Prompt (-not $serialized.Contains('SENSITIVE_')) 'Prompt, file, header and response contents must never enter telemetry.'
    }
    $bodyCases = @(
        @('{"messages":[{"role":"user","content":"file SENSITIVE_PATH.cs and {\"type\":\"image_url\"} as text"}]}','chat-completions','absent'),
        @('{"messages":[{"role":"user","content":[{"type":"text","text":"SENSITIVE_TEXT"}]}]}','chat-completions','absent'),
        @('{"messages":[{"role":"assistant","content":null,"tool_calls":[{"function":{"arguments":"SENSITIVE_FILE"}}]},{"role":"tool","content":"SENSITIVE_FILE_CONTENT"}]}','chat-completions','absent'),
        @('{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"https://SENSITIVE_URL/image.png"}}]}]}','chat-completions','present'),
        @('{"messages":[{"role":"user","content":[{"type":"file","file":{"file_data":"SENSITIVE_BASE64","filename":"SENSITIVE_NAME"}}]}]}','chat-completions','present'),
        @('{"messages":[{"role":"user","content":[{"type":"file","file":{"file_id":"SENSITIVE_FILE_ID"}}]}]}','chat-completions','present'),
        @('{"messages":[{"role":"user","content":[{"type":"input_audio","input_audio":{"data":"SENSITIVE_AUDIO"}}]}]}','chat-completions','unknown'),
        @('{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{}}]}]}','chat-completions','unknown'),
        @('{"messages":[{"role":"user","content":[{"type":"file","file":{"filename":"SENSITIVE_NAME"}}]}]}','chat-completions','unknown'),
        @('{"messages":[{"role":{"unexpected":true},"content":null}]}','chat-completions','unknown'),
        @('{"messages":[{"role":"user","type":{"ignored":true},"content":"SENSITIVE_TEXT"}]}','chat-completions','absent'),
        @('{"input":"SENSITIVE_TEXT","previous_response_id":"resp_previous"}','responses','absent'),
        @('{"input":[{"role":"user","content":[{"type":"input_text","text":"SENSITIVE_TEXT"},{"type":"input_file","file_id":"SENSITIVE_FILE_ID"}]}]}','responses','present'),
        @('{"input":[{"role":"user","content":[{"type":"input_file","file_data":"SENSITIVE_BASE64"}]}]}','responses','present'),
        @('{"input":[{"role":"user","content":[{"type":"input_file","file_url":"https://SENSITIVE_URL/file.pdf"}]}]}','responses','present'),
        @('{"input":[{"role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,SENSITIVE_BASE64"}]}]}','responses','present'),
        @('{"input":[{"role":"user","content":[{"type":"input_image","file_id":"SENSITIVE_FILE_ID"}]}]}','responses','present'),
        @('{"input":[{"type":"function_call_output","call_id":"call","output":[{"type":"input_file","file_id":"SENSITIVE_FILE_ID"}]}]}','responses','present'),
        @('{"input":[{"type":"reasoning","summary":[]},{"type":"function_call","arguments":"SENSITIVE_FILE_CONTENT"},{"type":"function_call_output","output":"SENSITIVE_FILE_CONTENT"}]}','responses','absent'),
        @('{"input":[{"role":"user","content":[{"type":"future_content","value":"SENSITIVE_TEXT"},{"type":"input_file","file_id":"SENSITIVE_FILE_ID"}]}]}','responses','present'),
        @('{"input":[{"type":"future_tool","output":"SENSITIVE_FILE_CONTENT"}]}','responses','unknown'),
        @('{"input":[{"role":"user","type":{},"content":"SENSITIVE_TEXT"}]}','responses','unknown'),
        @('{"prompt":"SENSITIVE_FILE_CONTENT"}','completions','absent'),
        @('{"prompt":["SENSITIVE_TEXT","SENSITIVE_FILE"]}','completions-deployment','absent'),
        @('{"prompt":[1,2,3]}','completions','absent'),
        @('{"prompt":{"file":"SENSITIVE_FILE"}}','completions','unknown'),
        @('{"messages":[{"role":"user","content":[]}]}','chat-completions-deployment','absent'),
        @('{','chat-completions','unknown'), @('[]','chat-completions','unknown'), @('null','responses','unknown'),
        @('{}','responses','unknown'), @('','completions','unknown')
    )
    foreach ($case in $bodyCases) { Test-PromptBody $case[0] $case[1] $case[2]; $checks++ }
    $boundary = '{"messages":[{"role":"user","content":"' + ('x' * (1048576 - 43)) + '"}]}'
    Assert-Prompt ($boundary.Length -eq 1048576) 'Test the exact character budget, not an approximation.'
    Test-PromptBody $boundary chat-completions absent
    Test-PromptBody ($boundary + ' ') chat-completions unknown
    foreach ($count in @(1023,1024)) {
        $body = @{messages=@(@{role='user';content=@(1..$count | ForEach-Object { @{type='text';text='x'} })})} | ConvertTo-Json -Depth 8 -Compress
        Test-PromptBody $body chat-completions $(if ($count -eq 1023) { 'absent' } else { 'unknown' })
    }
    $checks += 4
    foreach ($signal in @($null, [string[]]@('present'), [string[]]@('absent'), [string[]]@('unknown'),
        [string[]]@(''), [string[]]@('PRESENT'), [string[]]@('present','absent'), [string[]]@('SENSITIVE_HEADER'))) {
        $context = New-PromptContext
        if ($null -ne $signal) { $context.Request.Headers['x-byok-client-file-context'] = [string[]]$signal }
        $evidence = New-PromptEvidence
        Invoke-PromptStatements $prepare.DocumentElement $context $evidence
        $valid = $null -eq $signal -or (@($signal).Count -eq 1 -and $signal[0] -cin @('present','absent','unknown'))
        $expected = if ($null -eq $signal -or -not $valid) { 'unknown' } else { $signal[0] }
        Assert-Prompt ($context.Variables['byokPromptClientFileContext'] -ceq $expected -and
            -not $context.Request.Headers.ContainsKey('x-byok-client-file-context') -and
            $context.Request.Headers['preserved-header'][0] -ceq 'preserved' -and $evidence.logs.Count -eq $(if ($valid) { 0 } else { 1 })) 'Missing/invalid client metadata must remain unknown; diagnose invalid values and strip only the supported header.'
        Invoke-PromptStatements $dispatch.DocumentElement $context $evidence
        Invoke-PromptStatements $dispatched.DocumentElement $context $evidence
        Assert-Prompt (-not (ConvertTo-Json -InputObject $evidence -Depth 20).Contains('SENSITIVE_')) 'Client claims and raw request data must not leak into emitted records.'
        $checks++
    }
    foreach ($mode in @('legacy','native','entraJwt','oktaJwt')) {
        $context = New-PromptContext
        if ($mode -cne 'legacy') {
            $context.Variables['byokCallerAuthenticated'] = $true
            $context.Variables['byokCallerAccountingMode'] = $(if ($mode -ceq 'native') { 'native' } else { 'jwt' })
            $context.Variables['callerAuthMethod'] = $(if ($mode -ceq 'native') { 'subscriptionKey' } else { $mode })
            $context.Variables['byokJwtValidated'] = $true
            $context.Variables['byokCallerTier'] = 'byok-group-two-std'
            $context.Variables['callerPrincipalKey'] = 'SENSITIVE_PRINCIPAL'
        }
        $evidence = New-PromptEvidence
        Invoke-PromptStatements $prepare.DocumentElement $context $evidence
        Assert-Prompt ($context.Variables['byokPromptTier'] -ceq 'byok-group-two-std') 'Reuse trusted native/Entra/Okta attribution rather than request headers.'
        $context.Product.Id = 'valid-but-not-reviewed'
        $context.Variables['byokCallerTier'] = 'valid-but-not-reviewed'
        Invoke-PromptStatements $prepare.DocumentElement $context $evidence
        Assert-Prompt ($context.Variables['byokPromptTier'] -ceq '__unattributed__') 'Unreviewed tiers must not grow metric cardinality.'
        $checks++
    }
    foreach ($statuses in @(@(200),@(201),@(202),@(204),@(400),@(401),@(403),@(429),@(500),@(429,500,200),@(429,503,500))) {
        $context = New-PromptContext
        $evidence = New-PromptEvidence
        $response = $context.Response.Body
        Invoke-PromptStatements $prepare.DocumentElement $context $evidence
        foreach ($status in $statuses) {
            Invoke-PromptStatements $dispatch.DocumentElement $context $evidence
            $context.Response.StatusCode = $status
        }
        Assert-Prompt ($evidence.metrics.Count -eq 0 -and $context.Variables['byokPromptDispatched']) 'Mark actual dispatch before forwarding, but emit no metric from the backend retry.'
        Invoke-PromptStatements $dispatched.DocumentElement $context $evidence
        Invoke-PromptStatements $accepted.DocumentElement $context $evidence
        Invoke-PromptStatements $dispatched.DocumentElement $context $evidence
        $success = $statuses[-1] -ge 200 -and $statuses[-1] -lt 300
        Assert-Prompt (@($evidence.metrics | Where-Object name -CEQ copilot_byok_inference_dispatched).Count -eq 1 -and
            @($evidence.metrics | Where-Object name -CEQ copilot_byok_inference_accepted).Count -eq [int]$success -and
            $context.Request.Body.Reads -eq 1 -and [object]::ReferenceEquals($response, $context.Response.Body)) 'Count dispatch once across retries; count only upstream 2xx acceptance without parsing/buffering a response.'
        $checks++
    }
    $context = New-PromptContext
    $evidence = New-PromptEvidence
    Invoke-PromptStatements $prepare.DocumentElement $context $evidence
    Invoke-PromptStatements $dispatch.DocumentElement $context $evidence
    $context.Response = $null
    Invoke-PromptStatements $dispatched.DocumentElement $context $evidence
    Invoke-PromptStatements $accepted.DocumentElement $context $evidence
    Invoke-PromptStatements $dispatched.DocumentElement $context $evidence
    Assert-Prompt ($evidence.metrics.Count -eq 1) 'A transport failure is dispatched, never accepted.'
    $context = New-PromptContext
    $evidence = New-PromptEvidence
    Invoke-PromptStatements $prepare.DocumentElement $context $evidence
    Invoke-PromptStatements $dispatched.DocumentElement $context $evidence
    Invoke-PromptStatements $accepted.DocumentElement $context $evidence
    Assert-Prompt ($evidence.metrics.Count -eq 0) 'Eligibility or a local 200 without actual dispatch must not count as submitted.'
    $checks++
    foreach ($operation in @('embeddings','embeddings-deployment','list-models','responses-get','responses-delete','responses-cancel','responses-input-items','future-operation')) {
        $context = New-PromptContext '{}' $operation
        $evidence = New-PromptEvidence
        Invoke-PromptStatements $prepare.DocumentElement $context $evidence
        Invoke-PromptStatements $dispatch.DocumentElement $context $evidence
        Invoke-PromptStatements $dispatched.DocumentElement $context $evidence
        Invoke-PromptStatements $accepted.DocumentElement $context $evidence
        Assert-Prompt ($evidence.metrics.Count -eq 0 -and $context.Request.Body.Reads -eq 0) 'Utility/embedding/unknown operations must not count as prompts or trigger payload inspection.'
        $checks++
    }
    $context = New-PromptContext
    $evidence = New-PromptEvidence
    Invoke-PromptStatements $accepted.DocumentElement $context $evidence
    Assert-Prompt ($evidence.metrics.Count -eq 0) 'A synthetic/local 200 without dispatch must not prove upstream acceptance.'
    Write-Output 'PASS: actual C# 7.3 policy expressions cover structured files/images, unknown formats/limits, optional client metadata, trusted bounded tiers, retry/HTTP/SSE semantics and privacy.'

    $baseline = '<policies><inbound><base /><set-variable name="preserved" value="value" /></inbound><backend><retry condition="@(context.Response != null)" count="2" interval="0"><forward-request buffer-request-body="true" /></retry></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
    $baselinePath = Join-Path $directory 'baseline.json'; $owned.Add($baselinePath)
    Save-ManualPolicyJson $baselinePath @{policy=$baseline;tierNames=$tiers}
    $env:BYOK_PROMPT_TELEMETRY_BASELINE = [IO.Path]::GetRelativePath((Join-Path $root 'scripts'), $baselinePath).Replace('\', '/')
    $candidate = (Build-PromptFixture 'scripts\prompt-telemetry-candidates.bicepparam' 'candidate.json').parameters.policy.value
    Assert-ApimPromptTelemetryUpgrade $baseline $candidate $tiers
    $candidateDocument = Read-ManualPolicyXmlDocument $candidate policies
    Assert-Prompt ($candidateDocument.SelectNodes('/policies/backend//emit-metric').Count -eq 0 -and
        $candidateDocument.SelectNodes('/policies/outbound//emit-metric[@name="copilot_byok_inference_dispatched"]').Count -eq 1 -and
        $candidateDocument.SelectNodes('/policies/on-error//emit-metric[@name="copilot_byok_inference_dispatched"]').Count -eq 1) 'Rendered encoded XML must keep metrics out of the backend and cover both response and error dispatch paths.'
    Assert-PromptRejected { Assert-ApimPromptTelemetryBaseline ($baseline.Replace('<on-error><base /></on-error>', '<on-error />')) }
    Assert-PromptRejected { Assert-ApimPromptTelemetryBaseline $candidate }
    foreach ($mutation in @(
        $candidate.Replace('name="preserved" value="value"', 'name="preserved" value="changed"'),
        $candidate.Replace('count="2"', 'count="3"'),
        $candidate.Replace('copilot_byok_inference_accepted', 'changed_metric'),
        $candidate.Replace('x-byok-client-file-context', 'x-other-header'),
        $candidate.Replace('1048576', '1048577'),
        $candidate.Replace('namespace="copilot.byok.prompt"', 'namespace="copilot.byok"')
    )) { Assert-PromptRejected { Assert-ApimPromptTelemetryUpgrade $baseline $mutation $tiers }; $checks++ }
    Assert-PromptRejected { Assert-ApimPromptTelemetryUpgrade $baseline $candidate @('byok-standard') }
    $selector = (Read-ManualPolicyXmlDocument $candidate policies).SelectSingleNode('//set-variable[@name="byokPromptTier"]').GetAttribute('value')
    $encodedTiers = [regex]::Match($selector, 'Convert\.FromBase64String\("([A-Za-z0-9+/=]+)"\)').Groups[1].Value
    foreach ($invalid in @(
        @{value=@(($tiers -join ','))},
        @{value=($tiers -join ',')},
        @{value=@{tiers=$tiers}},
        @{value=@(1) + $tiers[1..($tiers.Count-1)]},
        @{value=@($tiers[0].ToUpperInvariant()) + $tiers[1..($tiers.Count-1)]},
        @{value=@($tiers[1],$tiers[0]) + $tiers[2..($tiers.Count-1)]}
    )) {
        $json = ConvertTo-Json -InputObject $invalid.value -Depth 100 -Compress
        $encodedInvalid = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
        Assert-PromptRejected { Assert-ApimPromptTelemetryUpgrade $baseline ($candidate.Replace($encodedTiers, $encodedInvalid)) $tiers }
        $checks++
    }
    $catalogPath = Join-Path $directory 'invalid-catalog.json'; $owned.Add($catalogPath)
    foreach ($catalog in @(@(), @(@{name='UPPERCASE'}), @(@{name='same'},@{name='same'}), @(1..51 | ForEach-Object { @{name="tier-$_"} }))) {
        if (Test-Path -LiteralPath $catalogPath) { Remove-Item -LiteralPath $catalogPath -Force }
        Save-ManualPolicyJson $catalogPath $catalog
        Assert-PromptRejected { Get-ApimPromptTelemetryTiers $catalogPath }
        $checks++
    }
    Write-Output 'PASS: real raw/encoded Bicep additions are reversible; tier/config/content/metric/header/limit mutations and duplicate instrumentation are rejected.'
    foreach ($scope in @(
        @{name='foundry';path='infra\modules\apim-foundry-api.bicep';consumers=0},
        @{name='main';path='infra\main.bicep';consumers=1},
        @{name='caller';path='infra\modules\apim-foundry-caller-rollout.bicep';consumers=1}
    )) {
        $template = Build-PromptFixture $scope.path ($scope.name + '.json') -Template
        Assert-Prompt ($template.parameters.promptTelemetryEnabled.defaultValue -eq $false) 'All generic prompt telemetry defaults must remain off.'
        if ($scope.consumers) {
            $bindings = @($template.resources.Values | Where-Object { $_.properties.parameters -is [Collections.IDictionary] -and $_.properties.parameters.Contains('promptTelemetryEnabled') })
            $expectedTiers = "[if(parameters('promptTelemetryEnabled'), createObject('value', map(parameters('productTiers'), lambda('tier', string(lambdaVariables('tier').name)))), createObject('value', createArray()))]"
            Assert-Prompt ($bindings.Count -eq 1 -and $bindings[0].properties.parameters.promptTelemetryEnabled.value -ceq "[parameters('promptTelemetryEnabled')]" -and
                $bindings[0].properties.parameters.promptTelemetryTierNames -ceq $expectedTiers) 'Main/focused Foundry consumers must preserve the reviewed opt-in and source tier catalog, with no attributed tiers when disabled and no AOAI/Anthropic enablement.'
        } else {
            Assert-Prompt ($template.parameters.promptTelemetryTierNames.maxLength -eq 50 -and
                $template.variables.selectedInferencePolicy.Contains("parameters('promptTelemetryEnabled')")) 'The actual Foundry policy selector must honor the opt-in and bounded tier input.'
        }
        $checks++
    }
    $overlay = (Build-PromptFixture 'infra\apim-prompt-telemetry.example.gov.bicepparam' 'overlay.json').parameters
    Assert-Prompt ($overlay.Count -eq 1 -and $overlay.promptTelemetryEnabled.value) 'The reviewed customer overlay must change only the prompt telemetry flag.'
    $query = Get-Content -LiteralPath (Join-Path $root 'monitoring\kql\prompt-submissions-and-files.kql') -Raw
    Assert-Prompt ($query.Contains('sumif(Sum,') -and $query.Contains('_ResourceId =~ InsightsResourceId') -and $query.Contains('AppRoleName == GatewayRole') -and
        -not $query.Contains('sum(ItemCount)')) 'Reporting must scope the resource and sum aggregated measurements, not rows or item counts.'
    foreach ($path in @('scripts\apim-prompt-telemetry.ps1','scripts\prepare-apim-prompt-telemetry.ps1')) {
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $path), [ref]$null, [ref]$errors)
        Assert-Prompt ($errors.Count -eq 0) 'The operator scripts must parse.'
    }
    Write-Output "PASS: $checks focused prompt telemetry cases; maintained main/focused inputs, default-off behavior, bounded source-only review and scoped queries compile. No Azure, model, key or file-fetch requests."
    & (Join-Path $PSScriptRoot 'prompt-telemetry-review.Tests.ps1') -BicepExecutable $BicepExecutable
} finally {
    [Environment]::SetEnvironmentVariable('BYOK_PROMPT_TELEMETRY_BASELINE', $previous, 'Process')
    foreach ($path in $owned) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force } }
    [IO.Directory]::Delete($directory, $false)
}
