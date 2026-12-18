#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable = 'bicep')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\entra-group-tiers.ps1')
if (-not ('EntraTierDeploymentFixture.State' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
namespace EntraTierDeploymentFixture {
    public sealed class State {
        public string ApplicationId, ApplicationObjectId, ServicePrincipalId;
        public JsonObject Application, ServicePrincipal;
        public Dictionary<string, JsonObject> Groups = new();
        public Dictionary<string, JsonArray> Members = new(), Transitive = new();
        public JsonArray Assignments = new();
        public int Reads, PatchAttempts, PostAttempts, Writes, FailPostNumber, FailPatchStatus;
        public bool BadNextLink, Paged, RepeatedNextLink, IncompleteCollection, RaceOnLatestRead;
    }
    public sealed class Handler : HttpMessageHandler {
        readonly State state;
        public Handler(State value) { state = value; }
        HttpResponseMessage Reply(int status, JsonNode body) {
            var result = new HttpResponseMessage((HttpStatusCode)status);
            if (body != null) result.Content = new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json");
            return result;
        }
        JsonObject Select(JsonObject value, Uri uri) {
            string query = Uri.UnescapeDataString(uri.Query.TrimStart('?'));
            string select = query.Split('&').FirstOrDefault(x => x.StartsWith("$select="));
            if (select == null) return (JsonObject)value.DeepClone();
            var result = new JsonObject();
            foreach (string key in select.Substring(8).Split(',')) result[key] = value[key]?.DeepClone();
            return result;
        }
        JsonObject Collection(JsonArray items, Uri uri) {
            if (state.IncompleteCollection) return new JsonObject();
            var values = (JsonArray)items.DeepClone();
            string next = null;
            if (state.Paged && values.Count > 1) {
                if (uri.Query.Contains("page=2")) values.RemoveAt(0);
                else {
                    values = new JsonArray(values[0].DeepClone());
                    next = uri.GetLeftPart(UriPartial.Path) + uri.Query + "&page=2";
                }
            }
            if (state.BadNextLink) next = "https://unapproved.example" + uri.AbsolutePath + "?page=2";
            if (state.RepeatedNextLink) {
                values = new JsonArray();
                next = uri.GetLeftPart(UriPartial.Path) + "?page=2";
            }
            var body = new JsonObject {["value"] = values};
            if (next != null) body["@odata.nextLink"] = next;
            return body;
        }
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            var uri = request.RequestUri;
            if (uri.Host != "graph.microsoft.us") throw new Exception("Request escaped approved Graph host.");
            string path = Uri.UnescapeDataString(uri.AbsolutePath);
            string appPath = "/v1.0/applications/" + state.ApplicationObjectId;
            string assignmentPath = "/v1.0/servicePrincipals/" + state.ServicePrincipalId + "/appRoleAssignedTo";
            if (request.Method == HttpMethod.Get) {
                state.Reads++;
                if (path == "/v1.0/applications(appId='" + state.ApplicationId + "')" || path == appPath) {
                    if (state.RaceOnLatestRead && path == appPath) state.Application["displayName"] = "Concurrent change";
                    return Reply(200, Select(state.Application, uri));
                }
                if (path == "/v1.0/servicePrincipals(appId='" + state.ApplicationId + "')" ||
                    path == "/v1.0/servicePrincipals/" + state.ServicePrincipalId)
                    return Reply(200, Select(state.ServicePrincipal, uri));
                if (path == assignmentPath) return Reply(200, Collection(state.Assignments, uri));
                foreach (string id in state.Groups.Keys) {
                    string groupPath = "/v1.0/groups/" + id;
                    if (path == groupPath) return Reply(200, Select(state.Groups[id], uri));
                    if (path == groupPath + "/members") return Reply(200, Collection(state.Members[id], uri));
                    if (path == groupPath + "/transitiveMembers/microsoft.graph.user") {
                        var users = state.Transitive.ContainsKey(id) ? state.Transitive[id] :
                            new JsonArray(state.Members[id].Where(x => (string)x["@odata.type"] == "#microsoft.graph.user").Select(x => x.DeepClone()).ToArray());
                        return Reply(200, Collection(users, uri));
                    }
                }
                throw new Exception("Unexpected Graph GET: " + path);
            }
            var body = JsonNode.Parse(await request.Content.ReadAsStringAsync(cancellationToken)).AsObject();
            if (request.Method == HttpMethod.Patch && path == appPath) {
                state.PatchAttempts++;
                if (body.Count != 1 || body["appRoles"] is not JsonArray) throw new Exception("PATCH escaped appRoles.");
                if (state.FailPatchStatus != 0) return Reply(state.FailPatchStatus, new JsonObject());
                foreach (var original in state.Application["appRoles"].AsArray()) {
                    var retained = body["appRoles"].AsArray().SingleOrDefault(x => (string)x["id"] == (string)original["id"]);
                    if (retained == null) throw new Exception("Existing role removed.");
                    var writable = (JsonObject)original.DeepClone();
                    writable.Remove("origin");
                    if (!JsonNode.DeepEquals(writable, retained)) throw new Exception("Existing role changed.");
                }
                state.Application["appRoles"] = body["appRoles"].DeepClone();
                state.ServicePrincipal["appRoles"] = body["appRoles"].DeepClone();
                state.Writes++;
                return Reply(204, null);
            }
            if (request.Method == HttpMethod.Post && path == assignmentPath) {
                state.PostAttempts++;
                if (body.Count != 3 || (string)body["resourceId"] != state.ServicePrincipalId ||
                    !state.Groups.ContainsKey((string)body["principalId"])) throw new Exception("Assignment escaped authoritative group/resource.");
                if (state.PostAttempts == state.FailPostNumber) return Reply(403, new JsonObject());
                var assignment = (JsonObject)body.DeepClone();
                assignment["id"] = "new-assignment-" + state.PostAttempts;
                assignment["principalType"] = "Group";
                state.Assignments.Add(assignment.DeepClone());
                state.Writes++;
                return Reply(201, assignment);
            }
            throw new Exception("Unexpected Graph write.");
        }
    }
}
'@
}

function Assert-Condition([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Fails([scriptblock]$Action, [string]$Pattern) {
    $message = $null
    try { & $Action } catch { $message = $_.Exception.Message }
    if (-not $message -or $message -notmatch $Pattern) { throw "Expected failure '$Pattern'; actual: $message" }
}
function Copy-FixtureValue($Value) {
    ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 100) -AsHashtable -Depth 100 -NoEnumerate
}
function ConvertTo-FixtureNode($Value) {
    ,([Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject $Value -Depth 100)))
}

$directory = Join-Path ([IO.Path]::GetTempPath()) ('entra-tier-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $directory
$applicationId = '11111111-1111-4111-8111-111111111111'
$tenantId = '22222222-2222-4222-8222-222222222222'
$userId = '99999999-9999-4999-8999-999999999999'
$definitions = Get-EntraTierDefinitions $applicationId $BicepExecutable
$hashes = @{catalog = ('A' * 64); definitions = ('B' * 64); implementation = ('C' * 64); bindings = ('D' * 64)}
$contexts = [Collections.Generic.List[object]]::new()

function New-Fixture {
    $state = [EntraTierDeploymentFixture.State]::new()
    $state.ApplicationId = $applicationId
    $state.ApplicationObjectId = '33333333-3333-4333-8333-333333333333'
    $state.ServicePrincipalId = '44444444-4444-4444-8444-444444444444'
    $roles = @(
        @{id = '55555555-5555-4555-8555-555555555555'; allowedMemberTypes = @('User'); description = 'Legacy Standard'; displayName = 'Standard'; isEnabled = $true; value = 'BYOK.Standard'},
        @{id = '66666666-6666-4666-8666-666666666666'; allowedMemberTypes = @('User'); description = 'Legacy Power'; displayName = 'Power'; isEnabled = $true; value = 'BYOK.Power'}
    )
    $state.Application = ConvertTo-FixtureNode @{
        id = $state.ApplicationObjectId; appId = $applicationId; displayName = 'Existing gateway'; appRoles = $roles
        api = @{requestedAccessTokenVersion = 2; preAuthorizedApplications = @(@{appId = 'unchanged-client'; delegatedPermissionIds = @('unchanged-scope')})}
        identifierUris = @('api://existing-gateway'); optionalClaims = $null; groupMembershipClaims = $null
        requiredResourceAccess = @(@{resourceAppId = 'unchanged-api'; resourceAccess = @(@{id = 'unchanged-permission'; type = 'Scope'})})
    }
    $state.ServicePrincipal = ConvertTo-FixtureNode @{
        id = $state.ServicePrincipalId; appId = $applicationId; appOwnerOrganizationId = $tenantId
        appRoles = $roles; appRoleAssignmentRequired = $false
    }
    $bindings = @(
        for ($index = 0; $index -lt $definitions.tierRoles.Count; $index++) {
            $entry = $definitions.tierRoles[$index]
            $groupId = '{0:x8}-0000-4000-8000-000000000001' -f ($index + 100)
            $state.Groups[$groupId] = ConvertTo-FixtureNode @{id = $groupId; displayName = $entry.groupDisplayName; securityEnabled = $true}
            $members = @()
            if ($entry.tier -ceq 'byok-group-two-pw') { $members = @(@{id = $userId; '@odata.type' = '#microsoft.graph.user'}) }
            $state.Members[$groupId] = ConvertTo-FixtureNode $members
            @{tier = $entry.tier; groupId = $groupId}
        }
    )
    for ($index = 0; $index -lt 2; $index++) {
        $groupId = '{0:x8}-0000-4000-8000-000000000001' -f ($index + 1000)
        $state.Groups[$groupId] = ConvertTo-FixtureNode @{id = $groupId; displayName = $roles[$index].value; securityEnabled = $true}
        $state.Members[$groupId] = ConvertTo-FixtureNode @()
        $state.Assignments.Add((ConvertTo-FixtureNode @{
            id = "legacy-$index"; resourceId = $state.ServicePrincipalId; principalId = $groupId
            appRoleId = $roles[$index].id; principalType = 'Group'
        }))
    }
    $context = @{
        target = [ordered]@{cloudName = 'AzureUSGovernment'; tenantId = $tenantId; applicationId = $applicationId; graph = 'https://graph.microsoft.us'}
        client = [Net.Http.HttpClient]::new([EntraTierDeploymentFixture.Handler]::new($state))
    }
    $contexts.Add($context)
    @{
        state = $state; context = $context
        bindings = @{version = 1; tenantId = $tenantId; applicationId = $applicationId; bindings = $bindings}
    }
}
function New-Plan($Fixture) {
    New-EntraGroupTierPlan $Fixture.context $definitions $Fixture.bindings $hashes
}
function Save-Plan($Plan) {
    $path = Join-Path $directory ([guid]::NewGuid().ToString('N') + '.json')
    Save-ManualPolicyJson $path $Plan
    $path
}
function Invoke-Deployment($Fixture, $Plan, [switch]$WhatIf, [switch]$WithoutWindow, [string]$Hash = '') {
    $path = Save-Plan $Plan
    if (-not $Hash) { $Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
    $receipts = Join-Path $directory ([guid]::NewGuid().ToString('N'))
    $script:lastReceipts = $receipts
    Invoke-EntraGroupTierDeployment $Fixture.context $definitions $Fixture.bindings $hashes `
        -PlanPath $path -ApprovedPlanSha256 $Hash -ReceiptDirectory $receipts `
        -ConfirmExclusiveDirectoryChangeWindow:(-not $WithoutWindow) -WhatIf:$WhatIf -Confirm:$false
}

try {
    foreach ($source in @('entra-group-tiers.ps1','deploy-entra-group-tiers.ps1')) {
        $tokens = $null
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "..\$source"), [ref]$tokens, [ref]$errors)
        Assert-Condition (-not $errors.Count) "PowerShell parser errors in $source."
    }
    $expectedRoleCount = 4
    Assert-Condition ($definitions.tierRoles.Count -eq $expectedRoleCount) 'Provision only the four synthetic named roles, never legacy or Agentic roles.'
    $repeat = Get-EntraTierDefinitions $applicationId $BicepExecutable
    $other = Get-EntraTierDefinitions 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' $BicepExecutable
    Assert-Condition ((Get-EntraTierValueHash $definitions) -ceq (Get-EntraTierValueHash $repeat)) 'Role IDs must be deterministic across deployments.'
    Assert-Condition (@($definitions.tierRoles.role.id | Where-Object { $_ -in $other.tierRoles.role.id }).Count -eq 0) 'Role IDs must be scoped to the gateway application.'
    Assert-Condition ((Get-EntraTierValueHash @{a = 1; b = @(2,3)}) -ceq (Get-EntraTierValueHash ([ordered]@{b = @(2,3); a = 1}))) 'Hash dictionary keys canonically without reordering arrays.'
    $originalEnvironment = $env:BYOK_GATEWAY_API_APP_ID
    try {
        $env:BYOK_GATEWAY_API_APP_ID = $applicationId
        $root = Join-Path $PSScriptRoot '..\..'
        $copiedDefinitions = Join-Path $directory 'entra-group-tiers.example.gov.bicepparam'
        Copy-Item -LiteralPath (Join-Path $root 'infra\entra-group-tiers.example.gov.bicepparam') -Destination $copiedDefinitions
        $catalog = Get-Content -LiteralPath (Join-Path $root 'infra\apim-tier-catalog.example.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 100
        foreach ($tier in $catalog) {
            $tier.callsPerMinute++
            if ($tier.ContainsKey('monthlyGroupTokenQuota')) { $tier.monthlyGroupTokenQuota++ }
        }
        Save-ManualPolicyJson (Join-Path $directory 'apim-tier-catalog.example.json') $catalog
        $compiled = Join-Path $directory 'repriced-roles.json'
        $diagnostics = & $BicepExecutable build-params $copiedDefinitions --outfile $compiled 2>&1
        Assert-Condition ($LASTEXITCODE -eq 0) "Repriced role fixture failed: $($diagnostics -join [Environment]::NewLine)"
        $repriced = (Get-Content -LiteralPath $compiled -Raw | ConvertFrom-Json -AsHashtable -Depth 100).parameters.tierRoles.value
        Assert-Condition ((Get-EntraTierValueHash $definitions.tierRoles) -ceq (Get-EntraTierValueHash $repriced)) 'Individual/monthly quota changes must not alter any role ID or definition.'
    } finally { $env:BYOK_GATEWAY_API_APP_ID = $originalEnvironment }
    Write-Output 'PASS: catalog role rendering, deterministic application-scoped IDs, syntax and canonical hashes.'

    $originalAz = (Get-Item Function:Invoke-EntraTierAzJson).ScriptBlock
    $script:azMode = 'valid'
    $script:tokenRequests = 0
    function Invoke-EntraTierAzJson {
        param([string[]]$Arguments)
        switch ($Arguments -join ' ') {
            'account show' {
                @{tenantId = $(if ($script:azMode -ceq 'tenant') { 'wrong-tenant' } else { $tenantId }); environmentName = $(if ($script:azMode -ceq 'cloud') { 'AzureCloud' } else { 'AzureUSGovernment' }); state = 'Enabled'}
            }
            'cloud show' {
                @{name = 'AzureUSGovernment'; endpoints = @{microsoftGraphResourceId = $(if ($script:azMode -ceq 'endpoint') { 'https://unapproved.example' } else { 'https://graph.microsoft.us/' })}}
            }
            'account get-access-token --resource https://graph.microsoft.us' {
                $script:tokenRequests++
                @{tenant = $(if ($script:azMode -ceq 'token-tenant') { 'wrong-tenant' } else { $tenantId }); accessToken = $(if ($script:azMode -ceq 'token-empty') { '' } else { 'synthetic-not-logged' })}
            }
            default { throw 'Unexpected Azure CLI authentication request.' }
        }
    }
    try {
        foreach ($case in @('tenant','cloud','endpoint','token-tenant','token-empty')) {
            $script:azMode = $case
            $script:tokenRequests = 0
            Assert-Fails { New-EntraTierContext AzureUSGovernment $tenantId $applicationId } 'tenant|cloud|token'
            if ($case -cin @('tenant','cloud','endpoint')) { Assert-Condition ($script:tokenRequests -eq 0) 'Reject wrong contexts before token acquisition.' }
        }
        $script:azMode = 'valid'
        $context = New-EntraTierContext AzureUSGovernment $tenantId $applicationId
        try {
            Assert-Condition ($context.target.graph -ceq 'https://graph.microsoft.us' -and $context.client.DefaultRequestHeaders.Authorization.Scheme -ceq 'Bearer') 'Bind Graph authentication to the approved tenant/cloud.'
        } finally { $context.client.Dispose() }
    } finally { Set-Item Function:Invoke-EntraTierAzJson $originalAz }
    Write-Output 'PASS: exact tenant/cloud/Graph endpoint checks and token-tenant validation without acquiring real credentials.'

    $f = New-Fixture
    $plan = New-Plan $f
    Assert-Condition ($plan.changes.rolesToAdd.Count -eq $expectedRoleCount -and $plan.changes.assignmentsToAdd.Count -eq $expectedRoleCount -and
        $plan.before.application.appRoles.Count -eq 2 -and $plan.before.assignments.Count -eq 2 -and $f.state.Writes -eq 0) 'Preview must be additive and read-only.'
    Assert-Condition ($plan.distinctMappedUsers -eq 1) 'Audit the synthetic cohort independently from planning inputs.'
    $path = Save-Plan $plan
    $manifest = Get-EntraTierSourceHashes $path
    Assert-Condition ($manifest.implementation -ceq (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot '..\entra-group-tiers.ps1')).Hash) 'Bind approval to the implementation source.'
    $reads = $f.state.Reads
    Assert-Fails { Invoke-Deployment $f $plan -Hash ('0' * 64) } 'approved SHA256'
    Assert-Condition ($f.state.Reads -eq $reads -and $f.state.Writes -eq 0) 'Reject an unapproved plan before directory reads or writes.'
    Assert-Fails { Invoke-Deployment $f $plan -WithoutWindow } 'exclusive directory-change window'
    $null = Invoke-Deployment $f $plan -WhatIf
    Assert-Condition ($f.state.Writes -eq 0) 'WhatIf and missing exclusive-window confirmation must not write.'
    Write-Output 'PASS: preview, plan-file approval, source manifest, explicit change window and WhatIf boundaries.'

    $result = Invoke-Deployment $f $plan
    Assert-Condition ($result.status -ceq 'Verified' -and $result.rolesAdded -eq $expectedRoleCount -and $result.assignmentsAdded -eq $expectedRoleCount -and
        $f.state.PatchAttempts -eq 1 -and $f.state.PostAttempts -eq $expectedRoleCount -and $f.state.Writes -eq ($expectedRoleCount + 1)) 'Apply exactly one additive role PATCH and the synthetic group assignments.'
    $completion = Get-Content -LiteralPath (Join-Path $lastReceipts 'completion.json') -Raw | ConvertFrom-Json
    Assert-Condition ($completion.completed -eq $true -and $completion.writesAccepted -eq ($expectedRoleCount + 1)) 'Persist verified completion, not just accepted requests.'
    $again = New-Plan $f
    $result = Invoke-Deployment $f $again
    Assert-Condition ($again.changes.rolesToAdd.Count -eq 0 -and $again.changes.assignmentsToAdd.Count -eq 0 -and
        $result.writes -eq 0 -and $f.state.Writes -eq ($expectedRoleCount + 1)) 'Reapplying desired state must be a verified no-op.'
    Write-Output 'PASS: synthetic roles/assignments, legacy/API/client-permission/member preservation, receipts and idempotence.'

    $f = New-Fixture
    $extra = @{
        id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; allowedMemberTypes = @('Application')
        description = $null; displayName = 'Unmapped application role'; isEnabled = $true
        value = 'Unmapped.Custom'; origin = 'Application'
    }
    $f.state.Application['appRoles'].AsArray().Add((ConvertTo-FixtureNode $extra))
    $f.state.ServicePrincipal['appRoles'].AsArray().Add((ConvertTo-FixtureNode $extra))
    $f.state.Assignments.Add((ConvertTo-FixtureNode @{
        id = 'unmapped-preserved'; resourceId = $f.state.ServicePrincipalId; principalId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
        principalType = 'ServicePrincipal'; appRoleId = $extra.id
    }))
    $plan = New-Plan $f
    $result = Invoke-Deployment $f $plan
    Assert-Condition ($result.status -ceq 'Verified' -and $f.state.Application['appRoles'].AsArray().Count -eq ($expectedRoleCount + 3) -and
        $f.state.Assignments.Count -eq ($expectedRoleCount + 3)) 'Preserve unrelated application roles/assignments and nullable metadata, omitting only read-only origin from PATCH.'
    Write-Output 'PASS: unrelated roles/assignments and nullable role metadata remain preserved.'

    foreach ($case in @('source','expired','target','membership','application','assignments','latest-read')) {
        $f = New-Fixture
        $plan = New-Plan $f
        $pattern = 'drift|changed|expired'
        switch ($case) {
            'source' { $plan.sourceHashes = @{} }
            'expired' { $plan.capturedUtc = [DateTimeOffset]::UtcNow.AddMinutes(-31).ToString('o') }
            'target' { $plan.target = @{} }
            'membership' {
                $group = $f.bindings.bindings[0].groupId
                $f.state.Members[$group].Add((ConvertTo-FixtureNode @{id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; '@odata.type' = '#microsoft.graph.user'}))
            }
            'application' { $f.state.Application['displayName'] = [Text.Json.Nodes.JsonValue]::Create('Changed after preview') }
            'assignments' { $f.state.Assignments.RemoveAt(0) }
            'latest-read' { $f.state.RaceOnLatestRead = $true; $pattern = 'immediately before PATCH' }
        }
        Assert-Fails { Invoke-Deployment $f $plan } $pattern
        Assert-Condition ($f.state.Writes -eq 0) "Unsafe write after $case drift."
    }
    Write-Output 'PASS: target, approval age, source, application, membership, assignment and immediate pre-PATCH drift guards.'

    foreach ($case in @('name','security','duplicate-binding','nested','partial-members','role-id','legacy-disabled','overlap','named-overlap','unexpected-assignee','sp-drift')) {
        $f = New-Fixture
        $group = $f.bindings.bindings[0].groupId
        $pattern = 'authoritative|distinct|nested|direct/transitive|conflicts|legacy|Conflicting|outside|Service-principal'
        switch ($case) {
            'name' { $f.state.Groups[$group]['displayName'] = [Text.Json.Nodes.JsonValue]::Create('Wrong security group') }
            'security' { $f.state.Groups[$group]['securityEnabled'] = [Text.Json.Nodes.JsonValue]::Create($false) }
            'duplicate-binding' { $f.bindings.bindings[1].groupId = $group }
            'nested' { $f.state.Members[$group].Add((ConvertTo-FixtureNode @{id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; '@odata.type' = '#microsoft.graph.group'})) }
            'partial-members' { $f.state.Transitive[$group] = ConvertTo-FixtureNode @(@{id = $userId; '@odata.type' = '#microsoft.graph.user'}) }
            'role-id' {
                $role = Copy-FixtureValue $definitions.tierRoles[0].role
                $role.id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
                $f.state.Application['appRoles'].AsArray().Add((ConvertTo-FixtureNode $role))
            }
            'legacy-disabled' { $f.state.Application['appRoles'][0]['isEnabled'] = [Text.Json.Nodes.JsonValue]::Create($false) }
            'overlap' {
                $legacy = [string]$f.state.Assignments[0]['principalId']
                $f.state.Members[$legacy].Add((ConvertTo-FixtureNode @{id = $userId; '@odata.type' = '#microsoft.graph.user'}))
            }
            'named-overlap' { $f.state.Members[$group].Add((ConvertTo-FixtureNode @{id = $userId; '@odata.type' = '#microsoft.graph.user'})) }
            'sp-drift' { $f.state.ServicePrincipal['appRoles'].AsArray().RemoveAt(0) }
            'unexpected-assignee' {
                $f.state.Assignments.Add((ConvertTo-FixtureNode @{
                    id = 'unexpected'; principalId = $userId; principalType = 'User'
                    resourceId = $f.state.ServicePrincipalId; appRoleId = $definitions.tierRoles[0].role.id
                }))
            }
        }
        Assert-Fails { New-Plan $f } $pattern
        Assert-Condition ($f.state.Writes -eq 0) "Unsafe write for $case."
    }
    Write-Output 'PASS: authoritative security-group identity, unique bindings, direct membership, legacy and ambiguity checks.'

    foreach ($case in @('bad-host','repeated-link','incomplete')) {
        $f = New-Fixture
        switch ($case) {
            'bad-host' { $f.state.BadNextLink = $true }
            'repeated-link' { $f.state.RepeatedNextLink = $true }
            'incomplete' { $f.state.IncompleteCollection = $true }
        }
        Assert-Fails { New-Plan $f } 'continuation|incomplete'
        Assert-Condition ($f.state.Writes -eq 0) 'Invalid collection/pagination must never authorize writes.'
    }
    $f = New-Fixture
    $f.state.Paged = $true
    $plan = New-Plan $f
    Assert-Condition ($plan.before.assignments.Count -eq 2) 'Read every assignment page.'
    Write-Output 'PASS: complete collections, bounded pagination, cycle detection and cross-host continuation rejection.'

    foreach ($case in @('patch','assignment')) {
        $f = New-Fixture
        $plan = New-Plan $f
        if ($case -ceq 'patch') { $f.state.FailPatchStatus = 403 } else { $f.state.FailPostNumber = 2 }
        Assert-Fails { Invoke-Deployment $f $plan } 'HTTP 403'
        $completion = Get-Content -LiteralPath (Join-Path $lastReceipts 'completion.json') -Raw | ConvertFrom-Json
        Assert-Condition ($completion.completed -eq $false -and $f.state.PatchAttempts -eq 1) 'Persist failure and never retry a role write.'
        if ($case -ceq 'assignment') {
            Assert-Condition ($f.state.PostAttempts -eq 2 -and $completion.writesAccepted -eq 2) 'Stop at the failing assignment, recording accepted partial work.'
            $f.state.FailPostNumber = 0
            $remaining = New-Plan $f
            Assert-Condition ($remaining.changes.rolesToAdd.Count -eq 0 -and $remaining.changes.assignmentsToAdd.Count -eq ($expectedRoleCount - 1)) 'Replan only the remaining additive work.'
            $result = Invoke-Deployment $f $remaining
            Assert-Condition ($result.status -ceq 'Verified' -and $f.state.PatchAttempts -eq 1) 'Recover idempotently without replacing roles or replaying accepted assignments.'
        }
    }
    Write-Output 'PASS: explicit permission failures, persistent attempt/failure receipts, no write retries and partial-rollout recovery.'
    Write-Output 'PASS: Entra tier deployment regressions completed without Azure authentication or live directory/model calls.'
} finally {
    foreach ($context in $contexts) { $context.client.Dispose() }
    Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction Stop
}
