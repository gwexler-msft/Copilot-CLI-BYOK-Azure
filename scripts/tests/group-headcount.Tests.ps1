#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\apim-group-headcount.ps1')

if (-not ('GroupHeadcountFixture.State' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
namespace GroupHeadcountFixture {
    public sealed class State {
        public Dictionary<string, JsonObject> Groups = new();
        public Dictionary<string, JsonArray> Members = new(), Transitive = new();
        public int Reads, Writes, FailStatus;
        public bool Paged, BadNextLink, RepeatedNextLink, DuplicateId, IncompleteCollection;
    }
    public sealed class Handler : HttpMessageHandler {
        readonly State state;
        public Handler(State value) { state = value; }
        HttpResponseMessage Reply(int status, JsonNode body) {
            var response = new HttpResponseMessage((HttpStatusCode)status);
            response.Content = new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json");
            return response;
        }
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token) {
            if (request.Method != HttpMethod.Get) { state.Writes++; throw new Exception("Headcount collection must be GET-only."); }
            state.Reads++;
            if (state.FailStatus != 0) return Task.FromResult(Reply(state.FailStatus, new JsonObject()));
            if (request.RequestUri.Host != "graph.microsoft.us") throw new Exception("Wrong Graph host.");
            string path = request.RequestUri.AbsolutePath;
            foreach (string id in state.Groups.Keys) {
                string prefix = "/v1.0/groups/" + id;
                if (path == prefix) return Task.FromResult(Reply(200, state.Groups[id].DeepClone()));
                JsonArray values;
                if (path == prefix + "/members") values = (JsonArray)state.Members[id].DeepClone();
                else if (path == prefix + "/transitiveMembers/microsoft.graph.user") values = (JsonArray)state.Transitive[id].DeepClone();
                else continue;
                if (state.IncompleteCollection) return Task.FromResult(Reply(200, new JsonObject()));
                string next = null;
                if (state.Paged && values.Count > 1) {
                    if (request.RequestUri.Query.Contains("page=2")) values.RemoveAt(0);
                    else {
                        values = new JsonArray(values[0].DeepClone());
                        next = request.RequestUri.GetLeftPart(UriPartial.Path) + request.RequestUri.Query + "&page=2";
                    }
                }
                if (state.DuplicateId && values.Count > 0) values.Add(values[0].DeepClone());
                if (state.BadNextLink) next = "https://unapproved.example" + path + "?page=2";
                if (state.RepeatedNextLink) { values = new JsonArray(); next = request.RequestUri.GetLeftPart(UriPartial.Path) + "?page=2"; }
                var result = new JsonObject {["value"] = values};
                if (next != null) result["@odata.nextLink"] = next;
                return Task.FromResult(Reply(200, result));
            }
            throw new Exception("Unexpected Graph request.");
        }
    }
}
'@
}

function Assert-Headcount([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-HeadcountFails([scriptblock]$Action, [string]$Pattern) {
    $message = $null
    try { & $Action | Out-Null } catch { $message = $_.Exception.Message }
    Assert-Headcount ($null -ne $message -and $message -match $Pattern) "Expected '$Pattern'; actual: $message"
}
function Copy-HeadcountValue($Value) {
    ,(ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 100) -AsHashtable -Depth 100 -NoEnumerate)
}
function ConvertTo-HeadcountNode($Value) {
    ,([Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject $Value -Depth 100)))
}
function Set-HeadcountFixtureMembers($Fixture, [int]$Index, [int]$Count, [switch]$NonUsers) {
    $members = @(
        for ($i=0; $i -lt $Count; $i++) {
            @{id=[guid]::NewGuid().ToString();'@odata.type'='#microsoft.graph.user'}
        }
        if ($NonUsers) {
            @{id=[guid]::NewGuid().ToString();'@odata.type'='#microsoft.graph.device'}
            @{id=[guid]::NewGuid().ToString();'@odata.type'='#microsoft.graph.servicePrincipal'}
        }
    )
    $id = $Fixture.groupIds[$Index]
    $Fixture.state.Members[$id] = ConvertTo-HeadcountNode $members
    $Fixture.state.Transitive[$id] = ConvertTo-HeadcountNode @($members | Where-Object { $_.'@odata.type' -ceq '#microsoft.graph.user' } | ForEach-Object { @{id=$_.id} })
}
function New-HeadcountFixture {
    param([int]$First=5, [int]$Second=0, [switch]$Legacy)
    $path = (New-Item -ItemType Directory -Path (Join-Path $directory ([guid]::NewGuid().ToString('N')))).FullName
    $groupIds = @([guid]::NewGuid().ToString(),[guid]::NewGuid().ToString())
    $catalog = @(
        [ordered]@{name='byok-standard';displayName='BYOK Standard';description='Legacy';callsPerMinute=60;tokensPerMinute=150000;monthlyCallQuota=50000},
        [ordered]@{name='byok-group-one-std';displayName='BYOK-GROUP-ONE-STD';description='One';callsPerMinute=60;tokensPerMinute=150000;monthlyCallQuota=50000;monthlyGroupTokenQuota=90000000},
        [ordered]@{name='byok-group-two-pw';displayName='BYOK-GROUP-TWO-PW';description='Two';callsPerMinute=120;tokensPerMinute=600000;monthlyCallQuota=200000;monthlyGroupTokenQuota=90000000}
    )
    if ($Legacy) {
        $catalog[0].name='byok-agentic';$catalog[0].displayName='BYOK Agentic'
        $catalog[0].callsPerMinute=120;$catalog[0].tokensPerMinute=900000;$catalog[0].monthlyCallQuota=200000
        $catalog[1].name='byok-standard';$catalog[1].displayName='BYOK Standard';$catalog[1].monthlyGroupTokenQuota=18000000
        $catalog[2].name='byok-power';$catalog[2].displayName='BYOK Power';$catalog[2].monthlyGroupTokenQuota=18000000
    }
    $state = [GroupHeadcountFixture.State]::new()
    $target = [ordered]@{
        cloudName='AzureUSGovernment';tenantId=[guid]::NewGuid().ToString()
        applicationId=[guid]::NewGuid().ToString();graph='https://graph.microsoft.us'
    }
    $bindings = [ordered]@{version=1;tenantId=$target.tenantId;applicationId=$target.applicationId;bindings=@(
        @{tier=$catalog[1].name;groupId=$groupIds[0]},@{tier=$catalog[2].name;groupId=$groupIds[1]}
    )}
    for ($i=0; $i -lt 2; $i++) {
        $groupName=$catalog[$i+1].displayName
        if ($Legacy) {
            $groupName=@('BYOK.Standard','BYOK.Power')[$i]
            $bindings.bindings[$i].groupName=$groupName
        }
        $state.Groups[$groupIds[$i]] = ConvertTo-HeadcountNode @{id=$groupIds[$i];displayName=$groupName;securityEnabled=$true}
    }
    $paths = @{
        catalog=(Join-Path $path 'catalog.json');settings=(Join-Path $path 'settings.json')
        bindings=(Join-Path $path 'bindings.json');sizing=(Join-Path $path 'sizing.json')
    }
    Save-ManualPolicyJson $paths.catalog $catalog
    $managed=@(if ($Legacy) { foreach ($tier in @($catalog[1],$catalog[2])) { @{tier=$tier.name;mode='Headcount';lastManagedQuota=18000000} } })
    Save-ManualPolicyJson $paths.settings @{version=1;groups=$managed}
    Save-ManualPolicyJson $paths.bindings $bindings
    Save-ManualPolicyJson $paths.sizing @{schemaVersion=1;assumptions=@{baselineDevelopers=10};calculation=@{conservativeTokensPerDeveloper=9000000;baselineGroupTokenQuota=90000000}}
    $fixture = @{
        path=$path;paths=$paths;groupIds=$groupIds;state=$state
        context=@{target=$target;client=[Net.Http.HttpClient]::new([GroupHeadcountFixture.Handler]::new($state))}
    }
    Set-HeadcountFixtureMembers $fixture 0 $First
    Set-HeadcountFixtureMembers $fixture 1 $Second
    $fixture
}
function Get-HeadcountFixtureInputs($Fixture) {
    Get-ApimHeadcountInputs $Fixture.paths.catalog $Fixture.paths.settings $Fixture.paths.sizing $Fixture.paths.bindings
}
function New-HeadcountFixturePackage($Fixture) {
    $inputs = Get-HeadcountFixtureInputs $Fixture
    $snapshot = Get-ApimHeadcountSnapshot $Fixture.context $inputs
    New-ApimHeadcountPackage $inputs $snapshot $Fixture.context.target (Join-Path $Fixture.path 'package') CatalogOnly
}
function Get-HeadcountPolicy([long]$Quota, [string]$Tier='byok-group-one-std') {
    '<policies><inbound><base /><set-variable name="byokGroupMonthlyTokenQuota" value="@(' + $Quota +
    ')" /><set-variable name="byokGroupMonthlyQuotaStartedUtc" value="@(DateTime.UtcNow)" /><llm-token-limit id="byok-group-monthly-' +
    $Tier + '" counter-key="group-unchanged" token-quota="' + $Quota +
    '" token-quota-period="Monthly" estimate-prompt-tokens="true" /></inbound><outbound><base /><set-body> keep payload </set-body></outbound><on-error><base /></on-error></policies>'
}

$directory = (New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('byok-headcount-tests-' + [guid]::NewGuid().ToString('N')))).FullName
$fixtures = [Collections.Generic.List[object]]::new()
try {
    $fixture = New-HeadcountFixture -First 5 -Second 0
    $fixtures.Add($fixture)
    Set-HeadcountFixtureMembers $fixture 0 5 -NonUsers
    $fixture.state.Paged = $true
    $inputs = Get-HeadcountFixtureInputs $fixture
    $snapshot = Get-ApimHeadcountSnapshot $fixture.context $inputs
    $proposal = New-ApimHeadcountProposal $inputs $snapshot
    Assert-Headcount ($snapshot.groups[0].userCount -eq 5 -and $snapshot.groups[0].excludedNonUserCount -eq 2 -and $snapshot.groups[1].userCount -eq 0) 'Pagination, user-only counts or empty groups were counted incorrectly.'
    Assert-Headcount ($proposal.groups[0].proposedQuota -eq 45000000 -and $proposal.groups[1].proposedQuota -eq 90000000 -and $proposal.groups[1].status -ceq 'EmptyGroupQuotaPreserved') 'Five users must receive 45M; an empty group must retain its existing positive cap.'
    Assert-Headcount ((Get-EntraTierValueHash $proposal.catalog[0]) -ceq (Get-EntraTierValueHash $inputs.catalog[0])) 'Legacy settings changed.'
    foreach ($field in @('name','displayName','description','callsPerMinute','tokensPerMinute','monthlyCallQuota')) {
        Assert-Headcount ($proposal.catalog[1][$field] -ceq $inputs.catalog[1][$field]) "Unrelated catalog field changed: $field"
    }
    $text = ConvertTo-Json -InputObject $snapshot -Depth 100
    foreach ($member in $fixture.state.Members[$fixture.groupIds[0]]) {
        Assert-Headcount (-not $text.Contains([string]$member['id'])) 'A raw directory user/device ID leaked into the headcount snapshot.'
    }
    Assert-Headcount ($fixture.state.Writes -eq 0) 'Collection attempted a directory write.'
    Write-Output 'PASS: complete paginated direct-user counts, non-user exclusion, empty-group preservation, privacy and unchanged legacy/individual limits.'

    foreach ($count in @(1,5,10,15,20,238)) {
        $copy = Copy-HeadcountValue $snapshot
        $copy.groups[0].userCount = $count
        $scaled = New-ApimHeadcountProposal $inputs $copy
        Assert-Headcount ($scaled.groups[0].proposedQuota -eq [long]$count*9000000) "Wrong exact quota for $count users."
    }
    $copy.groups[0].userCount = 239
    $overflow = New-ApimHeadcountProposal $inputs $copy
    Assert-Headcount ($overflow.summary.blockedGroups -eq 1 -and $overflow.groups[0].status -ceq 'BlockedQuotaOverflow') 'Unsupported quotas must block rather than overflow, clamp or remove enforcement.'
    foreach ($bad in @(-1,1.5,'5')) {
        $copy.groups[0].userCount = $bad
        Assert-HeadcountFails { New-ApimHeadcountProposal $inputs $copy } 'counts'
    }
    Write-Output 'PASS: exact 1/5/10/15/20/238-member scaling, explicit 239-member overflow block and rejected invalid counts.'
    $emptyFixture = New-HeadcountFixture -First 0 -Second 0
    $fixtures.Add($emptyFixture)
    $emptyInputs = Get-HeadcountFixtureInputs $emptyFixture
    $emptySnapshot = Get-ApimHeadcountSnapshot $emptyFixture.context $emptyInputs
    $emptyProposal = New-ApimHeadcountProposal $emptyInputs $emptySnapshot
    Assert-Headcount ($emptySnapshot.distinctUsers -eq 0 -and $emptyProposal.summary.emptyGroups -eq 2 -and
        $emptyProposal.summary.changedGroups -eq 0 -and @($emptyProposal.groups | Where-Object proposedQuota -NE 90000000).Count -eq 0) 'An all-empty initial setup must retain every positive cap and report zero, not null, users.'

    $manual = Copy-HeadcountValue $inputs
    $manual.groups[0].monthlyGroupTokenQuota = 123456789
    $manual.settingsMap['byok-group-one-std'] = @{tier='byok-group-one-std';mode='Headcount';lastManagedQuota=90000000}
    $override = New-ApimHeadcountProposal $manual $snapshot
    Assert-Headcount ($override.groups[0].proposedQuota -eq 123456789 -and $override.groups[0].status -ceq 'ManualOverridePreserved' -and $override.settings.groups[0].mode -ceq 'Fixed') 'A later manual catalog edit must become a preserved fixed override.'
    $manual.settingsMap['byok-group-one-std'] = @{tier='byok-group-one-std';mode='Headcount';lastManagedQuota=123456789;tokensPerUser=12000000}
    $custom = New-ApimHeadcountProposal $manual $snapshot
    Assert-Headcount ($custom.groups[0].proposedQuota -eq 60000000) 'A per-group tokens-per-user override was not honored.'
    $manual.settingsMap['byok-group-one-std'].mode = 'Fixed'
    Assert-Headcount ((New-ApimHeadcountProposal $manual $snapshot).groups[0].proposedQuota -eq 123456789) 'Fixed mode must preserve the explicit group allowance.'
    Write-Output 'PASS: independent per-group rates, explicit fixed caps and detected manual edits survive future manual syncs.'

    $legacyFixture=New-HeadcountFixture -First 2 -Second 3 -Legacy
    $fixtures.Add($legacyFixture)
    $legacyInputs=Get-HeadcountFixtureInputs $legacyFixture
    $legacySnapshot=Get-ApimHeadcountSnapshot $legacyFixture.context $legacyInputs
    $legacyProposal=New-ApimHeadcountProposal $legacyInputs $legacySnapshot
    Assert-Headcount ($legacyInputs.groups.Count -eq 2 -and $legacySnapshot.distinctUsers -eq 5 -and
        $legacySnapshot.groups[0].groupName -ceq 'BYOK.Standard' -and $legacySnapshot.groups[1].groupName -ceq 'BYOK.Power' -and
        $legacyProposal.groups[0].proposedQuota -eq 18000000 -and $legacyProposal.groups[1].proposedQuota -eq 27000000 -and
        (Get-EntraTierValueHash $legacyProposal.catalog[0]) -ceq (Get-EntraTierValueHash $legacyInputs.catalog[0])) 'Capped legacy pools require exact explicit directory-name bindings, independent user-sized caps and unchanged native-only Agentic.'
    $legacyCustom=Copy-HeadcountValue $legacyInputs
    $legacyCustom.settingsMap['byok-power'].tokensPerUser=12000000
    Assert-Headcount ((New-ApimHeadcountProposal $legacyCustom $legacySnapshot).groups[1].proposedQuota -eq 36000000) 'A legacy per-group rate override must remain independent.'
    $legacyBindings=Read-ApimTierJson $legacyFixture.paths.bindings
    $legacyBindingsPath=$legacyFixture.paths.bindings
    $missingName=Copy-HeadcountValue $legacyBindings
    $null=$missingName.bindings[0].Remove('groupName')
    $legacyFixture.paths.bindings=Join-Path $legacyFixture.path 'bindings.missing-name.json'
    Save-ManualPolicyJson $legacyFixture.paths.bindings $missingName
    Assert-HeadcountFails { Get-HeadcountFixtureInputs $legacyFixture } 'explicit authoritative groupName'
    $legacyFixture.paths.bindings=$legacyBindingsPath
    $namedBindings=Read-ApimTierJson $fixture.paths.bindings
    $namedBindingsPath=$fixture.paths.bindings
    $renamedBinding=Copy-HeadcountValue $namedBindings
    $renamedBinding.bindings[0].groupName='BYOK.Standard'
    $fixture.paths.bindings=Join-Path $fixture.path 'bindings.alias.json'
    Save-ManualPolicyJson $fixture.paths.bindings $renamedBinding
    Assert-HeadcountFails { Get-HeadcountFixtureInputs $fixture } 'exact catalog group name'
    $fixture.paths.bindings=$namedBindingsPath
    $legacyFixture.state.Groups[$legacyFixture.groupIds[0]]['displayName']='BYOK Standard'
    Assert-HeadcountFails { Get-ApimHeadcountSnapshot $legacyFixture.context $legacyInputs } 'renamed'
    $legacyFixture.state.Groups[$legacyFixture.groupIds[0]]['displayName']='BYOK.Standard'
    Write-Output 'PASS: explicitly opted-in legacy pools use authoritative dotted directory names, independent rates and unchanged Agentic; missing names, aliases and renamed groups fail closed.'

    foreach ($case in @('BadNextLink','RepeatedNextLink','DuplicateId','IncompleteCollection')) {
        $fixture.state.$case = $true
        Assert-HeadcountFails { Get-ApimHeadcountSnapshot $fixture.context $inputs } 'continuation|duplicate|incomplete'
        $fixture.state.$case = $false
    }
    foreach ($status in @(403,429,500)) {
        $fixture.state.FailStatus = $status
        Assert-HeadcountFails { Get-ApimHeadcountSnapshot $fixture.context $inputs } "HTTP $status"
    }
    $fixture.state.FailStatus = 0
    $fixture.state.Groups[$fixture.groupIds[0]]['displayName'] = 'Wrong group'
    Assert-HeadcountFails { Get-ApimHeadcountSnapshot $fixture.context $inputs } 'renamed'
    $fixture.state.Groups[$fixture.groupIds[0]]['displayName'] = 'BYOK-GROUP-ONE-STD'
    $fixture.state.Groups[$fixture.groupIds[0]]['securityEnabled'] = $false
    Assert-HeadcountFails { Get-ApimHeadcountSnapshot $fixture.context $inputs } 'security'
    $fixture.state.Groups[$fixture.groupIds[0]]['securityEnabled'] = $true
    $fixture.state.Members[$fixture.groupIds[1]].Add((ConvertTo-HeadcountNode @{id=[guid]::NewGuid().ToString();'@odata.type'='#microsoft.graph.group'}))
    Assert-HeadcountFails { Get-ApimHeadcountSnapshot $fixture.context $inputs } 'nested'
    Set-HeadcountFixtureMembers $fixture 1 0
    $fixture.state.Transitive[$fixture.groupIds[0]].Add((ConvertTo-HeadcountNode @{id=[guid]::NewGuid().ToString()}))
    Assert-HeadcountFails { Get-ApimHeadcountSnapshot $fixture.context $inputs } 'direct/transitive'
    Set-HeadcountFixtureMembers $fixture 0 5
    $duplicateUser = [string]$fixture.state.Members[$fixture.groupIds[0]][0]['id']
    $fixture.state.Members[$fixture.groupIds[1]].Add((ConvertTo-HeadcountNode @{id=$duplicateUser;'@odata.type'='#microsoft.graph.user'}))
    $fixture.state.Transitive[$fixture.groupIds[1]].Add((ConvertTo-HeadcountNode @{id=$duplicateUser}))
    Assert-HeadcountFails { Get-ApimHeadcountSnapshot $fixture.context $inputs } 'conflicting'
    Set-HeadcountFixtureMembers $fixture 1 0
    Write-Output 'PASS: hostile/repeated pagination, duplicate/partial collections, 403/429/500, renamed/nonsecurity/nested groups and conflicting memberships fail closed.'

    $before = Get-HeadcountPolicy 90000000
    $after = Get-HeadcountPolicy 45000000
    $change = @{tier='byok-group-one-std';currentQuota=90000000;proposedQuota=45000000}
    Assert-ApimHeadcountQuotaOnlyChange $before $after policies 1 @($change)
    foreach ($mutated in @(
        $after.Replace('group-unchanged','changed-counter'),
        $after.Replace('token-quota-period="Monthly"','token-quota-period="Daily"'),
        $after.Replace('estimate-prompt-tokens="true"','estimate-prompt-tokens="false"'),
        $after.Replace(' keep payload ','keep payload'),
        $after.Replace('@(45000000)','@(45000001)'),
        $after.Replace('<base />','<base /><return-response />')
    )) {
        Assert-HeadcountFails { Assert-ApimHeadcountQuotaOnlyChange $before $mutated policies 1 @($change) } 'differs|metadata|coverage'
    }
    Assert-HeadcountFails { Assert-ApimHeadcountQuotaOnlyChange $before $after policies 1 @(@{tier='byok-group-two-pw';currentQuota=90000000;proposedQuota=45000000}) } 'exact'
    foreach ($tier in @('byok-standard','byok-power')) {
        $old=Get-HeadcountPolicy 18000000 $tier
        $new=Get-HeadcountPolicy 27000000 $tier
        $delta=@{tier=$tier;currentQuota=18000000;proposedQuota=27000000}
        Assert-ApimHeadcountQuotaOnlyChange $old $new policies 1 @($delta)
        $uncapped=Read-ManualPolicyXmlDocument $old policies
        $node=$uncapped.SelectSingleNode('//llm-token-limit')
        $null=$node.ParentNode.RemoveChild($node)
        Assert-HeadcountFails { Assert-ApimHeadcountQuotaOnlyChange $uncapped.OuterXml $new policies 1 @($delta) } 'coverage'
    }
    Assert-HeadcountFails { Assert-ApimHeadcountQuotaOnlyChange (Get-HeadcountPolicy 18000000 'byok-agentic') (Get-HeadcountPolicy 27000000 'byok-agentic') policies 1 @(@{tier='byok-agentic';currentQuota=18000000;proposedQuota=27000000}) } 'Invalid monthly-pool'
    Write-Output 'PASS: amount-only XML proof updates limiter+trusted metadata together and rejects counter, cadence, payload, auth/flow and unrelated-group mutations.'

    $fixture2 = New-HeadcountFixture -First 5 -Second 0
    $fixtures.Add($fixture2)
    $result = New-HeadcountFixturePackage $fixture2
    $manifest = Read-ApimTierJson $result.reviewPath
    $csv = @(Import-Csv -LiteralPath (Join-Path (Split-Path $result.reviewPath) 'group-headcount.csv'))
    Assert-Headcount ($csv.Count -eq 2 -and $csv[0].groupName -ceq 'BYOK-GROUP-ONE-STD' -and $csv[0].userCount -ceq '5' -and
        $csv[0].proposedQuota -ceq '45000000' -and $csv[1].userCount -ceq '0') 'The operator CSV must contain real group names/counts/quotas, not blank dictionary projections.'
    Assert-Headcount ($manifest.summary.distinctUsers -eq 5 -and $manifest.summary.decreases -eq 1 -and $manifest.summary.emptyGroups -eq 1) 'Review summary is incorrect.'
    Assert-Headcount ($manifest.policies.Count -eq 0 -and $manifest.scope -ceq 'CatalogOnly') 'Initial setup must not need or mutate APIM.'
    Assert-HeadcountFails { Invoke-ApimHeadcountPackage (Split-Path $result.reviewPath) ('0'*64) $fixture2.context $null -ConfirmExclusiveSourceChangeWindow -ApproveDecreases } 'SHA256'
    Assert-HeadcountFails { Invoke-ApimHeadcountPackage (Split-Path $result.reviewPath) $result.reviewSha256 $fixture2.context $null -ApproveDecreases } 'exclusive'
    Assert-HeadcountFails { Invoke-ApimHeadcountPackage (Split-Path $result.reviewPath) $result.reviewSha256 $fixture2.context $null -ConfirmExclusiveSourceChangeWindow } 'decreases'
    $done = Invoke-ApimHeadcountPackage (Split-Path $result.reviewPath) $result.reviewSha256 $fixture2.context $null -ConfirmExclusiveSourceChangeWindow -ApproveDecreases
    $applied = Read-ApimTierJson $fixture2.paths.catalog Array
    $appliedSettings = Read-ApimTierJson $fixture2.paths.settings
    Assert-Headcount ($done.status -ceq 'CatalogReadyForInitialDeployment' -and $applied[1].monthlyGroupTokenQuota -eq 45000000 -and $applied[2].monthlyGroupTokenQuota -eq 90000000) 'Approved initial catalog was not persisted exactly.'
    Assert-Headcount ($appliedSettings.groups.Count -eq 2 -and $appliedSettings.groups[0].lastManagedQuota -eq 45000000 -and $fixture2.state.Writes -eq 0) 'Managed state was not persisted or Azure was mutated.'
    $nextInputs = Get-HeadcountFixtureInputs $fixture2
    $next = New-ApimHeadcountProposal $nextInputs (Get-ApimHeadcountSnapshot $fixture2.context $nextInputs)
    Assert-Headcount ($next.summary.changedGroups -eq 0) 'Unchanged membership must produce an idempotent sizing proposal.'
    Assert-HeadcountFails { Invoke-ApimHeadcountPackage (Split-Path $result.reviewPath) $result.reviewSha256 $fixture2.context $null -ConfirmExclusiveSourceChangeWindow -ApproveDecreases } 'changed|attempt'
    Assert-Headcount ((Test-Path -LiteralPath (Join-Path (Split-Path $result.reviewPath) 'apply\completion.json'))) 'Completion evidence is missing.'
    Write-Output 'PASS: approved initial setup persists both source files with backup/receipts; missing SHA/window/decrease approval and replay are rejected; next sync is idempotent.'

    $fixture3 = New-HeadcountFixture
    $fixtures.Add($fixture3)
    $result3 = New-HeadcountFixturePackage $fixture3
    $baselineHash = (Get-FileHash -LiteralPath $fixture3.paths.catalog -Algorithm SHA256).Hash
    Set-HeadcountFixtureMembers $fixture3 0 6
    Assert-HeadcountFails { Invoke-ApimHeadcountPackage (Split-Path $result3.reviewPath) $result3.reviewSha256 $fixture3.context $null -ConfirmExclusiveSourceChangeWindow -ApproveDecreases } 'Membership'
    Assert-Headcount ((Get-FileHash -LiteralPath $fixture3.paths.catalog -Algorithm SHA256).Hash -ceq $baselineHash) 'A changed membership snapshot modified source.'
    Set-HeadcountFixtureMembers $fixture3 0 5
    $artifact = Join-Path (Split-Path $result3.reviewPath) 'catalog.proposed.json'
    [IO.File]::AppendAllText($artifact, ' ')
    Assert-HeadcountFails { Invoke-ApimHeadcountPackage (Split-Path $result3.reviewPath) $result3.reviewSha256 $fixture3.context $null -ConfirmExclusiveSourceChangeWindow -ApproveDecreases } 'artifact changed'
    Assert-Headcount ((Get-FileHash -LiteralPath $fixture3.paths.catalog -Algorithm SHA256).Hash -ceq $baselineHash) 'A tampered artifact modified source.'
    Write-Output 'PASS: membership races and tampered review artifacts stop before source or Azure writes.'

    $savedFunctions = @{}
    foreach ($name in @('Invoke-ApimTierConsistencyAudit','Read-ManualPolicyVersion','Write-ManualPolicyVersion')) {
        $savedFunctions[$name] = (Get-Item "Function:\$name").ScriptBlock
    }
    try {
        $fixture4 = New-HeadcountFixture -First 5 -Second 0
        $fixtures.Add($fixture4)
        $service = New-ManualPolicyServiceTarget AzureUSGovernment ([guid]::NewGuid()) 'fixture-rg' 'fixture-apim'
        $arm = @{target=$service;client=$fixture4.context.client}
        $catalog = Read-ApimTierJson $fixture4.paths.catalog Array
        $mappings = @(@{claimValue='BYOK.Standard';tier='byok-standard'}) + @($catalog | Where-Object { $_.name -cmatch '^byok-group-' } |
            ForEach-Object { @{claimValue=$_.displayName;tier=$_.name} })
        $tiering = @{entra=@{enabled=$true;mappings=$mappings};okta=@{enabled=$true;claimName='byok_tier';mappings=$mappings}}
        $callerPath = Join-Path $fixture4.path 'caller.parameters.json'
        Save-ManualPolicyJson $callerPath @{parameters=@{
            apimName=@{value='fixture-apim'};resourcePrefix=@{value=''};keyEnabled=@{value=$true}
            monthlyGroupQuotasEnabled=@{value=$true};jwtTiering=@{value=$tiering}
            tierCatalog=@{value=@($catalog | ForEach-Object {
                @{name=$_.name;callsPerMinute=$_.callsPerMinute;tokensPerMinute=$_.tokensPerMinute
                    monthlyCallQuota=$_.monthlyCallQuota;monthlyGroupTokenQuota=$_.monthlyGroupTokenQuota}
            })}
        }}
        $expected = Get-ApimTierExpectedPolicies $fixture4.paths.catalog $callerPath $BicepExecutable
        Assert-Headcount ($expected.sourceFindings.Count -eq 0) 'Real Bicep fixture projection must be consistent.'
        $script:headcountPolicyFixture = @{versions=@{};writes=[Collections.Generic.List[object]]::new();attempts=0;failWriteNumber=0;drift=$false}
        $items = @(
            foreach ($tier in @($expected.nativePolicies | Where-Object { $_.name -cmatch '^byok-group-' })) {
                @{kind='Product';name=$tier.name;xml=$tier.policy}
            }
            @{kind='Caller';name='byok-apply-caller-limits';xml=$expected.callerPolicy}
        )
        foreach ($item in $items) {
            $target = New-ApimGroupQuotaResponseTarget $service $item.kind $item.name
            $properties = @{format='xml';value=$item.xml}
            if ($item.kind -ceq 'Caller') { $properties.description='Preserved fragment description';$properties.provisioningState='Succeeded' }
            $script:headcountPolicyFixture.versions[$target.resourceId] = @{
                status=200;etag='"before"';body=@{id=$target.resourceId;properties=$properties}
            }
        }
        Set-Item Function:\Invoke-ApimTierConsistencyAudit -Value {
            param($Context,$Expected)
            $drift = $script:headcountPolicyFixture.drift -or $Expected.sourceFindings.Count -gt 0
            @{
                kind='apim-tier-consistency';status=$(if ($drift) { 'Drift' } else { 'Consistent' })
                findings=$(if ($drift) { @(@{field='fixture-drift'}) } else { @() })
                summary=@{catalogNativeTiers=$Expected.catalog.Count;catalogJwtTiers=$Expected.caller.tierCatalog.Count;driftCount=$(if ($drift) { 1 } else { 0 })}
            }
        }
        Set-Item Function:\Read-ManualPolicyVersion -Value {
            param($Context,$Resource,[switch]$EncodedXml)
            if (-not $EncodedXml -or $Resource -cnotin @('Policy','Fragment') -or
                -not $script:headcountPolicyFixture.versions.ContainsKey($Context.target.resourceId)) {
                throw 'Policy inspection escaped the encoded existing-resource scope.'
            }
            Copy-HeadcountValue $script:headcountPolicyFixture.versions[$Context.target.resourceId]
        }
        Set-Item Function:\Write-ManualPolicyVersion -Value {
            param($Context,$Resource,$RequestPath,$RequestSha256,$ExpectedETag,$ReceiptPath,[switch]$VerifyReadback)
            $state = $script:headcountPolicyFixture
            $state.attempts++
            $current = $state.versions[$Context.target.resourceId]
            if (-not $VerifyReadback -or $Resource -cnotin @('Policy','Fragment') -or $Context.target.kind -cnotin @('Product','Caller') -or
                $ExpectedETag -cne $current.etag -or (Get-FileHash -LiteralPath $RequestPath -Algorithm SHA256).Hash -cne $RequestSha256) {
                throw 'Conditional policy request escaped the reviewed scope or ETag.'
            }
            Save-ManualPolicyJson ($ReceiptPath + '.attempt.json') @{expectedETag=$ExpectedETag;requestSha256=$RequestSha256}
            if ($state.failWriteNumber -eq $state.attempts) { throw 'ARM PUT failed with HTTP 403; no write retried.' }
            $request = Read-ApimTierJson $RequestPath
            $current.body.properties = $request.properties
            if ($Resource -ceq 'Fragment') { $current.body.properties.provisioningState='Succeeded' }
            $current.etag = '"after-' + $state.attempts + '"'
            $state.writes.Add(@{target=$Context.target;request=$request})
            Save-ManualPolicyJson $ReceiptPath $current
            Copy-HeadcountValue $current
        }
        $inputs4 = Get-HeadcountFixtureInputs $fixture4
        $snapshot4 = Get-ApimHeadcountSnapshot $fixture4.context $inputs4
        $package4 = Join-Path $fixture4.path 'policy-package'
        $planned = New-ApimHeadcountPackage $inputs4 $snapshot4 $fixture4.context.target $package4 ExistingPolicies $callerPath $arm $BicepExecutable
        $review4 = Read-ApimTierJson $planned.reviewPath
        Assert-Headcount ($review4.policies.Count -eq 2 -and $review4.policies[0].target.kind -ceq 'Product' -and
            $review4.policies[0].target.name -ceq 'byok-group-one-std' -and $review4.policies[1].target.kind -ceq 'Caller') 'Only the changed product and matching caller fragment may be written.'
        $productId = $review4.policies[0].target.resourceId
        $script:headcountPolicyFixture.versions[$productId].etag = '"race"'
        Assert-HeadcountFails { Invoke-ApimHeadcountPackage $package4 $planned.reviewSha256 $fixture4.context $arm -ConfirmExclusiveSourceChangeWindow -ApproveDecreases -BicepExecutable $BicepExecutable } 'live policy resource changed'
        Assert-Headcount ($script:headcountPolicyFixture.attempts -eq 0 -and
            (Read-ApimTierJson $fixture4.paths.catalog Array)[1].monthlyGroupTokenQuota -eq 90000000) 'An ETag race changed source or attempted an ARM write.'
        $script:headcountPolicyFixture.versions[$productId].etag = '"before"'
        $script:headcountPolicyFixture.drift = $true
        Assert-HeadcountFails { Invoke-ApimHeadcountPackage $package4 $planned.reviewSha256 $fixture4.context $arm -ConfirmExclusiveSourceChangeWindow -ApproveDecreases -BicepExecutable $BicepExecutable } 'Live source drift'
        Assert-Headcount ($script:headcountPolicyFixture.attempts -eq 0) 'Whole-surface preflight drift attempted a policy write.'
        $script:headcountPolicyFixture.drift = $false
        $done4 = Invoke-ApimHeadcountPackage $package4 $planned.reviewSha256 $fixture4.context $arm -ConfirmExclusiveSourceChangeWindow -ApproveDecreases -BicepExecutable $BicepExecutable
        Assert-Headcount ($done4.status -ceq 'SourcesAndExistingPoliciesVerified' -and $done4.policies.Count -eq 2 -and
            $done4.consistency.driftCount -eq 0 -and $script:headcountPolicyFixture.writes.Count -eq 2 -and $fixture4.state.Writes -eq 0) 'Real-rendered native/JWT sync failed or escaped its bounded writes.'
        $callerId = $review4.policies[1].target.resourceId
        Assert-Headcount ($script:headcountPolicyFixture.versions[$callerId].body.properties.description -ceq 'Preserved fragment description') 'Fragment description was not preserved.'
        $source4 = Read-ApimTierJson $fixture4.paths.catalog Array
        Assert-Headcount ($source4[1].monthlyGroupTokenQuota -eq 45000000 -and $source4[2].monthlyGroupTokenQuota -eq 90000000) 'The empty group was changed by a native/JWT sync.'
        Write-Output 'PASS: real Bicep native/JWT rendering, complete amount-only proof, bounded existing-resource updates, exact ETag preflight, description preservation and final consistency.'

        $inputs4 = Get-HeadcountFixtureInputs $fixture4
        $noopPath = Join-Path $fixture4.path 'noop-package'
        $noop = New-ApimHeadcountPackage $inputs4 (Get-ApimHeadcountSnapshot $fixture4.context $inputs4) $fixture4.context.target $noopPath ExistingPolicies $review4.callerParameters.path $arm $BicepExecutable
        $noopReview = Read-ApimTierJson $noop.reviewPath
        Assert-Headcount ($noopReview.policies.Count -eq 0 -and $noop.summary.changedGroups -eq 0 -and
            @($noopReview.sourceUpdates | Where-Object changed -EQ $true).Count -eq 0) 'An unchanged manual sync must not rewrite policies or source.'
        $noopDone = Invoke-ApimHeadcountPackage $noopPath $noop.reviewSha256 $fixture4.context $arm -ConfirmExclusiveSourceChangeWindow -BicepExecutable $BicepExecutable
        Assert-Headcount ($noopDone.policies.Count -eq 0 -and $noopDone.consistency.driftCount -eq 0 -and
            $script:headcountPolicyFixture.attempts -eq 2) 'Applying an unchanged manual sync must finish without policy writes.'
        Write-Output 'PASS: an unchanged subsequent manual sync is a no-op, with zero policy/source changes.'

        Set-HeadcountFixtureMembers $fixture4 0 10
        $failurePath = Join-Path $fixture4.path 'partial-package'
        $failureInputs = Get-HeadcountFixtureInputs $fixture4
        $failure = New-ApimHeadcountPackage $failureInputs (Get-ApimHeadcountSnapshot $fixture4.context $failureInputs) $fixture4.context.target $failurePath ExistingPolicies $review4.callerParameters.path $arm $BicepExecutable
        $script:headcountPolicyFixture.failWriteNumber = $script:headcountPolicyFixture.attempts + 2
        Assert-HeadcountFails { Invoke-ApimHeadcountPackage $failurePath $failure.reviewSha256 $fixture4.context $arm -ConfirmExclusiveSourceChangeWindow -BicepExecutable $BicepExecutable } 'HTTP 403'
        Assert-Headcount ($script:headcountPolicyFixture.attempts -eq 4 -and $script:headcountPolicyFixture.writes.Count -eq 3 -and
            -not (Test-Path -LiteralPath (Join-Path $failurePath 'apply\completion.json')) -and
            (Test-Path -LiteralPath (Join-Path $failurePath 'apply\attempt.json'))) 'A partial provider failure was retried, hidden or reported as complete.'
        Assert-HeadcountFails { Invoke-ApimHeadcountPackage $failurePath $failure.reviewSha256 $fixture4.context $arm -ConfirmExclusiveSourceChangeWindow -BicepExecutable $BicepExecutable } 'changed|attempt'
        Assert-Headcount ($script:headcountPolicyFixture.attempts -eq 4) 'A partial approved package was replayed.'
        Write-Output 'PASS: partial native/JWT provider failures preserve source backups/attempts, stop explicitly, never retry and never publish success.'

        $legacySyncFixture=New-HeadcountFixture -First 2 -Second 3 -Legacy
        $fixtures.Add($legacySyncFixture)
        $legacyCatalog=Read-ApimTierJson $legacySyncFixture.paths.catalog Array
        $legacyMapped=@($legacyCatalog | Where-Object name -CNE 'byok-agentic')
        $legacyMappings=@($legacyMapped | ForEach-Object { @{claimValue=$_.displayName.Replace(' ','.');tier=$_.name} })
        $legacyCallerPath=Join-Path $legacySyncFixture.path 'caller.parameters.json'
        Save-ManualPolicyJson $legacyCallerPath @{parameters=@{
            apimName=@{value=$service.apimName};resourcePrefix=@{value=''};keyEnabled=@{value=$true}
            monthlyGroupQuotasEnabled=@{value=$true}
            jwtTiering=@{value=@{entra=@{enabled=$true;mappings=$legacyMappings};okta=@{enabled=$true;claimName='byok_tier';mappings=$legacyMappings}}}
            tierCatalog=@{value=@($legacyMapped | ForEach-Object {
                @{name=$_.name;callsPerMinute=$_.callsPerMinute;tokensPerMinute=$_.tokensPerMinute
                    monthlyCallQuota=$_.monthlyCallQuota;monthlyGroupTokenQuota=$_.monthlyGroupTokenQuota}
            })}
        }}
        $legacyExpected=Get-ApimTierExpectedPolicies $legacySyncFixture.paths.catalog $legacyCallerPath $BicepExecutable
        $script:headcountPolicyFixture=@{versions=@{};writes=[Collections.Generic.List[object]]::new();attempts=0;failWriteNumber=0;drift=$false}
        $legacyItems=@(
            foreach ($tier in @($legacyExpected.nativePolicies | Where-Object name -CIn @('byok-standard','byok-power'))) {
                @{kind='Product';name=$tier.name;xml=$tier.policy}
            }
            @{kind='Caller';name='byok-apply-caller-limits';xml=$legacyExpected.callerPolicy}
        )
        foreach ($item in $legacyItems) {
            $target=New-ApimGroupQuotaResponseTarget $service $item.kind $item.name
            $properties=@{format='xml';value=$item.xml}
            if ($item.kind -ceq 'Caller') { $properties.description='Preserved legacy caller description';$properties.provisioningState='Succeeded' }
            $script:headcountPolicyFixture.versions[$target.resourceId]=@{status=200;etag='"before"';body=@{id=$target.resourceId;properties=$properties}}
        }
        $legacySyncInputs=Get-HeadcountFixtureInputs $legacySyncFixture
        $legacyPlan=New-ApimHeadcountPackage $legacySyncInputs (Get-ApimHeadcountSnapshot $legacySyncFixture.context $legacySyncInputs) $legacySyncFixture.context.target (Join-Path $legacySyncFixture.path 'legacy-sync') ExistingPolicies $legacyCallerPath $arm $BicepExecutable
        $legacyReview=Read-ApimTierJson $legacyPlan.reviewPath
        Assert-Headcount ($legacyReview.policies.Count -eq 2 -and $legacyReview.policies[0].target.name -ceq 'byok-power' -and
            $legacyReview.policies[1].monthlyCount -eq 2) 'A legacy manual sync must include only the changed legacy product and its complete shared caller projection.'
        $legacyDone=Invoke-ApimHeadcountPackage (Split-Path $legacyPlan.reviewPath) $legacyPlan.reviewSha256 $legacySyncFixture.context $arm -ConfirmExclusiveSourceChangeWindow -BicepExecutable $BicepExecutable
        Assert-Headcount ($legacyDone.status -ceq 'SourcesAndExistingPoliciesVerified' -and $legacyDone.consistency.driftCount -eq 0 -and
            $script:headcountPolicyFixture.writes.Count -eq 2 -and
            (Read-ApimTierJson $legacySyncFixture.paths.catalog Array)[1].monthlyGroupTokenQuota -eq 18000000 -and
            (Read-ApimTierJson $legacySyncFixture.paths.catalog Array)[2].monthlyGroupTokenQuota -eq 27000000 -and
            $legacySyncFixture.state.Writes -eq 0) 'A reviewed legacy manual sync must preserve Standard while updating only Power/native-JWT amounts without directory writes.'
        Write-Output 'PASS: capped legacy pools participate in the real-rendered guarded manual sync without bootstrapping uncapped pools, changing other tiers or admitting Agentic JWTs.'
    } finally {
        foreach ($name in $savedFunctions.Keys) { Set-Item "Function:\$name" -Value $savedFunctions[$name] }
        Remove-Variable headcountPolicyFixture -Scope Script -ErrorAction SilentlyContinue
    }

    foreach ($file in @('apim-group-headcount.ps1','sync-apim-group-headcount.ps1','entra-group-tiers.ps1')) {
        $tokens=$null;$errors=$null
        $null=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "..\$file"),[ref]$tokens,[ref]$errors)
        Assert-Headcount ($errors.Count -eq 0) "PowerShell parse failed: $file"
    }
    Write-Output 'PASS: headcount sizing and shared directory regression cases complete; no Azure/model/credential requests.'
} finally {
    foreach ($fixture in $fixtures) { $fixture.context.client.Dispose() }
    Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction Stop
}
