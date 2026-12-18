#requires -Version 7.4
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\apim-product-subscription-cleanup.ps1')
if (-not ('ApimSubscriptionCleanupFixture.State' -as [type])) {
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
namespace ApimSubscriptionCleanupFixture {
    public sealed class State {
        public string ServiceId;
        public Dictionary<string, object> Items = new();
        public Dictionary<string, string> ETags = new();
        public int Deletes, DeleteAttempts, FailDeleteNumber, DeleteStatus = 204;
        public bool MissingETag, RaceOnDelete, BadNextLink, Paged;
        public List<string> Conditions = new();
    }
    public sealed class Handler : HttpMessageHandler {
        readonly State state;
        public Handler(State value) { state = value; }
        HttpResponseMessage Reply(int status, object body, string etag = null) {
            var result = new HttpResponseMessage((HttpStatusCode)status);
            if (body != null) result.Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json");
            if (etag != null) result.Headers.ETag = EntityTagHeaderValue.Parse(etag);
            return result;
        }
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            string collection = state.ServiceId + "/subscriptions";
            string path = request.RequestUri.AbsolutePath;
            if (!path.StartsWith(collection, StringComparison.OrdinalIgnoreCase)) throw new Exception("Request escaped subscription collection.");
            if (request.Method == HttpMethod.Get && path == collection) {
                var values = new List<object>(state.Items.Values);
                string next = null;
                if (state.BadNextLink) next = "https://unapproved.example/subscriptions?page=2";
                if (state.Paged && values.Count > 1) {
                    if (request.RequestUri.Query.Contains("page=2")) values.RemoveAt(0);
                    else {
                        values = values.GetRange(0, 1);
                        next = request.RequestUri.GetLeftPart(UriPartial.Path) + "?api-version=2024-05-01&page=2";
                    }
                }
                return Task.FromResult(Reply(200, new {value = values, nextLink = next}));
            }
            string name = path.Substring(collection.Length + 1);
            if (request.Method == HttpMethod.Get) {
                if (!state.Items.ContainsKey(name)) return Task.FromResult(Reply(404, new {error = new {code = "ResourceNotFound"}}));
                return Task.FromResult(Reply(200, state.Items[name], state.MissingETag ? null : state.ETags[name]));
            }
            if (request.Method != HttpMethod.Delete) throw new Exception("Unexpected write method.");
            state.DeleteAttempts++;
            if (request.Headers.IfMatch.Count != 1 || request.Headers.IfMatch.ToString() == "*") throw new Exception("Unsafe deletion condition.");
            string condition = request.Headers.IfMatch.ToString();
            state.Conditions.Add(condition);
            if (state.RaceOnDelete || condition != state.ETags[name]) return Task.FromResult(Reply(412, null));
            if (state.FailDeleteNumber == state.DeleteAttempts) return Task.FromResult(Reply(503, null));
            state.Items.Remove(name);
            state.Deletes++;
            return Task.FromResult(Reply(state.DeleteStatus, null));
        }
    }
}
'@
}

$target = New-ManualPolicyTarget AzureUSGovernment '11111111-1111-1111-1111-111111111111' 'rg-customer' 'apim-customer' 'foundry' 'foundry'
$serviceId = ([uri]$target.serviceUrl).AbsolutePath
$directory = Join-Path ([IO.Path]::GetTempPath()) ('apim-subscription-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $directory
$workspace = [guid]'22222222-2222-2222-2222-222222222222'
$originalUsageReader = (Get-Item Function:Read-ApimSubscriptionGatewayUsage).ScriptBlock
$script:usageMode = 'valid'
$script:usageReads = 0
function Read-ApimSubscriptionGatewayUsage {
    param($Context, [guid]$WorkspaceId, [DateTimeOffset]$FromUtc)
    $script:usageReads++
    $rows = @(,@('known-smoke', 2))
    if ($script:usageMode -eq 'traffic') { $rows += ,@('new-std', 1) }
    if ($script:usageMode -eq 'no-coverage') { $rows = @() }
    if ($script:usageMode -eq 'bad-count') { $rows += ,@('new-std', 'missing') }
    @{
        serviceId = ([uri]$Context.target.serviceUrl).AbsolutePath
        fromUtc = $FromUtc.ToString('o')
        untilUtc = $(if ($script:usageMode -eq 'stale') { [DateTimeOffset]::UtcNow.AddMinutes(-20).ToString('o') } else { [DateTimeOffset]::UtcNow.ToString('o') })
        checkedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        rows = $rows
    }
}
function Assert-Condition([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Fails([scriptblock]$Action, [string]$Pattern) {
    $message = $null
    try { & $Action } catch { $message = $_.Exception.Message }
    if (-not $message -or $message -notmatch $Pattern) { throw "Expected failure '$Pattern'; actual: $message" }
}
function New-Subscription([string]$Name, [string]$Product = 'byok-group-two-std', [string]$DisplayName = '', [string]$Owner = '1') {
    @{
        id = $serviceId + '/subscriptions/' + $Name; name = $Name
        properties = @{displayName = $DisplayName; ownerId = $serviceId + '/users/' + $Owner; scope = $serviceId + '/products/' + $Product; state = 'active'}
    }
}
function New-Fixture {
    $state = [ApimSubscriptionCleanupFixture.State]::new()
    $state.ServiceId = $serviceId
    $items = @(
        (New-Subscription 'jwt-admission' 'byok-jwt'),
        (New-Subscription 'old-blank'),
        (New-Subscription 'byok-personal'),
        (New-Subscription 'named' 'byok-group-two-std' 'Developer'),
        (New-Subscription 'different-owner' 'byok-group-two-std' '' '2'),
        (New-Subscription 'unapproved-product' 'byok-group-one-std'),
        (New-Subscription 'explicit-protection'),
        (New-Subscription 'new-std'),
        (New-Subscription 'new-pw' 'byok-group-two-pw')
    )
    foreach ($item in $items) { $state.Items[$item.name] = $item; $state.ETags[$item.name] = 'W/"' + $item.name + '-1"' }
    $state.Items['new-pw'].properties.displayName = " `r`n "
    $state.Items['new-std'].properties.primaryKey = 'synthetic-must-not-be-copied'
    $state.Items['master'] = New-Subscription 'master'
    $state.Items['master'].properties.scope = $serviceId + '/'
    $state.ETags['master'] = 'W/"master-1"'
    @{
        state = $state
        context = @{target = $target; client = [Net.Http.HttpClient]::new([ApimSubscriptionCleanupFixture.Handler]::new($state))}
        baseline = @{version = 1; serviceId = $serviceId; capturedUtc = [DateTimeOffset]::UtcNow.AddHours(-1).ToString('o'); subscriptions = @(@{id = $serviceId + '/subscriptions/old-blank'; name = 'old-blank'})}
    }
}
function New-Plan($Fixture) {
    New-ApimProductSubscriptionCleanupPlan $Fixture.context $Fixture.baseline `
        -ProductNames @('byok-group-two-std','byok-group-two-pw') -WorkspaceId $workspace `
        -CoverageSubscriptionIds @('known-smoke') -ProtectedSubscriptionIds @('explicit-protection') -ConfirmUnsampledLogging
}
function Invoke-Removal($Fixture, $Plan, [string]$Hash = '', [switch]$WhatIf) {
    $run = Join-Path $directory ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $run
    $path = Join-Path $run 'plan.json'
    Save-ManualPolicyJson $path $Plan
    $receipts = Join-Path $run 'receipts'
    $null = New-Item -ItemType Directory -Path $receipts
    if (-not $Hash) { $Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
    Remove-ApimProductDefaultSubscriptions $Fixture.context -PlanPath $path -ApprovedPlanSha256 $Hash `
        -ReceiptDirectory $receipts -ConfirmNeverDistributed -Confirm:$false -WhatIf:$WhatIf
}

try {
    $utc = [DateTime]::new(2026,10,22,23,0,0,[DateTimeKind]::Utc)
    foreach ($value in @($utc, $utc.ToLocalTime(), $utc.ToString('o'), [DateTimeOffset]::new($utc))) {
        Assert-Condition ((ConvertTo-ApimCleanupUtc $value).UtcDateTime -eq $utc) 'UTC, local DateTime, offset and ISO JSON timestamps must preserve the same instant.'
    }
    Assert-Fails { ConvertTo-ApimCleanupUtc ([DateTime]::SpecifyKind($utc, [DateTimeKind]::Unspecified)) } 'explicit UTC offset'
    Assert-Fails { ConvertTo-ApimCleanupUtc '2026-10-22T23:00:00' } 'explicit UTC offset'
    Write-Output 'PASS: timestamp parsing preserves UTC across JSON DateTime conversion and rejects ambiguous local times.'
    $fixture = New-Fixture
    try {
        $fixture.baseline.capturedUtc = [DateTimeOffset]::UtcNow.AddHours(-1).UtcDateTime
        $fixture.state.Paged = $true
        $plan = New-Plan $fixture
        Assert-Condition (($plan.candidates.metadata.name | Sort-Object) -join ',' -ceq 'new-pw,new-std') 'Candidate selection must protect JWT, baseline, personal, named, foreign-owner, other-product and explicitly protected subscriptions.'
        Assert-Condition ($plan.preserved.Count -eq 8) 'All eight excluded subscriptions must be preserved.'
        $json = $plan | ConvertTo-Json -Depth 30
        Assert-Condition ($json -notmatch 'primaryKey|secondaryKey|accessToken') 'Plans may contain metadata only.'
        Invoke-Removal $fixture $plan -WhatIf
        Assert-Condition ($fixture.state.DeleteAttempts -eq 0) 'WhatIf must not issue DELETE requests.'
        $before = $script:usageReads
        $result = Invoke-Removal $fixture $plan
        Assert-Condition ($script:usageReads -eq $before + 1) 'Apply must query fresh gateway usage, not reuse approved-plan counts.'
        Assert-Condition ($fixture.state.Deletes -eq 2 -and $fixture.state.Items.Count -eq 8 -and $result.preserved -eq 8) 'Only the two approved defaults may be deleted.'
        Assert-Condition ($fixture.state.Items.ContainsKey('jwt-admission') -and $fixture.state.Items.ContainsKey('byok-personal')) 'JWT and personal subscriptions must remain.'
        Assert-Condition ($fixture.state.Conditions.Count -eq 2 -and $fixture.state.Conditions -notcontains '*') 'Every DELETE needs a specific ETag.'
        Assert-Condition ((Get-Content -LiteralPath (Join-Path $result.receiptDirectory 'result.json') -Raw | ConvertFrom-Json).status -ceq 'succeeded') 'A verified receipt must persist.'
    } finally { $fixture.context.client.Dispose() }
    Write-Output 'PASS: exact scoped selection, pagination, key-free metadata, WhatIf, fresh telemetry, conditional deletion and protected JWT/personal preservation.'

    foreach ($mode in @('traffic','no-coverage','bad-count','stale')) {
        $fixture = New-Fixture
        try {
            $script:usageMode = $mode
            Assert-Fails { New-Plan $fixture } 'traffic|coverage|request-count|stale'
            Assert-Condition ($fixture.state.DeleteAttempts -eq 0) 'Bad or incomplete telemetry must block deletion.'
        } finally { $fixture.context.client.Dispose(); $script:usageMode = 'valid' }
    }
    Write-Output 'PASS: observed use, missing positive coverage, malformed counts and stale evidence fail closed.'

    foreach ($mode in @('etag','metadata','plan-hash','new-traffic','missing-etag','untrusted-page')) {
        $fixture = New-Fixture
        try {
            if ($mode -ceq 'missing-etag') {
                $fixture.state.MissingETag = $true
                Assert-Fails { New-Plan $fixture } 'specific resource ETag'
                continue
            }
            if ($mode -ceq 'untrusted-page') {
                $fixture.state.BadNextLink = $true
                Assert-Fails { New-Plan $fixture } 'outside the approved collection'
                continue
            }
            $plan = New-Plan $fixture
            switch ($mode) {
                'etag' { $fixture.state.ETags['new-std'] = 'W/"changed"' }
                'metadata' { $fixture.state.Items['new-std'].properties.displayName = 'Now assigned' }
                'new-traffic' { $script:usageMode = 'traffic' }
            }
            if ($mode -ceq 'plan-hash') { Assert-Fails { Invoke-Removal $fixture $plan -Hash ('0' * 64) } 'explicitly approved' }
            else { Assert-Fails { Invoke-Removal $fixture $plan } 'changed after approval|gateway traffic' }
            Assert-Condition ($fixture.state.DeleteAttempts -eq 0) 'Changed inputs must stop before the first deletion.'
        } finally { $fixture.context.client.Dispose(); $script:usageMode = 'valid' }
    }
    Write-Output 'PASS: changed metadata/ETags/plan, newly observed traffic, missing ETags and off-target paging cannot trigger deletion.'

    foreach ($name in @('jwt-admission','old-blank','byok-personal','master')) {
        $fixture = New-Fixture
        try {
            $plan = New-Plan $fixture
            $metadata = @($plan.preserved | Where-Object { $_.name -ceq $name })[0]
            $plan.preserved = @($plan.preserved | Where-Object { $_.name -cne $name })
            $plan.candidates += @{metadata = $metadata; etag = $fixture.state.ETags[$name]}
            Assert-Fails { Invoke-Removal $fixture $plan } 'ineligible or protected'
            Assert-Condition ($fixture.state.DeleteAttempts -eq 0) 'Even a re-hashed plan cannot delete a protected resource.'
        } finally { $fixture.context.client.Dispose() }
    }
    $fixture = New-Fixture
    try {
        $fixture.state.DeleteStatus = 200
        $null = Invoke-Removal $fixture (New-Plan $fixture)
        Assert-Condition ($fixture.state.Deletes -eq 2) 'Both documented HTTP 200 and 204 deletion success statuses must be supported.'
    } finally { $fixture.context.client.Dispose() }
    Write-Output 'PASS: destructive eligibility is independently rechecked and both documented deletion success statuses are supported.'

    foreach ($mode in @('race','partial')) {
        $fixture = New-Fixture
        try {
            $plan = New-Plan $fixture
            if ($mode -ceq 'race') { $fixture.state.RaceOnDelete = $true }
            else { $fixture.state.FailDeleteNumber = 2 }
            Assert-Fails { Invoke-Removal $fixture $plan } 'HTTP 412|HTTP 503'
            Assert-Condition ($fixture.state.DeleteAttempts -eq $(if ($mode -ceq 'race') { 1 } else { 2 })) 'A failed destructive operation must never be retried.'
            $failed = @(Get-ChildItem -LiteralPath $directory -Filter 'result.json' -File -Recurse |
                ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json } |
                Where-Object status -CEQ 'failed-requires-review')
            Assert-Condition ($failed.Count -gt 0) 'Partial/failed operations must retain a failure receipt.'
            Assert-Condition ($fixture.state.Items.ContainsKey('jwt-admission')) 'JWT admission must survive partial failure.'
        } finally { $fixture.context.client.Dispose() }
    }
    Write-Output 'PASS: concurrent write and partial failure stop without retries and retain explicit failure receipts.'
    Write-Output 'All product administrator subscription cleanup tests passed.'
} finally {
    Set-Item Function:Read-ApimSubscriptionGatewayUsage $originalUsageReader
    Remove-Item -LiteralPath $directory -Recurse -Force
}
