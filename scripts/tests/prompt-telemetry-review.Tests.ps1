#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\apim-prompt-telemetry.ps1')
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$directory = Join-Path $root ('.tools\prompt-review-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $directory
$packages = [Collections.Generic.List[string]]::new()
$baseline = '<policies><inbound><base /></inbound><backend><retry condition="@(context.Response != null)" count="2" interval="0"><forward-request buffer-request-body="true" /></retry></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
if (-not ('PromptReviewFixture.State' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
namespace PromptReviewFixture {
    public sealed class State {
        public string ApiPath, Policy, Fault;
        public List<string> Methods = new List<string>();
        public bool Disposed;
    }
    public sealed class Handler : HttpMessageHandler {
        private readonly State state;
        public Handler(State state) { this.state = state; }
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token) {
            state.Methods.Add(request.Method.Method);
            if (request.Method != HttpMethod.Get) { throw new InvalidOperationException("Preparation attempted an HTTP write."); }
            bool policy = request.RequestUri.AbsolutePath == state.ApiPath + "/policies/policy";
            if (!policy && request.RequestUri.AbsolutePath != state.ApiPath) { throw new InvalidOperationException("Unexpected HTTP target."); }
            string id = request.RequestUri.AbsolutePath;
            if (state.Fault == "wrong-resource" || (state.Fault == "wrong-recheck-resource" && state.Methods.Count == 3)) { id += "-unexpected"; }
            object properties = policy
                ? (object)new { format = "xml", value = state.Policy }
                : new { path = "openai", subscriptionRequired = !(state.Fault == "api-race" && state.Methods.Count == 4) };
            var response = new HttpResponseMessage(HttpStatusCode.OK) {
                Content = new StringContent(JsonSerializer.Serialize(new { id, properties }), Encoding.UTF8, "application/json")
            };
            if (state.Fault != "missing-etag") {
                response.Headers.ETag = EntityTagHeaderValue.Parse(
                    state.Fault == "etag-race" && state.Methods.Count == 3 ? "W/\"fixture-2\"" : "W/\"fixture-1\"");
            }
            return Task.FromResult(response);
        }
        protected override void Dispose(bool disposing) {
            if (disposing) { state.Disposed = true; }
            base.Dispose(disposing);
        }
    }
}
'@
}
function New-PromptReviewFixtureContext {
    param($Target)
    if ($Target.apiName -cne 'copilot-byok-foundry') { throw 'The review changed its fixed existing API target.' }
    $state.ApiPath = ([uri]$Target.apiUrl).AbsolutePath
    @{target=$Target;client=[Net.Http.HttpClient]::new([PromptReviewFixture.Handler]::new($state))}
}
if (Test-Path Alias:New-ManualPolicyArmContext) { throw 'An unexpected ARM-context alias already exists.' }
Set-Alias -Name New-ManualPolicyArmContext -Value New-PromptReviewFixtureContext -Scope Local
try {
    foreach ($case in @('valid','etag-race','api-race','wrong-resource','wrong-recheck-resource','missing-etag','already-instrumented','existing-package')) {
        $state = [PromptReviewFixture.State]::new()
        $state.Policy = $baseline
        $state.Fault = $case
        if ($case -ceq 'already-instrumented') {
            $state.Policy = $baseline.Replace('<inbound>', '<inbound><set-variable name="byokPromptEligible" value="false" />')
        }
        $package = Join-Path $directory $case
        $packages.Add($package)
        if ($case -ceq 'existing-package') { $null = New-Item -ItemType Directory -Path $package }
        $arguments = @{
            CloudName='AzureUSGovernment';SubscriptionId=[guid]'11111111-2222-3333-4444-555555555555'
            ResourceGroup='fixture-rg';ApimName='fixture-apim'
            CatalogPath=(Join-Path $root 'infra\apim-tier-catalog.example.json')
            PackageDirectory=$package;BicepExecutable=$BicepExecutable
        }
        $failure = $null
        try { $result = & (Join-Path $root 'scripts\prepare-apim-prompt-telemetry.ps1') @arguments }
        catch { $failure = $_ }
        $reviewPath = Join-Path $package 'review.json'
        if ($case -ceq 'valid') {
            if ($failure) { throw $failure }
            $result = @($result | Where-Object { $_.status -ceq 'PreparedNotApplied' })
            $review = Read-ApimTierJson $reviewPath
            $forward = Read-ApimTierJson $review.forward.path
            $rollback = Read-ApimTierJson $review.rollback.path
            if ($result.Count -ne 1 -or $state.Methods.Count -ne 4 -or
                $result[0].reviewSha256 -cne (Get-FileHash -LiteralPath $reviewPath -Algorithm SHA256).Hash -or
                $review.baselineSha256 -cne (Get-FileHash -LiteralPath $review.baselinePath -Algorithm SHA256).Hash -or
                $review.conservativeMaximumSeries -ne (($review.tierNames.Count + 1) * 3 * 3 * 2) -or
                $review.maximumTierValues -ne ($review.tierNames.Count + 1) -or
                $review.candidateUtf8Bytes -ne [Text.Encoding]::UTF8.GetByteCount($forward.properties.value) -or
                $review.candidateUtf8Bytes -gt 131072 -or
                $rollback.properties.value -cne $baseline -or $forward.properties.format -cne 'xml' -or
                @($review.scope.Values | Where-Object { $_ -ne 0 }).Count) {
                throw 'The real GET-only preparation CLI did not preserve the exact review/rollback/budget contract.'
            }
            foreach ($entry in @($review.forward,$review.rollback) + $review.sourceHashes) {
                if ($entry.sha256 -cne (Get-FileHash -LiteralPath $entry.path -Algorithm SHA256).Hash) {
                    throw 'A generated review source/request hash does not match the actual file.'
                }
            }
            Assert-ApimPromptTelemetryUpgrade $baseline $forward.properties.value $review.tierNames
        } else {
            $expected = switch ($case) {
                'etag-race' { '*live policy resource changed*' }
                'api-race' { '*API properties changed*' }
                'wrong-resource' { '*unexpected resource*' }
                'wrong-recheck-resource' { '*unexpected resource*' }
                'missing-etag' { '*specific resource ETag*' }
                'already-instrumented' { '*uninstrumented Foundry inference policy*' }
                'existing-package' { '*existing evidence is never overwritten*' }
            }
            if (-not $failure -or $failure.Exception.Message -notlike $expected -or (Test-Path -LiteralPath $reviewPath)) {
                throw "Preparation did not explicitly reject $case without publishing a review."
            }
        }
        if (@($state.Methods | Where-Object { $_ -cne 'GET' }).Count -or
            ($case -cne 'existing-package' -and -not $state.Disposed) -or
            ($case -ceq 'existing-package' -and $state.Methods.Count -ne 0)) {
            throw 'Preparation wrote, reused an existing package or failed to dispose its isolated HTTP context.'
        }
    }
    Write-Output 'PASS: eight actual review-CLI scenarios cover GET-only preparation, exact hashes/rollback/budgets, resource/ETag/API drift, missing ETags, prior instrumentation and existing evidence. No Azure or model requests.'
} finally {
    Remove-Item -LiteralPath Alias:New-ManualPolicyArmContext
    foreach ($package in $packages) {
        if (Test-Path -LiteralPath $package) {
            foreach ($name in @('baseline.json','candidate.json','copilot-byok-foundry.forward.json','copilot-byok-foundry.rollback.json','review.json')) {
                $path = Join-Path $package $name
                if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
            }
            [IO.Directory]::Delete($package, $false)
        }
    }
    [IO.Directory]::Delete($directory, $false)
}
