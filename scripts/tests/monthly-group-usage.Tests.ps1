#requires -Version 7.4
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\apim-group-usage.ps1')
function Assert-Usage([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message}}
function Assert-UsageFailure([scriptblock]$Action,[string]$Pattern){
    $message=$null
    try{& $Action}catch{$message=$_.Exception.Message}
    if(-not $message -or $message -notmatch $Pattern){throw "Expected '$Pattern'; actual failure: $message"}
}
function Copy-UsageValue($Value){ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 100) -AsHashtable -Depth 100}
function New-UsageRow([string]$Tier,[string]$Model,[string]$Metric,$Tokens){
    return ,@($Tier,$Model,$Metric,$Tokens,0,1,'2026-10-02T00:00:00Z','2026-10-24T00:00:00Z')
}
function New-UsageResult([object[]]$Rows){
    $names=@('Tier','Model','Metric','Tokens','InvalidValues','MetricRows','FirstSeenUtc','LastSeenUtc')
    $types=@('string','string','string','real','long','long','datetime','datetime')
    @{tables=@(@{name='PrimaryResult';columns=@(for($i=0;$i -lt $names.Count;$i++){@{name=$names[$i];type=$types[$i]}});rows=$Rows})}
}
function Get-TestUsageReport([object[]]$Rows){
    $parsed=ConvertFrom-ApimGroupUsageResult (New-UsageResult $Rows) $query
    Get-ApimGroupUsageReport $inputs $query $parsed $target $workspaceId
}

if(-not ('MonthlyGroupUsageFixture.Context' -as [type])){
    [xml]$fragment=Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\policies\fragments\byok-observe-token-tier.xml') -Raw
    $expression=$fragment.fragment.'set-variable'.value
    $code=$expression.Substring(2,$expression.Length-3)
    Add-Type -TypeDefinition (@'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
namespace MonthlyGroupUsageFixture {
    public sealed class Product { public string Id {get;set;} }
    public sealed class Subscription { public string Id {get;set;} }
    public sealed class Context {
        public Dictionary<string,object> Variables = new();
        public Product Product {get;set;}
        public Subscription Subscription {get;set;}
    }
    public static class Resolver {
        public static string Evaluate(Context context) {
__EXPRESSION__
        }
    }
    public sealed class State {
        public string Response;
        public string Body;
        public string Uri;
        public int Status=200;
        public int Requests;
    }
    public sealed class Handler : HttpMessageHandler {
        readonly State state;
        public Handler(State value){state=value;}
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken cancellationToken){
            if(request.Method != HttpMethod.Post || request.RequestUri.AbsolutePath != "/v1/workspaces/11111111-1111-1111-1111-111111111111/query")
                throw new Exception("Unexpected usage-query operation.");
            state.Requests++;
            state.Body=await request.Content.ReadAsStringAsync(cancellationToken);
            state.Uri=request.RequestUri.AbsoluteUri;
            return new HttpResponseMessage((HttpStatusCode)state.Status){Content=new StringContent(state.Response,Encoding.UTF8,"application/json")};
        }
    }
}
'@.Replace('__EXPRESSION__',$code))
}

$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$directory=Join-Path $root ('.tools\group-usage-tests\'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $directory
$owned=[Collections.Generic.List[string]]::new()
$originalEnvironment=[Environment]::GetEnvironmentVariable('BYOK_GROUP_USAGE_BASELINES','Process')
try{
    $catalogPath=Join-Path $root 'infra\apim-tier-catalog.example.json'
    $pricingPath=Join-Path $root 'infra\apim-monthly-token-sizing.example.json'
    $inputs=Read-ApimGroupUsageInputs $catalogPath $pricingPath
    $target=New-ManualPolicyServiceTarget AzureUSGovernment ([guid]'11111111-1111-1111-1111-111111111111') rg-fixture apim-fixture
    $workspaceId=[guid]'11111111-1111-1111-1111-111111111111'
    $insightsId='/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-fixture/providers/microsoft.insights/components/appi-fixture'
    $query=New-ApimGroupUsageQuery $inputs '2026-10' '2026-10-25T12:00:00Z' $insightsId 'apim-fixture'
    Assert-Usage ($inputs.groups.Count -eq 6 -and $query.query.Contains('sum(Sum)') -and
        -not $query.query.Contains('sum(ItemCount)') -and -not $query.query.Contains('__BYOK_')) 'The synthetic catalog and precision-preserving scoped metric query must render.'

    foreach($mode in @('legacy','native','entraJwt','oktaJwt')){
        $context=[MonthlyGroupUsageFixture.Context]::new()
        $context.Product=[MonthlyGroupUsageFixture.Product]@{Id='byok-group-one-std'}
        $context.Subscription=[MonthlyGroupUsageFixture.Subscription]@{Id='synthetic-subscription'}
        if($mode -cne 'legacy'){
            $context.Variables['byokCallerAccountingMode']=$(if($mode -ceq 'native'){'native'}else{'jwt'})
            $context.Variables['callerAuthMethod']=$(if($mode -ceq 'native'){'subscriptionKey'}else{$mode})
            $context.Variables['byokCallerAuthenticated']=$true
            $context.Variables['byokJwtValidated']=$true
            $context.Variables['byokCallerTier']='byok-group-one-std'
        }
        $before=$context.Variables.Count
        Assert-Usage ([MonthlyGroupUsageFixture.Resolver]::Evaluate($context) -ceq 'byok-group-one-std' -and
            $context.Variables.Count -eq $before) "Trusted $mode attribution must select the same canonical pool without changing auth/accounting state."
        if($mode -cin @('entraJwt','oktaJwt')){
            foreach($bad in @('__flat__','__invalid__','BYOK-GROUP-ONE-STD','', $true)){
                $context.Variables['byokCallerTier']=$bad
                Assert-Usage ([MonthlyGroupUsageFixture.Resolver]::Evaluate($context) -ceq '__unattributed__') 'Unrecognized/flat labels must not borrow the native product.'
            }
            $context.Variables['byokCallerTier']='byok-group-one-std'
            foreach($flag in @('byokCallerAuthenticated','byokJwtValidated')){
                $context.Variables[$flag]=$false
                Assert-Usage ([MonthlyGroupUsageFixture.Resolver]::Evaluate($context) -ceq '__unattributed__') 'Unvalidated JWT context must not receive a group label.'
                $context.Variables[$flag]=$true
            }
        }
    }
    $context=[MonthlyGroupUsageFixture.Context]::new()
    $context.Product=[MonthlyGroupUsageFixture.Product]@{Id='byok-group-one-std'}
    Assert-Usage ([MonthlyGroupUsageFixture.Resolver]::Evaluate($context) -ceq '__unattributed__') 'Open admission products without a subscription must not become native group usage.'
    $context.Subscription=[MonthlyGroupUsageFixture.Subscription]@{Id='api-scoped'}
    $context.Product=$null
    Assert-Usage ([MonthlyGroupUsageFixture.Resolver]::Evaluate($context) -ceq '__unattributed__') 'Service/API-scoped subscriptions do not imply a named pool.'
    Write-Output 'PASS: native/Entra/Okta share trusted canonical labels; flat, invalid and unscoped traffic stays unattributed.'

    $renderPath=Join-Path $directory 'consumers.json';$owned.Add($renderPath)
    & $BicepExecutable build-params (Join-Path $PSScriptRoot 'group-usage-render.bicepparam') --outfile $renderPath
    if($LASTEXITCODE -ne 0){throw 'Telemetry consumer rendering failed.'}
    $rendered=(Read-ApimTierJson $renderPath).parameters
    $resolverRaw=$rendered.resolver.value.Replace('&quot;','"').Replace('&amp;','&')
    $opening='<llm-emit-token-metric namespace="copilot.byok">'
    $dimension='<dimension name="tier" value="@((string)context.Variables["byokUsageTier"])" />'
    $insertion=$resolverRaw+"`n"+$opening+"`n      "+$dimension
    foreach($consumer in $rendered.consumers.value){
        Assert-Usage ($consumer.after.Replace($insertion,$opening) -ceq $consumer.before) "Only the observer and dimension may change in $($consumer.name)."
        $metric=[regex]::Match($consumer.after,'(?s)<llm-emit-token-metric namespace="copilot.byok">(?<body>.*?)</llm-emit-token-metric>')
        Assert-Usage ($metric.Success -and [regex]::Matches($metric.Groups['body'].Value,'<dimension\b').Count -le 5 -and
            [regex]::Matches($metric.Groups['body'].Value,'<dimension name="tier"').Count -eq 1) 'The additive dimension must respect the five-custom-dimension limit without duplicating token emission.'
    }
    $baseline='<policies><inbound><base /><set-variable name="preserved" value="value" /><llm-emit-token-metric namespace="copilot.byok"><dimension name="deployment_name" value="gpt-5.6-sol" /></llm-emit-token-metric></inbound><backend><forward-request /></backend><outbound /><on-error /></policies>'
    $baselinePath=Join-Path $directory 'baselines.json';$owned.Add($baselinePath)
    Save-ManualPolicyJson $baselinePath @{baselines=@(@{apiName='copilot-byok-foundry';policy=$baseline})}
    $env:BYOK_GROUP_USAGE_BASELINES=[IO.Path]::GetRelativePath((Join-Path $root 'scripts'),$baselinePath).Replace('\','/')
    $candidatePath=Join-Path $directory 'candidates.json';$owned.Add($candidatePath)
    & $BicepExecutable build-params (Join-Path $root 'scripts\group-usage-candidates.bicepparam') --outfile $candidatePath
    if($LASTEXITCODE -ne 0){throw 'Encoded telemetry candidate rendering failed.'}
    $candidate=(Read-ApimTierJson $candidatePath).parameters.candidates.value[0].policy
    Assert-ApimGroupUsageUpgrade $baseline $candidate
    Assert-UsageFailure {Assert-ApimGroupUsageBaseline $candidate} 'no existing tier observer'
    Assert-UsageFailure {Assert-ApimGroupUsageUpgrade $baseline $candidate.Replace('name="preserved" value="value"','name="preserved" value="changed"')} 'XML readback differs'
    $full=$baseline.Replace('<dimension name="deployment_name" value="gpt-5.6-sol" />',('<dimension name="a" />'*5))
    Assert-UsageFailure {Assert-ApimGroupUsageBaseline $full} 'room for the tier dimension'
    Write-Output 'PASS: six real consumers retain exact behavior; encoded preview round-trips, dimension budgets and unrelated-edit rejection are verified.'

    $overlayPath=Join-Path $directory 'production-telemetry.json';$owned.Add($overlayPath)
    & $BicepExecutable build-params (Join-Path $root 'infra\apim-group-usage.example.gov.bicepparam') --outfile $overlayPath
    if($LASTEXITCODE -ne 0){throw 'Production telemetry overlay compilation failed.'}
    $overlay=(Read-ApimTierJson $overlayPath).parameters
    Assert-Usage ($overlay.Count -eq 1 -and $overlay.groupUsageTelemetryEnabled.value -is [bool] -and
        $overlay.groupUsageTelemetryEnabled.value) 'The approved production overlay must enable only group telemetry, not alter any other deployment input.'
    foreach($scope in @(@{name='main';path='infra\main.bicep';consumers=2},@{name='caller';path='infra\modules\apim-foundry-caller-rollout.bicep';consumers=1})){
        $templatePath=Join-Path $directory ($scope.name+'-telemetry-input.json');$owned.Add($templatePath)
        & $BicepExecutable build (Join-Path $root $scope.path) --outfile $templatePath
        if($LASTEXITCODE -ne 0){throw 'Telemetry input target compilation failed.'}
        $template=Read-ApimTierJson $templatePath
        $bindings=@($template.resources.Values | Where-Object {
            $_.properties.parameters -is [Collections.IDictionary] -and $_.properties.parameters.Contains('groupUsageTelemetryEnabled')
        })
        Assert-Usage ($template.parameters.groupUsageTelemetryEnabled.type -ceq 'bool' -and
            $template.parameters.groupUsageTelemetryEnabled.defaultValue -eq $false -and
            $bindings.Count -eq $scope.consumers) 'Generic defaults must stay off while main and focused rollouts accept the same production override.'
        foreach($binding in $bindings){
            Assert-Usage ($binding.properties.parameters.groupUsageTelemetryEnabled.value -ceq "[parameters('groupUsageTelemetryEnabled')]") 'Every API consumer must preserve the reviewed telemetry input.'
        }
    }
    Write-Output 'PASS: the production overlay preserves telemetry in main/focused API rollouts while generic defaults remain opt-in.'

    $data=@(
        (New-UsageRow 'byok-group-one-std' 'gpt-5.6-sol' 'Prompt Tokens' 3000000),
        (New-UsageRow 'byok-group-one-std' 'gpt-5.6-sol' 'Completion Tokens' 1000000),
        (New-UsageRow 'byok-group-one-pw' 'another-model' 'Prompt Tokens' 1),
        (New-UsageRow 'byok-group-one-pw' 'another-model' 'Completion Tokens' 1)
    )
    $report=Get-TestUsageReport $data
    $standard=@($report.groups | Where-Object tier -CEQ 'byok-group-one-std')[0]
    $power=@($report.groups | Where-Object tier -CEQ 'byok-group-one-pw')[0]
    $expectedPowerUsd = [decimal]::Parse('0.000006',[Globalization.CultureInfo]::InvariantCulture)
    $expectedSummaryUsd = [decimal]::Parse('10.000006',[Globalization.CultureInfo]::InvariantCulture)
    Assert-Usage ($report.status -ceq 'Observed' -and $standard.observedTokens -eq 4000000 -and
        $standard.observedQuotaPercent -eq 100 -and $standard.referenceEquivalentUsd -eq [decimal]10 -and
        $power.referenceEquivalentUsd -eq $expectedPowerUsd -and $power.observedTokens -eq 2 -and
        $report.summary.observedNamedPoolTokens -eq 4000002 -and
        $report.summary.observedNamedPoolReferenceEquivalentUsd -eq $expectedSummaryUsd) 'Use exact synthetic observed input/output and decimal pricing, not an assumed 80/20 mix, rounded cents, actual-model pricing or double-counted totals.'
    $missing=@($report.groups | Where-Object tier -CEQ 'byok-group-two-std')[0]
    Assert-Usage ($report.groups.Count -eq 6 -and $missing.models.Count -eq 0 -and
        $null -eq $missing.observedTokens -and $null -eq $missing.referenceEquivalentUsd -and
        $report.outsideNamedPools.Count -eq 0 -and -not $report.scope.completeMonthlyCoverageProven -and
        -not $report.pricing.actualBilledSpendVerified) 'Missing observations must remain null with no phantom models or financial/completeness claims.'
    $zero=Get-TestUsageReport @((New-UsageRow 'byok-group-one-std' 'model' 'Prompt Tokens' 0),(New-UsageRow 'byok-group-one-std' 'model' 'Completion Tokens' 0))
    $zeroGroup=@($zero.groups | Where-Object tier -CEQ 'byok-group-one-std')[0]
    Assert-Usage ($zeroGroup.status -ceq 'Observed' -and $zeroGroup.observedTokens -eq 0) 'Observed zero is different from no observations.'
    $empty=Get-TestUsageReport @()
    Assert-Usage ($empty.status -ceq 'NoData' -and $empty.outsideNamedPools.Count -eq 0 -and
        @($empty.groups | Where-Object {$null -ne $_.observedTokens}).Count -eq 0) 'An empty successful query is explicit NoData, never zero usage for every group.'
    $partial=Get-TestUsageReport @(,(New-UsageRow 'byok-group-one-std' 'model' 'Prompt Tokens' 12))
    $partialGroup=@($partial.groups | Where-Object tier -CEQ 'byok-group-one-std')[0]
    Assert-Usage ($partial.status -ceq 'Incomplete' -and $partialGroup.observedTokens -eq 12 -and
        $null -eq $partialGroup.referenceEquivalentUsd -and $null -eq $partialGroup.observedOutputTokens) 'Missing output does not silently become zero cost.'
    $otherRows=@(
        (New-UsageRow '' 'model' 'Prompt Tokens' 10),
        (New-UsageRow 'byok-agentic' 'model' 'Prompt Tokens' 20),
        (New-UsageRow 'byok-group-unknown-pw' 'model' 'Prompt Tokens' 30)
    )
    $mixed=Get-TestUsageReport @($data+$otherRows)
    Assert-Usage ($mixed.status -ceq 'Incomplete' -and $mixed.outsideNamedPools.Count -eq 3 -and
        @($mixed.groups | Where-Object tier -CEQ 'byok-group-one-std')[0].observedTokens -eq 4000000) 'Unattributed, uncapped Agentic and unknown pools stay separate rather than being charged to a current group.'
    $legacyReport=Get-TestUsageReport @(
        (New-UsageRow 'byok-standard' 'model' 'Prompt Tokens' 1000000),
        (New-UsageRow 'byok-standard' 'model' 'Completion Tokens' 500000),
        (New-UsageRow 'byok-power' 'model' 'Prompt Tokens' 0),
        (New-UsageRow 'byok-power' 'model' 'Completion Tokens' 0)
    )
    $legacyStandard=@($legacyReport.groups | Where-Object tier -CEQ 'byok-standard')[0]
    $legacyPower=@($legacyReport.groups | Where-Object tier -CEQ 'byok-power')[0]
    Assert-Usage ($legacyReport.status -ceq 'Observed' -and $legacyReport.outsideNamedPools.Count -eq 0 -and
        $legacyStandard.monthlyGroupTokenQuota -eq 2000000 -and $legacyStandard.observedQuotaPercent -eq 75 -and
        $legacyPower.monthlyGroupTokenQuota -eq 2000000 -and $legacyPower.observedTokens -eq 0 -and
        @($legacyReport.warnings | Where-Object { $_.Contains('do not retroactively count') }).Count -eq 1 -and
        -not $legacyReport.scope.provesQuotaRemaining) 'Legacy pools must be independently reported while distinguishing pre-activation observations from counter depletion.'
    Write-Output 'PASS: exact group totals, tiny USD equivalents, distinct STD/PW pools, null/zero/partial data and unattributed history are verified.'

    $leap=New-ApimGroupUsageQuery $inputs '2024-02' '2024-03-10T04:00:00-04:00' $insightsId 'role" | take 0 //'
    Assert-Usage ($leap.fromUtc.ToString('o').StartsWith('2024-02-01T00:00:00') -and
        $leap.untilUtc.ToString('o').StartsWith('2024-03-01T00:00:00') -and $leap.query.Contains('role\" | take 0 //')) 'Month boundaries are UTC, leap-safe, end-exclusive, and role values stay JSON/KQL string literals.'
    Assert-UsageFailure {New-ApimGroupUsageQuery $inputs '2026-13' '2026-10-25T00:00:00Z' $insightsId 'role'} 'UTC month'
    Assert-UsageFailure {New-ApimGroupUsageQuery $inputs '2026-11' '2026-10-25T00:00:00Z' $insightsId 'role'} 'no historical'
    Assert-UsageFailure {ConvertTo-ApimUsageUtc '2026-10-25T12:00:00'} 'explicit UTC offset'
    Assert-UsageFailure {New-ApimGroupUsageQuery $inputs '2026-10' ([DateTimeOffset]::UtcNow.AddYears(1)) $insightsId 'role'} 'future as-of'
    foreach($invalid in @(-1,0.5,[double]::NaN,[double]::PositiveInfinity,$true,'123',9007199254740992L)){
        Assert-UsageFailure {Get-ApimUsageCount $invalid} 'counts must'
    }
    foreach($case in @('partial','schema','duplicate','invalid-value','bad-time','bad-metric','bad-count')){
        $result=Copy-UsageValue (New-UsageResult $data)
        switch($case){
            partial {$result.error=@{code='PartialError';message='synthetic-never-report'}}
            schema {$result.tables[0].columns[0].name='Wrong'}
            duplicate {$result.tables[0].rows=@($result.tables[0].rows)+@($result.tables[0].rows)}
            invalid-value {$result.tables[0].rows[0][4]=1}
            bad-time {$result.tables[0].rows[0][7]='2026-10-25T12:00:00Z'}
            bad-metric {$result.tables[0].rows[0][2]='Total Tokens'}
            bad-count {$result.tables[0].rows[0][5]=0}
        }
        Assert-UsageFailure {ConvertFrom-ApimGroupUsageResult $result $query} 'schema|duplicate|Telemetry|timestamps|invalid|counts must'
    }
    Write-Output 'PASS: UTC/leap/end-exclusive windows, scope escaping, exact numeric precision and invalid/partial result rejection are verified.'

    foreach($status in @(200,206,302,403,429,500)){
        $state=[MonthlyGroupUsageFixture.State]::new()
        $state.Response=ConvertTo-Json -InputObject (New-UsageResult $data) -Depth 30 -Compress
        $state.Status=$status
        $client=[Net.Http.HttpClient]::new([MonthlyGroupUsageFixture.Handler]::new($state))
        $context=@{target=$target;queryEndpoint='https://api.loganalytics.us';client=$client}
        try{
            if($status -eq 200){
                $response=Invoke-ApimGroupUsageQuery $context $workspaceId $query
                Assert-Usage ((ConvertFrom-ApimGroupUsageResult $response $query).Count -eq 4 -and
                    $state.Uri.StartsWith('https://api.loganalytics.us/') -and
                    ($state.Body | ConvertFrom-Json).query -ceq $query.query) 'The real transport must send exactly the scoped read-only Log Analytics query.'
                $state.Response='synthetic-never-report: invalid JSON'
                Assert-UsageFailure {Invoke-ApimGroupUsageQuery $context $workspaceId $query} 'malformed JSON; raw response suppressed'
                $state.Requests=0
                $context.queryEndpoint='https://api.loganalytics.io'
                Assert-UsageFailure {Invoke-ApimGroupUsageQuery $context $workspaceId $query} 'exact cloud endpoint'
                Assert-Usage ($state.Requests -eq 0) 'Wrong-cloud requests must not be sent.'
            }else{
                Assert-UsageFailure {Invoke-ApimGroupUsageQuery $context $workspaceId $query} "HTTP $status; response suppressed"
                Assert-Usage ($state.Requests -eq 1) 'Query failures must not retry silently.'
            }
        }finally{$client.Dispose()}
    }
    $csvColumns=@('groupName','tier','status','monthlyGroupTokenQuota','observedInputTokens','observedOutputTokens','observedTokens','observedQuotaPercent','referenceEquivalentUsd')
    foreach($fixture in @(@{name='observed';report=$report},@{name='partial';report=$partial},@{name='empty';report=$empty},@{name='zero';report=$zero})){
        $item=$fixture.report
        $path=Join-Path $directory ($fixture.name+'.json');$owned.Add($path)
        $csvPath=[IO.Path]::ChangeExtension($path,'.csv');$owned.Add($csvPath)
        $completion=Save-ApimGroupUsageReport $item $path $csvPath
        Assert-Usage ($completion.exitCode -eq $(if($item.status -ceq 'Observed'){0}else{2})) 'Report exit codes must distinguish observations from incomplete/no data.'
        $csv=@(Import-Csv -LiteralPath $csvPath)
        Assert-Usage ($csv.Count -eq 6 -and ($csv[0].PSObject.Properties.Name -join ',') -ceq ($csvColumns -join ',')) 'CSV must retain all six example pools and the exact summary columns.'
        for($index=0;$index -lt $csv.Count;$index++){
            foreach($column in $csvColumns){
                Assert-Usage ($csv[$index].$column -ceq [string]$item.groups[$index][$column]) "CSV must preserve $column for every group, including decimal precision and distinct null/zero/partial observations."
            }
        }
        Assert-UsageFailure {Save-ApimGroupUsageReport $item $path} 'already exists'
        $csvHash=(Get-FileHash -LiteralPath $csvPath -Algorithm SHA256).Hash
        $duplicatePath=Join-Path $directory ($fixture.name+'-duplicate.json');$owned.Add($duplicatePath)
        Assert-UsageFailure {Save-ApimGroupUsageReport $item $duplicatePath $csvPath} 'already exists'
        Assert-Usage ((Get-FileHash -LiteralPath $csvPath -Algorithm SHA256).Hash -ceq $csvHash) 'Existing CSV output must never be overwritten.'
    }
    $catalog=Copy-UsageValue $inputs.catalog
    $catalog[3].monthlyGroupTokenQuota=8000000
    $customCatalog=Join-Path $directory 'catalog.json';$owned.Add($customCatalog)
    Save-ManualPolicyJson $customCatalog $catalog
    $customInputs=Read-ApimGroupUsageInputs $customCatalog $pricingPath
    $customRows=ConvertFrom-ApimGroupUsageResult (New-UsageResult $data) $query
    $customReport=Get-ApimGroupUsageReport $customInputs $query $customRows $target $workspaceId
    Assert-Usage (@($customReport.groups | Where-Object tier -CEQ 'byok-group-one-std')[0].observedQuotaPercent -eq 50 -and
        @($customReport.groups | Where-Object tier -CEQ 'byok-group-one-pw')[0].monthlyGroupTokenQuota -eq 4000000) 'Reporting follows independent synthetic source quotas, not a hardcoded allowance.'
    Add-Content -LiteralPath $customCatalog -Value ' '
    Assert-UsageFailure {Get-ApimGroupUsageReport $customInputs $query $customRows $target $workspaceId} 'source changed'
    $incompletePath=Join-Path $directory 'invalid-report.json'
    Assert-UsageFailure {Save-ApimGroupUsageReport @{kind='apim-monthly-group-usage';status='Observed'} $incompletePath} 'incomplete usage-report'
    foreach($file in @('report-apim-group-usage.ps1','prepare-apim-group-telemetry.ps1')){
        $text=Get-Content -LiteralPath (Join-Path $root ('scripts\'+$file)) -Raw
        Assert-Usage ($text -cnotmatch 'Write-ManualPolicyVersion|--method (put|delete)|listSecrets|deployment group create|regenerate-key') 'Reporting and preparation must expose no apply, key or model path.'
    }
    Write-Output 'PASS: POST-query-only transport, explicit errors, immutable JSON/CSV, exact CSV values, completion codes, independent quotas and source-change guards are verified.'
}finally{
    [Environment]::SetEnvironmentVariable('BYOK_GROUP_USAGE_BASELINES',$originalEnvironment,'Process')
    foreach($path in $owned){if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Force}}
    Remove-Item -LiteralPath $directory -Force
}
