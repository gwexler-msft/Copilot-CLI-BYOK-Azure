#requires -Version 7.4
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
. (Join-Path $root 'scripts\manual-policy-rollout-helpers.ps1')
$createContext = (Get-Item Function:New-ManualPolicyArmContext).ScriptBlock
$text = [IO.File]::ReadAllText((Join-Path $root 'docs\manual-auto-model-routing-rollout.md'))
$matches = [regex]::Matches($text, '(?ms)^```powershell\r?\n(.*?)^```')
if ($matches.Count -ne 6) { throw 'Expected five manual procedure blocks and one offline-test command.' }
$blocks = @($matches | ForEach-Object {
    $code = $_.Groups[1].Value
    $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseInput($code, [ref]$null, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    $code.Replace('& .\scripts\Use-LocalTools.ps1', '').Replace('. .\scripts\manual-policy-rollout-helpers.ps1', '')
})
$fragmentSource = [IO.File]::ReadAllText((Join-Path $root 'policies\fragments\byok-auto-model-routing.xml'))
if (-not ('ManualPolicyRolloutFixture.State' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Xml;
namespace ManualPolicyRolloutFixture {
    public sealed class State {
        public string ServicePath, ApiPath, Policy, Fragment;
        public string PolicyETag = "W/\"policy-1\"", FragmentETag = "W/\"fragment-1\"";
        public string FragmentState = "Succeeded";
        public string PreviousPolicy, PreviousFragment, PreviousPolicyETag, PreviousFragmentETag;
        public string PolicyDescription = "", FragmentDescription = "";
        public bool FragmentExists, MissingReadETag, MissingPutETag, RaceNextPolicyPut, FailPostWriteRead;
        public bool RaceNextFragmentPut, ChangeFragmentAfterPut, WrongReadStatus, WrongReadId;
        public bool WrongEncodedBaselineETag, WrongEncodedPublishedETag, CorruptPublishedPolicy, CorruptRollbackPolicy;
        public bool WrongReadDescription;
        public int PendingFragmentReads, StalePublicationReads;
        public int PolicyPuts, FragmentPuts, PolicyPutAttempts, FragmentPutAttempts, Reads;
        public List<string> Conditions = new List<string>();
    }
    public sealed class Handler : HttpMessageHandler {
        private readonly State state;
        public Handler(State state) { this.state = state; }
        public static string FormatXml(string source) {
            using var reader = new XmlTextReader(new StringReader(source)) { Normalization = true, DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null };
            var document = new XmlDocument { XmlResolver = null };
            document.Load(reader);
            var output = new StringBuilder();
            using (var writer = XmlWriter.Create(output, new XmlWriterSettings {
                OmitXmlDeclaration = true, Indent = true, IndentChars = "\t", NewLineChars = "\r\n", NewLineHandling = NewLineHandling.Replace
            })) { document.Save(writer); }
            return output.ToString();
        }
        private string PolicyXml() {
            // These are the only two raw C# expressions in the synthetic policy.
            string source = state.Policy.Replace("@(\"unchanged\")", "@(&quot;unchanged&quot;)")
                .Replace("context.Variables[\"isAutoRoute\"]", "context.Variables[&quot;isAutoRoute&quot;]");
            if ((state.CorruptPublishedPolicy && state.PolicyPuts == 1) || (state.CorruptRollbackPolicy && state.PolicyPuts == 2)) {
                source = source.Replace("<base />", "<set-variable name=\"unexpected\" value=\"changed\" />");
            }
            return FormatXml(source);
        }
        private HttpResponseMessage Response(int status, object body, string etag = null) {
            var response = new HttpResponseMessage((HttpStatusCode)status);
            response.Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json");
            if (!String.IsNullOrEmpty(etag)) { response.Headers.ETag = EntityTagHeaderValue.Parse(etag); }
            return response;
        }
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token) {
            if (request.Headers.Authorization?.Parameter != "synthetic-arm-token") { throw new Exception("Unexpected authentication fixture."); }
            string path = request.RequestUri.AbsolutePath;
            bool policy = path == state.ApiPath + "/policies/policy";
            bool fragment = path == state.ServicePath + "/policyFragments/byok-auto-model-routing";
            if (request.Method == HttpMethod.Get) {
                state.Reads++;
                if (path == state.ServicePath) { return Response(200, new { properties = new { provisioningState = "Succeeded" } }); }
                if (path == state.ApiPath) { return Response(200, new { properties = new { subscriptionRequired = true, path = "openai", protocols = new [] {"https"} } }); }
                if (policy) {
                    if (state.FailPostWriteRead && state.PolicyPuts > 0) { return Response(503, new {error = new {code = "Unavailable"}}); }
                    if (state.PolicyPuts > 0 && state.StalePublicationReads > 0) {
                        state.StalePublicationReads--;
                        return Response(200, new { id = path, properties = new { format = "xml", value = FormatXml(state.PreviousPolicy), description = state.PolicyDescription } }, state.PreviousPolicyETag);
                    }
                    bool encoded = request.RequestUri.Query.Contains("format=xml");
                    string rawValue = state.PolicyPuts == 0 ? state.Policy : PolicyXml()
                        .Replace("@(&quot;unchanged&quot;)", "@(\"unchanged\")")
                        .Replace("context.Variables[&quot;isAutoRoute&quot;]", "context.Variables[\"isAutoRoute\"]");
                    string etag = state.PolicyETag;
                    if (encoded && ((state.WrongEncodedBaselineETag && state.PolicyPuts == 0) || (state.WrongEncodedPublishedETag && state.PolicyPuts > 0))) { etag = "W/\"another-format-version\""; }
                    return Response(state.WrongReadStatus ? 201 : 200, new { id = state.WrongReadId ? path + "-wrong" : path, properties = new {
                        format = encoded ? "xml" : "rawxml", value = encoded ? PolicyXml() : rawValue,
                        description = state.WrongReadDescription ? "unexpected description" : state.PolicyDescription
                    } }, state.MissingReadETag ? null : etag);
                }
                if (fragment) {
                    if (!state.FragmentExists) { return Response(404, new { error = new { code = "ResourceNotFound" } }); }
                    if (!request.RequestUri.Query.Contains("format=xml")) { throw new Exception("Fragment readback must request encoded XML."); }
                    if (state.FragmentPuts > 0 && state.StalePublicationReads > 0) {
                        state.StalePublicationReads--;
                        return Response(200, new { id = path, properties = new { format = "xml", value = FormatXml(state.PreviousFragment), provisioningState = "Succeeded", description = state.FragmentDescription } }, state.PreviousFragmentETag);
                    }
                    string fragmentState = state.FragmentPuts > 0 && state.PendingFragmentReads-- > 0 ? "Updating" : state.FragmentState;
                    return Response(200, new { id = path, properties = new { format = "xml", value = FormatXml(state.Fragment), provisioningState = fragmentState, description = state.FragmentDescription } }, state.FragmentETag);
                }
            }
            if (request.Method == HttpMethod.Put && (policy || fragment)) {
                if (request.Headers.IfMatch.Count != 1) { throw new Exception("Conditional write header missing or duplicated."); }
                string condition = request.Headers.IfMatch.ToString();
                if (condition == "*") { throw new Exception("Wildcard write attempted."); }
                state.Conditions.Add(condition);
                if (policy) {
                    state.PolicyPutAttempts++;
                    if (state.RaceNextPolicyPut) { state.RaceNextPolicyPut = false; state.PolicyETag = "W/\"another-writer\""; }
                } else {
                    state.FragmentPutAttempts++;
                    if (state.RaceNextFragmentPut) { state.RaceNextFragmentPut = false; state.FragmentETag = "W/\"another-fragment-writer\""; }
                }
                if (condition != (policy ? state.PolicyETag : state.FragmentETag)) { return Response(412, new {error = new {code = "PreconditionFailed"}}); }
                using var body = JsonDocument.Parse(await request.Content.ReadAsStringAsync());
                var properties = body.RootElement.GetProperty("properties");
                string value = properties.GetProperty("value").GetString();
                string description = properties.TryGetProperty("description", out var descriptionValue) ? descriptionValue.GetString() : "";
                if (policy) {
                    if (properties.GetProperty("format").GetString() != "rawxml" && properties.GetProperty("format").GetString() != "xml") { throw new Exception("Policy request lost its reviewed XML format."); }
                    state.PreviousPolicy = state.Policy;
                    state.PreviousPolicyETag = state.PolicyETag;
                    state.PolicyDescription = description;
                    state.Policy = value;
                    state.PolicyPuts++;
                    state.PolicyETag = "W/\"policy-" + (state.PolicyPuts + 1) + "\"";
                    return Response(200, new { properties = new { format = "rawxml", value } }, state.MissingPutETag ? null : state.PolicyETag);
                }
                state.PreviousFragment = state.Fragment;
                state.PreviousFragmentETag = state.FragmentETag;
                state.FragmentDescription = description;
                state.Fragment = value;
                state.FragmentPuts++;
                state.FragmentETag = "W/\"fragment-" + (state.FragmentPuts + 1) + "\"";
                var fragmentResponse = Response(200, new { properties = new { format = "xml", value, provisioningState = state.FragmentState } }, state.MissingPutETag ? null : state.FragmentETag);
                if (state.ChangeFragmentAfterPut) { state.FragmentETag = "W/\"fragment-changed-after-put\""; }
                return fragmentResponse;
            }
            throw new Exception("Unexpected fixture request; no real HTTP transport exists.");
        }
    }
}
'@
}

function Assert-ManualFixtureRejected {
    param([scriptblock]$Action, [string]$Message)
    $rejected = $false
    try { . $Action } catch {
        if ($_.Exception.Message -notlike $Message) { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'A required manual-rollout refusal did not occur.' }
}

function Invoke-ManualRolloutFixture {
    param([string]$Case, [string]$Provider = 'foundry', [bool]$ExistingFragment = $false, [string]$Cloud = 'AzureUSGovernment')
    $fixtureState = [ManualPolicyRolloutFixture.State]::new()
    $inlineRouter = '<set-variable name="autoDecision" value="none" /><set-variable name="autoRouteReason" value="none" /><set-variable name="autoTextLength" value="0" /><set-variable name="autoLengthBand" value="none" /><set-variable name="autoIsCoding" value="false" /><set-variable name="isAutoRoute" value="@(true)" /><choose><when condition="@((bool)context.Variables["isAutoRoute"])"><set-variable name="deploymentName" value="fixture-full" /></when></choose>'
    $fixtureState.Policy = '<policies><inbound><base /><set-variable name="nonRouting" value="@("unchanged")" /><set-variable name="deploymentName" value="fixture" />' +
        $inlineRouter + '</inbound><backend><forward-request /></backend><outbound /><on-error /></policies>'
    $original = $fixtureState.Policy
    $fixtureState.FragmentExists = $ExistingFragment
    $fixtureState.Fragment = '<fragment><set-variable name="fixture" value="old" /></fragment>'
    $fixtureTarget = New-ManualPolicyTarget -CloudName $Cloud -SubscriptionId '11111111-1111-1111-1111-111111111111' `
        -ResourceGroup 'fixture-group' -ApimName 'fixture-apim' -ApiName 'fixture-api' -Provider $Provider
    $fixtureState.ServicePath = ([uri]$fixtureTarget.serviceUrl).AbsolutePath
    $fixtureState.ApiPath = ([uri]$fixtureTarget.apiUrl).AbsolutePath
    $deployments = [Collections.Generic.List[string]]::new()
    $createdState = if ($Case -ceq 'fragment-not-ready') { 'InProgress' } else { 'Succeeded' }
    function az {
        $arguments = @($args)
        $global:LASTEXITCODE = 0
        if (($arguments[0] -ceq 'cloud' -and $arguments[1] -ceq 'set') -or ($arguments[0] -ceq 'account' -and $arguments[1] -ceq 'set')) { return }
        if ($arguments[0] -ceq 'account' -and $arguments[1] -ceq 'show') {
            return (@{id = $fixtureTarget.subscriptionId; environmentName = $fixtureTarget.cloudName; state = 'Enabled'} | ConvertTo-Json)
        }
        if ($arguments[0] -ceq 'account' -and $arguments[1] -ceq 'get-access-token') { return '{"accessToken":"synthetic-arm-token"}' }
        if ($arguments[0] -ceq 'deployment' -and $arguments[1] -ceq 'group' -and $arguments[2] -ceq 'create') {
            $path = $arguments[[array]::IndexOf($arguments, '--template-file') + 1]
            if ($fixtureState.FragmentExists -or $path -cne (Join-Path $work 'routing-fragment.template.json') -or
                $arguments[[array]::IndexOf($arguments, '--subscription') + 1] -cne $fixtureTarget.subscriptionId -or
                $arguments[[array]::IndexOf($arguments, '--resource-group') + 1] -cne $fixtureTarget.resourceGroup -or
                $arguments[[array]::IndexOf($arguments, '--parameters') + 1] -cne 'apimName=fixture-apim') {
                throw 'Fragment deployment escaped the frozen target/template boundary.'
            }
            $deployments.Add($path)
            $fixtureState.FragmentExists = $true
            $fixtureState.Fragment = if ($Case -ceq 'fragment-readback-mismatch') { '<fragment />' } else { $fragmentSource }
            $fixtureState.FragmentState = $createdState
            return 'Succeeded'
        }
        throw 'Unexpected Azure CLI fixture command; no real Azure CLI is invoked.'
    }
    function bicep {
        $arguments = @($args)
        if ($arguments[0] -cne 'build' -or $arguments[1] -cne '.\infra\modules\apim-auto-model-routing.bicep') { throw 'Unexpected compiler fixture command.' }
        $path = $arguments[[array]::IndexOf($arguments, '--outfile') + 1]
        $resources = @(@{existing = $true; type = 'Microsoft.ApiManagement/service'}, @{
            type = 'Microsoft.ApiManagement/service/policyFragments'
            name = "[format('{0}/{1}', parameters('apimName'), 'byok-auto-model-routing')]"
            properties = @{format = 'xml'; value = "[variables('routingPolicy')]"; description = 'fixture'}
        })
        if ($Case -ceq 'extra-template-write') { $resources += @{type = 'Microsoft.ApiManagement/service/apis'} }
        $compiledResources = if ($Case -ceq 'array-template') { $resources } else {
            $symbols = [ordered]@{}
            for ($index = 0; $index -lt $resources.Count; $index++) { $symbols["resource$index"] = $resources[$index] }
            $symbols
        }
        Save-ManualPolicyJson $path @{resources = $compiledResources; variables = @{routingPolicy = $fragmentSource}}
        $global:LASTEXITCODE = 0
    }
    function New-ManualPolicyArmContext {
        param($Target)
        $result = & $createContext $Target
        $authorization = $result.client.DefaultRequestHeaders.Authorization
        $result.client.Dispose()
        $result.client = [Net.Http.HttpClient]::new([ManualPolicyRolloutFixture.Handler]::new($fixtureState))
        $result.client.DefaultRequestHeaders.Authorization = $authorization
        $result
    }
    function Start-Sleep { param([int]$Seconds) }
    $preparation = $blocks[0].Replace('<AzureCloud-or-AzureUSGovernment>', $Cloud).
        Replace('<subscription-id>', $fixtureTarget.subscriptionId).Replace('<resource-group>', $fixtureTarget.resourceGroup).
        Replace('<existing-apim-name>', $fixtureTarget.apimName).Replace('<existing-api-resource-name>', $fixtureTarget.apiName).
        Replace('<foundry-or-aoai>', $Provider).
        Replace("Join-Path (Get-Location).Path '.azuretmp\policy-rollouts'", '$fixtureRoot')
    if ($Case -cin @('missing-baseline-etag','unexpected-read-status')) {
        $fixtureState.MissingReadETag = $Case -ceq 'missing-baseline-etag'
        $fixtureState.WrongReadStatus = $Case -ceq 'unexpected-read-status'
        $message = if ($Case -ceq 'missing-baseline-etag') { '*specific resource ETag*' } else { '*HTTP 201*' }
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($preparation)) } $message
        return
    }
    if ($Case -ceq 'encoded-baseline-race') {
        $fixtureState.WrongEncodedBaselineETag = $true
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($preparation)) } '*changed between export formats*'
        if ($fixtureState.PolicyPuts -or $fixtureState.FragmentPuts -or $deployments.Count) { throw 'Inconsistent baseline formats allowed a write.' }
        return
    }
    . ([scriptblock]::Create($preparation))
    $lines = @(
        ('<set-variable name="autoRouteClassifierBackend" value="' + $Provider + '" />')
        ('<set-variable name="autoRouteClassifierAudience" value="{{' + $Provider + '-mi-audience}}" />')
        ('<set-variable name="autoRouteClassifierBaseUrl" value="{{' + $Provider + '-private-base-url}}" />')
        '<include-fragment fragment-id="byok-auto-model-routing" />'
    ) -join "`n"
    $approved = $original.Replace($inlineRouter, $lines)
    [IO.File]::WriteAllText((Join-Path $work 'policy.updated.xml'), $approved, [Text.UTF8Encoding]::new($false))
    if ($Case -ceq 'extra-template-write') {
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($blocks[1])) } '*frozen template must deploy exactly*'
        return
    }
    . ([scriptblock]::Create($blocks[1]))
    if ($fixtureState.PolicyPuts -or $fixtureState.FragmentPuts -or $deployments.Count) { throw 'Preparation performed a mutation.' }
    if ($Case -ceq 'legacy-package') {
        $legacyPath = Join-Path $work 'manifest.json'
        $legacy = Get-Content -LiteralPath $legacyPath -Raw | ConvertFrom-Json -AsHashtable -Depth 100
        $legacy.version = 1
        $null = $legacy.files.Remove('policy.before.encoded.json')
        $null = $legacy.files.Remove('policy.updated.encoded.xml')
        [IO.File]::WriteAllText($legacyPath, (ConvertTo-Json -InputObject $legacy -Depth 100))
    }
    $approvedManifestSha256 = (Get-FileHash -LiteralPath (Join-Path $work 'manifest.json') -Algorithm SHA256).Hash
    $fragmentStep = $blocks[2].Replace('<absolute-approved-preparation-directory>', $work.Replace("'", "''")).
        Replace('<reviewed-manifest-sha256>', $approvedManifestSha256)
    if ($Case -ceq 'legacy-package') {
        $null = Assert-ManualPolicyPackage $work $approvedManifestSha256
        foreach ($step in @($fragmentStep,$blocks[3],$blocks[4])) {
            Assert-ManualFixtureRejected { . ([scriptblock]::Create($step)) } '*XML-verification package is required*'
        }
        if ($fixtureState.PolicyPuts -or $fixtureState.FragmentPuts -or $deployments.Count) { throw 'An obsolete package allowed a write.' }
        return
    }
    switch ($Case) {
        'stale-before-fragment' { $fixtureState.PolicyETag = 'W/"changed-before-fragment"' }
        'body-changed-before-fragment' { $fixtureState.Policy += ' ' }
        'request-tamper' { [IO.File]::AppendAllText((Join-Path $work 'policy.updated.request.json'), ' ') }
        'backup-tamper' { [IO.File]::AppendAllText((Join-Path $work 'policy.before.json'), ' ') }
        'encoded-backup-tamper' { [IO.File]::AppendAllText((Join-Path $work 'policy.before.encoded.json'), ' ') }
        'encoded-expected-tamper' { [IO.File]::AppendAllText((Join-Path $work 'policy.updated.encoded.xml'), ' ') }
        'template-tamper' { [IO.File]::AppendAllText((Join-Path $work 'routing-fragment.template.json'), ' ') }
        'manifest-tamper' { [IO.File]::AppendAllText((Join-Path $work 'manifest.json'), ' ') }
        'unapproved-manifest' { $fragmentStep = $blocks[2].Replace('<absolute-approved-preparation-directory>', $work.Replace("'", "''")) }
    }
    if ($Case -cin @('stale-before-fragment','body-changed-before-fragment','request-tamper','backup-tamper',
        'encoded-backup-tamper','encoded-expected-tamper','template-tamper','manifest-tamper','unapproved-manifest')) {
        $message = if ($Case -like '*before-fragment') { '*live policy resource changed*' } elseif ($Case -cin @('manifest-tamper','unapproved-manifest')) { '*manifest is not the explicitly approved version*' } else { '*approved package file changed*' }
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($fragmentStep)) } $message
        if ($fixtureState.PolicyPuts -or $fixtureState.FragmentPuts -or $deployments.Count) { throw 'An invalid preparation caused a write.' }
        return
    }
    if ($Case -cin @('fragment-not-ready','fragment-readback-mismatch')) {
        $message = if ($Case -ceq 'fragment-not-ready') { '*publication did not complete*' } else { '*XML readback differs*' }
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($fragmentStep)) } $message
        if ($fixtureState.PolicyPuts) { throw 'An unverified fragment allowed an API-policy write.' }
        return
    }
    if ($Case -cin @('existing-fragment-race-412','existing-fragment-changed-after-put')) {
        $fixtureState.RaceNextFragmentPut = $Case -ceq 'existing-fragment-race-412'
        $fixtureState.ChangeFragmentAfterPut = $Case -ceq 'existing-fragment-changed-after-put'
        $message = if ($Case -ceq 'existing-fragment-race-412') { '*HTTP 412*' } else { '*unexpected ETag*' }
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($fragmentStep)) } $message
        if ($fixtureState.PolicyPuts -or $fixtureState.FragmentPutAttempts -ne 1 -or
            $fixtureState.FragmentPuts -ne $(if ($Case -ceq 'existing-fragment-race-412') {0} else {1})) { throw 'A conflicting existing fragment allowed an API write or retry.' }
        return
    }
    . ([scriptblock]::Create($fragmentStep))
    if ($fixtureState.PolicyPuts -or ($ExistingFragment -and $fixtureState.FragmentPuts -ne 1) -or
        (-not $ExistingFragment -and $deployments.Count -ne 1)) { throw 'Fragment-first ordering failed.' }
    switch ($Case) {
        'stale-before-policy' { $fixtureState.PolicyETag = 'W/"changed-before-policy"' }
        'fragment-changed-before-policy' { $fixtureState.FragmentETag = 'W/"fragment-changed"' }
        'apply-race-412' { $fixtureState.RaceNextPolicyPut = $true }
        'missing-put-etag' { $fixtureState.MissingPutETag = $true }
        'failed-postwrite-read' { $fixtureState.FailPostWriteRead = $true }
        'existing-write-receipt' { Save-ManualPolicyJson (Join-Path $work 'policy.write.json') @{} }
        'policy-encoded-readback-mismatch' { $fixtureState.CorruptPublishedPolicy = $true }
        'policy-encoded-etag-race' { $fixtureState.WrongEncodedPublishedETag = $true }
    }
    if ($Case -cin @('policy-encoded-readback-mismatch','policy-encoded-etag-race')) {
        $message = if ($Case -ceq 'policy-encoded-readback-mismatch') { '*XML readback differs*' } else { '*unexpected ETag*' }
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($blocks[3])) } $message
        if ($fixtureState.PolicyPuts -ne 1 -or $fixtureState.PolicyPutAttempts -ne 1 -or
            -not (Test-Path -LiteralPath (Join-Path $work 'policy.write.json'))) { throw 'A readback discrepancy lost write evidence or retried.' }
        return
    }
    if ($Case -cin @('stale-before-policy','fragment-changed-before-policy','apply-race-412','failed-postwrite-read','existing-write-receipt')) {
        $message = switch ($Case) {
            'apply-race-412' { '*HTTP 412*' }
            'failed-postwrite-read' { '*HTTP 503*' }
            'existing-write-receipt' { '*write receipt or attempt already exists*' }
            default { '*live policy resource changed*' }
        }
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($blocks[3])) } $message
        if ($Case -cin @('stale-before-policy','fragment-changed-before-policy','apply-race-412','existing-write-receipt')) {
            if ($fixtureState.PolicyPuts -or $fixtureState.PolicyPutAttempts -gt 1) { throw 'A stale policy write succeeded or was retried.' }
            return
        }
        if ($fixtureState.PolicyPuts -ne 1 -or -not (Test-Path -LiteralPath (Join-Path $work 'policy.write.json'))) { throw 'An accepted write lost its durable response receipt.' }
        if ($Case -ceq 'missing-put-etag') {
            Assert-ManualFixtureRejected { . ([scriptblock]::Create($blocks[4])) } '*specific resource ETag*'
            if ($fixtureState.PolicyPutAttempts -ne 1) { throw 'An unconfirmed publication allowed a rollback.' }
            return
        }
        $fixtureState.FailPostWriteRead = $false
    } else {
        . ([scriptblock]::Create($blocks[3]))
    }
    $approvedEncoded = Get-Content -LiteralPath (Join-Path $work 'policy.updated.encoded.xml') -Raw
    if ($fixtureState.Policy -cne $approvedEncoded -or $fixtureState.PolicyPuts -ne 1) { throw 'The approved policy was not published exactly.' }
    if ($Case -ceq 'changed-before-rollback') { $fixtureState.PolicyETag = 'W/"external-after-publication"' }
    if ($Case -ceq 'rollback-race-412') { $fixtureState.RaceNextPolicyPut = $true }
    if ($Case -ceq 'rollback-encoded-readback-mismatch') {
        $fixtureState.CorruptRollbackPolicy = $true
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($blocks[4])) } '*XML readback differs*'
        if ($fixtureState.PolicyPuts -ne 2 -or $fixtureState.PolicyPutAttempts -ne 2) { throw 'A mismatched rollback was retried.' }
        return
    }
    if ($Case -ceq 'invalid-publication-receipt') {
        $receiptPath = Join-Path $work 'policy.write.json'
        $changedReceipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -AsHashtable -Depth 100
        $changedReceipt.result.status = 412
        [IO.File]::WriteAllText($receiptPath, (ConvertTo-Json -InputObject $changedReceipt -Depth 100))
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($blocks[4])) } '*publication receipt does not belong*'
        if ($fixtureState.PolicyPuts -ne 1) { throw 'An invalid publication receipt allowed rollback.' }
        return
    }
    if ($Case -cin @('changed-before-rollback','rollback-race-412')) {
        $message = if ($Case -ceq 'rollback-race-412') { '*HTTP 412*' } else { '*rollback must not overwrite another change*' }
        Assert-ManualFixtureRejected { . ([scriptblock]::Create($blocks[4])) } $message
        if ($fixtureState.PolicyPuts -ne 1 -or $fixtureState.PolicyPutAttempts -gt 2) { throw 'Rollback overwrote an intervening change or retried.' }
        return
    }
    . ([scriptblock]::Create($blocks[4]))
    $baselineEncoded = (Get-Content -LiteralPath (Join-Path $work 'policy.before.encoded.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 100).body.properties.value
    if ($fixtureState.PolicyPuts -ne 2 -or $fixtureState.Policy -cne $baselineEncoded -or $fixtureState.Conditions.Contains('*')) { throw 'Conditional rollback did not restore the exact original policy.' }
    foreach ($file in Get-ChildItem -LiteralPath $work -File) {
        if ([IO.File]::ReadAllText($file.FullName).Contains('synthetic-arm-token')) { throw 'A token was serialized into the private package or receipts.' }
    }
}

function Invoke-VerifiedPublicationFixture {
    param([string]$Case)
    $waits = [Collections.Generic.List[int]]::new()
    function Start-Sleep { param([int]$Seconds) $waits.Add($Seconds) }
    $target = New-ManualPolicyTarget AzureUSGovernment ([guid]'11111111-1111-1111-1111-111111111111') 'fixture-group' 'fixture-apim' 'fixture-api' foundry
    $state = [ManualPolicyRolloutFixture.State]::new()
    $state.ServicePath = ([uri]$target.serviceUrl).AbsolutePath
    $state.ApiPath = ([uri]$target.apiUrl).AbsolutePath
    $state.Policy = '<policies><inbound><base /></inbound><outbound><base /></outbound><on-error><base /></on-error></policies>'
    $state.Fragment = '<fragment><set-variable name="old" value="value" /></fragment>'
    $state.FragmentExists = $true
    $resource = if ($Case -clike 'fragment-*' -or $Case -ceq 'missing-fragment-put-etag') { 'Fragment' } else { 'Policy' }
    $xml = if ($resource -ceq 'Fragment') {
        '<fragment><set-variable name="updated" value="value" /></fragment>'
    } else {
        '<policies><inbound><base /><set-variable name="updated" value="value" /></inbound><outbound><base /></outbound><on-error><base /></on-error></policies>'
    }
    switch -CaseSensitive ($Case) {
        'missing-policy-put-etag' { $state.MissingPutETag=$true }
        'missing-fragment-put-etag' { $state.MissingPutETag=$true }
        'missing-get-etag' { $state.MissingReadETag=$true }
        'wrong-get-id' { $state.WrongReadId=$true }
        'mismatched-get-etag' { $state.WrongEncodedPublishedETag=$true }
        'changed-get-body' { $state.CorruptPublishedPolicy=$true }
        'failed-get' { $state.FailPostWriteRead=$true }
        'fragment-not-succeeded' { $state.FragmentState='InProgress' }
        'fragment-updating-then-succeeded' { $state.PendingFragmentReads=2; $state.MissingPutETag=$true }
        'fragment-stale-then-current' { $state.StalePublicationReads=2 }
        'policy-stale-then-current' { $state.StalePublicationReads=2 }
        'policy-stale-timeout' { $state.StalePublicationReads=10 }
        'fragment-failed' { $state.FragmentState='Failed' }
        'fragment-unknown-state' { $state.FragmentState='Unexpected' }
        'fragment-updating-etag-race' { $state.FragmentState='Updating'; $state.ChangeFragmentAfterPut=$true }
        'wrong-get-description' { $state.WrongReadDescription=$true }
    }
    $work = (New-Item -ItemType Directory -Path (Join-Path $fixtureRoot ('verified-' + $Case))).FullName
    $request = Join-Path $work 'request.json'
    Save-ManualPolicyJson $request @{properties=@{format='xml';value=$xml;description='reviewed description'}}
    $requestHash = (Get-FileHash -LiteralPath $request -Algorithm SHA256).Hash
    $receipt = Join-Path $work 'write.json'
    $client = [Net.Http.HttpClient]::new([ManualPolicyRolloutFixture.Handler]::new($state))
    $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer','synthetic-arm-token')
    $context = @{target=$target;client=$client}
    $etag = if ($resource -ceq 'Fragment') { $state.FragmentETag } else { $state.PolicyETag }
    try {
        if ($Case -cin @('success','missing-policy-put-etag','missing-fragment-put-etag',
            'fragment-updating-then-succeeded','fragment-stale-then-current','policy-stale-then-current')) {
            $after = Write-ManualPolicyVersion $context $resource $request $requestHash $etag $receipt -VerifyReadback -ReadbackAttempts 3
            if ($after.etag -ceq $etag -or -not (Test-Path -LiteralPath ($receipt + '.readback.json'))) {
                throw 'Verified publication did not retain a specific new ETag and independent readback receipt.'
            }
            $readback = Get-Content -LiteralPath ($receipt + '.readback.json') -Raw | ConvertFrom-Json
            if ($readback.responseETagMissing -ne $state.MissingPutETag -or $readback.readbackAttempts -ne $state.Reads) {
                throw 'Missing response ETag or readback attempts were not explicitly recorded.'
            }
            Assert-ManualFixtureRejected { Write-ManualPolicyVersion $context $resource $request $requestHash $after.etag $receipt -VerifyReadback } '*attempt already exists*'
        } else {
            $message = switch -CaseSensitive ($Case) {
                'missing-get-etag' { '*specific resource ETag*' }
                'changed-get-body' { '*XML readback differs*' }
                'failed-get' { '*HTTP 503*' }
                'wrong-get-id' { '*unexpected status or resource ID*' }
                'mismatched-get-etag' { '*unexpected ETag*' }
                'fragment-updating-etag-race' { '*unexpected ETag*' }
                'wrong-get-description' { '*unexpected description*' }
                { $_ -cin @('fragment-not-succeeded','policy-stale-timeout') } { '*did not converge after 3 independent GETs*' }
                default { '*unexpected provisioning state*' }
            }
            Assert-ManualFixtureRejected { Write-ManualPolicyVersion $context $resource $request $requestHash $etag $receipt -VerifyReadback -ReadbackAttempts 3 } $message
            if (Test-Path -LiteralPath ($receipt + '.readback.json')) { throw 'Failed verification published successful readback evidence.' }
        }
        $expectedReads = if ($Case -cin @('fragment-updating-then-succeeded','fragment-stale-then-current',
            'policy-stale-then-current','fragment-not-succeeded','policy-stale-timeout')) { 3 } else { 1 }
        if ($state.Reads -ne $expectedReads -or $waits.Count -ne $expectedReads - 1 -or
            @($waits | Where-Object { $_ -ne 5 }).Count) {
            throw 'Readback waiting did not preserve its exact GET-only bound and five-second pacing.'
        }
        if ($Case -cnotin @('failed-get','missing-get-etag') -and
            @(Get-ChildItem -LiteralPath $work -Filter 'write.json.observation-*.json' -File).Count -ne $expectedReads) {
            throw 'Publication observations were not retained for diagnosis.'
        }
        if ($state.PolicyPutAttempts + $state.FragmentPutAttempts -ne 1 -or -not (Test-Path -LiteralPath $receipt)) {
            throw 'Verified publication retried a PUT or lost its successful-response receipt.'
        }
    } finally { $client.Dispose() }
}

$fixtureRoot = Join-Path $root ('.azuretmp\manual-policy-rollout-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $fixtureRoot
$checks = 0
Push-Location $root
try {
    foreach ($case in @('success','missing-policy-put-etag','missing-fragment-put-etag','missing-get-etag',
        'wrong-get-id','mismatched-get-etag','changed-get-body','failed-get','fragment-not-succeeded',
        'fragment-updating-then-succeeded','fragment-stale-then-current','policy-stale-then-current',
        'policy-stale-timeout','fragment-failed','fragment-unknown-state','fragment-updating-etag-race','wrong-get-description')) {
        Invoke-VerifiedPublicationFixture $case
        $checks++
    }
    foreach ($etag in @('', '*', 'not-an-etag')) {
        $rejected = $false
        try { $null = Get-ManualPolicyETag $etag } catch { $rejected = $true }
        if (-not $rejected) { throw 'An invalid ETag was accepted.' }
        $checks++
    }
    Assert-ManualFixtureRejected { New-ManualPolicyBackupDirectory $root 'relative-backups' } '*durable absolute backup directory*'
    Assert-ManualFixtureRejected { New-ManualPolicyBackupDirectory $root (Join-Path $root 'scripts\unignored-policy-backups') } '*must all be Git-ignored*'
    Assert-ManualFixtureRejected { New-ManualPolicyBackupDirectory $root $root } '*must all be Git-ignored*'
    $checks += 3
    $content = '<fragment><set-variable name="route" value="@(&quot;a b&quot;)" /><choose><when condition="@(true)"><set-header name="fixture" exists-action="override"><value>value</value></set-header><set-body>  { "x": 1 }&#xA;</set-body></when></choose></fragment>'
    foreach ($equivalent in @(
        [ManualPolicyRolloutFixture.Handler]::FormatXml($content)
        $content.Replace('name="route" value="@(&quot;a b&quot;)"', 'value="@(&#34;a b&#34;)" name="route"')
        $content.Replace('<fragment>', "<fragment>`n`t").Replace('</fragment>', "`n</fragment>")
        $content.Replace('a b',"a`tb")
        $content.Replace('a b',"a`nb")
        $content.Replace('a b',"a`r`nb")
        $content.Replace('&#xA;</set-body>', "`r`n</set-body>")
    )) {
        Assert-ManualPolicyXmlContent $equivalent $content fragment
        $checks++
    }
    $header = '<set-header name="fixture" exists-action="override"><value>value</value></set-header>'
    $body = '<set-body>  { "x": 1 }&#xA;</set-body>'
    foreach ($different in @(
        $content.Replace('a b','a  b')
        $content.Replace('a b','a&#x9;b')
        $content.Replace('a b','a&#xA;b')
        $content.Replace('@(true)','@(false)')
        $content.Replace('<value>value</value>','<value>changed</value>')
        $content.Replace('{ "x": 1 }','{ "x": 2 }')
        $content.Replace('  { "x": 1 }','{ "x": 1 }')
        $content.Replace($header + $body, $body + $header)
        $content.Replace('<set-variable name="route"', '<set-variable extra="changed" name="route"')
    )) {
        Assert-ManualFixtureRejected { Assert-ManualPolicyXmlContent $different $content fragment } '*XML readback differs*'
        $checks++
    }
    $trace = '<fragment><trace source="fixture" severity="information"><message>  retained message&#xA;</message><metadata name="fixture" value="@(&quot;a b&quot;)" /></trace></fragment>'
    Assert-ManualPolicyXmlContent ([ManualPolicyRolloutFixture.Handler]::FormatXml($trace)) $trace fragment
    $checks++
    foreach ($different in @(
        $trace.Replace('  retained message', 'retained message')
        $trace.Replace('retained message', 'changed message')
        $trace.Replace('a b', 'a  b')
        $trace.Replace('severity="information"', 'severity="error"')
    )) {
        Assert-ManualFixtureRejected { Assert-ManualPolicyXmlContent $different $trace fragment } '*XML readback differs*'
        $checks++
    }
    foreach ($pair in @(
        @{before='<fragment><set-body> </set-body></fragment>'; after='<fragment><set-body>  </set-body></fragment>'}
        @{before='<fragment xml:space="preserve"><choose /></fragment>'; after="<fragment xml:space=`"preserve`">`n<choose /></fragment>"}
        @{before='<fragment><custom><value>a</value></custom></fragment>'; after="<fragment><custom>`n<value>a</value></custom></fragment>"}
        @{before='<fragment><set-body><choose><when condition="x" /></choose></set-body></fragment>'; after="<fragment><set-body><choose>`n<when condition=`"x`" /></choose></set-body></fragment>"}
        @{before='<fragment><set-body><x a="1" b="2" /></set-body></fragment>'; after='<fragment><set-body><x b="2" a="1" /></set-body></fragment>'}
        @{before='<fragment><!--kept--><choose /></fragment>'; after='<fragment><!--changed--><choose /></fragment>'}
        @{before='<fragment><set-body>a&#xA;b</set-body></fragment>'; after='<fragment><set-body>a&#xD;&#xA;b</set-body></fragment>'}
        @{before='<fragment><set-variable name="x" value="a&#xA;b" /></fragment>'; after='<fragment><set-variable name="x" value="a&#xD;&#xA;b" /></fragment>'}
        @{before='<fragment><trace source="fixture"><message> </message></trace></fragment>'; after='<fragment><trace source="fixture"><message>  </message></trace></fragment>'}
        @{before='<fragment><set-body><trace><message>kept</message></trace></set-body></fragment>'; after="<fragment><set-body><trace>`n<message>kept</message></trace></set-body></fragment>"}
    )) {
        Assert-ManualFixtureRejected { Assert-ManualPolicyXmlContent $pair.after $pair.before fragment } '*XML readback differs*'
        $checks++
    }
    foreach ($invalid in @('<fragment xmlns="urn:changed" />','<fragment><broken></fragment>',
        '<!DOCTYPE fragment [<!ENTITY x "changed">]><fragment>&x;</fragment>','<fragment value="@("raw")" />')) {
        Assert-ManualFixtureRejected { Assert-ManualPolicyXmlContent $invalid $content fragment } '*XML*'
        $checks++
    }
    foreach ($cloud in @('AzureCloud','AzureUSGovernment')) {
        foreach ($provider in @('foundry','aoai')) {
            foreach ($existing in @($false,$true)) {
                Invoke-ManualRolloutFixture success $provider $existing $cloud
                $checks++
            }
        }
    }
    foreach ($case in @('array-template','missing-baseline-etag','unexpected-read-status','encoded-baseline-race','legacy-package','extra-template-write','stale-before-fragment','body-changed-before-fragment',
        'request-tamper','backup-tamper','encoded-backup-tamper','encoded-expected-tamper','template-tamper','manifest-tamper','unapproved-manifest','fragment-not-ready',
        'fragment-readback-mismatch','stale-before-policy','fragment-changed-before-policy','apply-race-412',
        'missing-put-etag','failed-postwrite-read','changed-before-rollback','rollback-race-412','existing-fragment-race-412',
        'existing-fragment-changed-after-put','existing-write-receipt','invalid-publication-receipt',
        'policy-encoded-readback-mismatch','policy-encoded-etag-race','rollback-encoded-readback-mismatch')) {
        Invoke-ManualRolloutFixture $case -ExistingFragment:($case -clike 'existing-fragment-*')
        $checks++
    }
} finally {
    Pop-Location
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
}
Write-Output "PASS: $checks manual rollout safeguard cases; all six documented blocks parse, APIM-style XML formatting is accepted without ignoring expressions/body content/order, both export formats retain the write ETag, stale apply/rollback writes reject without retries, backups persist across processes and approved packages remain unchanged. No real Azure CLI, network, model or Bash calls."
exit 0
