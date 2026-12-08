#requires -Version 7.6

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'apim-group-notification-job.ps1')

if(-not ('InlineNotificationFixture.State' -as [type])){
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
namespace InlineNotificationFixture {
    public sealed class State {
        public string Mode="Observed";
        public int QueryStatus=200;
        public int MailStatus=202;
        public string MailFailure;
        public int QueryRequests;
        public int MailRequests;
        public List<string> Uris=new();
        public List<string> Bodies=new();
        public List<string> Authorization=new();
    }
    public sealed class Handler : HttpMessageHandler {
        readonly State state;
        public Handler(State value){state=value;}
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken cancellationToken){
            if(request.Method != HttpMethod.Post) throw new InvalidOperationException("Unexpected non-POST fixture request.");
            string body=await request.Content.ReadAsStringAsync(cancellationToken);
            state.Uris.Add(request.RequestUri.AbsoluteUri);
            state.Bodies.Add(body);
            state.Authorization.Add(request.Headers.Authorization?.ToString());
            if(request.RequestUri.Host=="api.loganalytics.us"){
                state.QueryRequests++;
                if(state.Mode=="QueryTransport") throw new HttpRequestException("Synthetic query transport interruption.");
                if(state.Mode=="QueryTimeout") throw new TaskCanceledException("Synthetic query timeout.");
                if(state.Mode=="QueryFailure") return Reply(403,"{}");
                if(state.Mode=="QueryFailureAfterFirst" && state.QueryRequests > 1) return Reply(503,"{}");
                if(state.QueryStatus!=200) return Reply(state.QueryStatus,"{}");
                if(state.Mode=="Malformed") return Reply(200,"not-json");
                if(state.Mode=="BadSchema") return Reply(200,"{\"tables\":[]}");
                using var document=JsonDocument.Parse(body);
                string query=document.RootElement.GetProperty("query").GetString();
                var from=DateTimeOffset.Parse(Regex.Match(query,@"let FromUtc = datetime\(([^)]+)\)").Groups[1].Value);
                var until=DateTimeOffset.Parse(Regex.Match(query,@"let UntilUtc = datetime\(([^)]+)\)").Groups[1].Value);
                var rows=new List<object[]>();
                if(state.Mode!="NoData"){
                    double tokens=state.Mode=="Zero"?0:10;
                    long invalid=state.Mode=="InvalidValues"?1:0;
                    rows.Add(new object[]{"byok-group-observed","synthetic","Prompt Tokens",tokens,invalid,1,from.AddMinutes(1).ToString("o"),until.AddSeconds(-1).ToString("o")});
                    if(state.Mode!="Partial") rows.Add(new object[]{"byok-group-observed","synthetic","Completion Tokens",tokens,0,1,from.AddMinutes(1).ToString("o"),until.AddSeconds(-1).ToString("o")});
                    if(state.Mode=="Duplicate") rows.Add(rows[0]);
                }
                string[] names={"Tier","Model","Metric","Tokens","InvalidValues","MetricRows","FirstSeenUtc","LastSeenUtc"};
                string[] types={"string","string","string","real","long","long","datetime","datetime"};
                var columns=new List<object>();
                for(int i=0;i<names.Length;i++) columns.Add(new{name=names[i],type=types[i]});
                return Reply(200,JsonSerializer.Serialize(new{tables=new[]{new{columns,rows}}}));
            }
            if(request.RequestUri.Host!="graph.microsoft.us" && request.RequestUri.Host!="dod-graph.microsoft.us" && request.RequestUri.Host!="graph.microsoft.com")
                throw new InvalidOperationException("Unexpected fixture origin.");
            if(!request.RequestUri.AbsolutePath.EndsWith("/sendMail")) throw new InvalidOperationException("Unexpected mail operation.");
            state.MailRequests++;
            if(state.MailFailure=="Transport") throw new HttpRequestException("Synthetic lost submission response.");
            if(state.MailFailure=="Timeout") throw new TaskCanceledException("Synthetic timeout.");
            return Reply(state.MailStatus,"{}");
        }
        static HttpResponseMessage Reply(int status,string body){
            var response=new HttpResponseMessage((HttpStatusCode)status){Content=new StringContent(body,Encoding.UTF8,"application/json")};
            response.Headers.Location=new Uri("https://unapproved.example.invalid/status");
            return response;
        }
    }
}
'@
}

function Copy-ApimNotificationFixtureValue {
    param($Value)
    ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 100)))
}

function New-ApimNotificationJobFixture {
    param([string]$Mode='Observed',[int]$QueryStatus=200,[int]$MailStatus=202,[switch]$MailEnabled)
    $catalog=@(
        @{name='byok-group-observed';displayName='<script>unsafe</script>';monthlyGroupTokenQuota=100},
        @{name='byok-group-no-data';displayName='Missing';monthlyGroupTokenQuota=100},
        @{name='byok-group-other';displayName='Other';monthlyGroupTokenQuota=100}
    )
    $pricing=@{schemaVersion=1;referenceId='synthetic';quote=@{
        currency='USD';unitOfMeasure='1M';customerEaPricesVerified=$false;modelDeployment='synthetic';contextBand='synthetic'
        armRegionName='usgovsynthetic';skuFamily='Standard';source='synthetic';effectiveStartDateUtc='2000-01-01T00:00:00Z'
        meters=@{uncachedInput=@{usdPerMillion='1'};output=@{usdPerMillion='1'}}
    }}
    $catalogBytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $catalog -Depth 30))
    $pricingBytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $pricing -Depth 30))
    $config=ConvertFrom-ApimNotificationJson ([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'fixtures\group-notification-config.synthetic.json')))
    $config.catalog.sha256=Get-ManualPolicySha256 $catalogBytes
    $config.pricing.sha256=Get-ManualPolicySha256 $pricingBytes
    $config.mail.enabled=$MailEnabled.IsPresent
    $config.mail.inlineContentApproved=$MailEnabled.IsPresent
    $config.mail.audienceApproved=$MailEnabled.IsPresent
    $configurationBytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $config -Depth 30))
    $inputs=@{
        schemaVersion=1;cloudName='AzureUSGovernment';subscriptionId=$config.subscriptionId;clientId='33333333-3333-3333-3333-333333333333'
        scopeAlias=$config.scopeAlias;configurationSha256=(Get-ManualPolicySha256 $configurationBytes)
        jobResourceId='/subscriptions/'+$config.subscriptionId+'/resourceGroups/synthetic/providers/Microsoft.App/jobs/synthetic-report-job'
        imageDigest=('sha256:'+('a'*64));executionName='synthetic-report-job-execution';firstBusinessDate='2026-01-01'
        jobEnabled=$true;mailEnabled=$MailEnabled.IsPresent;ingestionLagMinutes=30;completionDeadlineMinutes=60
    }
    $state=[InlineNotificationFixture.State]::new();$state.Mode=$Mode;$state.QueryStatus=$QueryStatus;$state.MailStatus=$MailStatus
    $client=[Net.Http.HttpClient]::new([InlineNotificationFixture.Handler]::new($state))
    $events=[Collections.ArrayList]::new()
    $clock=@{now=[DateTimeOffset]'2026-10-30T12:05:00Z';afterQuery=$false;afterGraphToken=$false}
    $resources=[Collections.ArrayList]::new()
    $getTime={
        if($clock.afterQuery -and $state.QueryRequests){return $clock.now.AddMinutes(60)}
        $clock.now
    }.GetNewClosure()
    $token={
        param($resource,$subscription)
        $null=$resources.Add($resource)
        if($resource -cne 'https://api.loganalytics.us' -and $clock.afterGraphToken){$clock.now=$clock.now.AddMinutes(60)}
        @{accessToken=$(if($resource -ceq 'https://api.loganalytics.us'){'synthetic-query-token'}else{'synthetic-mail-token'});expiresUtc=[DateTimeOffset]::UtcNow.AddHours(1)}
    }.GetNewClosure()
    $sink={param($event)$null=$events.Add($event)}.GetNewClosure()
    $context=New-ApimNotificationJobContext $inputs $configurationBytes $catalogBytes $pricingBytes $client $token $getTime $sink
    @{
        context=$context;inputs=$inputs;configuration=$config;configurationBytes=$configurationBytes;catalogBytes=$catalogBytes;pricingBytes=$pricingBytes
        state=$state;client=$client;events=$events;clock=$clock;tokenResources=$resources
    }
}
