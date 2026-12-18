#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][guid]$WorkspaceId,
    [Parameter(Mandatory)][switch]$ApproveSyntheticQuery,
    [switch]$VerifyJobLogMetadata,
    [string]$LocalToolsScript=(Join-Path $PSScriptRoot 'Use-LocalTools.ps1')
)

$ErrorActionPreference='Stop'
if(-not $ApproveSyntheticQuery -or $SubscriptionId -eq [guid]::Empty -or $WorkspaceId -eq [guid]::Empty){throw 'Explicit approval and the exact reviewed query target are required.'}
& $LocalToolsScript
. (Join-Path (Join-Path $PSScriptRoot 'tests') 'notification-health-fixture-helpers.ps1')
. (Join-Path $PSScriptRoot 'apim-group-notification-job.ps1')
$output=az account show --subscription $SubscriptionId.ToString() --output json --only-show-errors 2>&1
if($LASTEXITCODE -ne 0){throw 'Reviewed synthetic-query account context is unavailable; CLI output suppressed.'}
$account=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes(($output -join "`n")))
if($account.id -ine $SubscriptionId.ToString() -or $account.environmentName -cne 'AzureUSGovernment' -or $account.state -cne 'Enabled'){
    throw 'Synthetic-query context does not match the reviewed government subscription.'
}
$handler=[Net.Http.HttpClientHandler]::new();$handler.AllowAutoRedirect=$false
$client=[Net.Http.HttpClient]::new($handler);$client.Timeout=[timespan]::FromSeconds(60)
try{
    $token=Get-ApimNotificationAccessToken @{subscriptionId=$SubscriptionId.ToString();tokens=@{};tokenProvider=$null} 'https://api.loganalytics.us'
    $client.DefaultRequestHeaders.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$token)
    $token=$null
    if($VerifyJobLogMetadata){
        $metadataResponse=$client.GetAsync('https://api.loganalytics.us/v1/workspaces/'+$WorkspaceId.ToString()+'/metadata').GetAwaiter().GetResult()
        try{
            if([int]$metadataResponse.StatusCode -ne 200){throw 'Approved job-log metadata request failed; response contents suppressed.'}
            Assert-ApimNotificationJobLogMetadata (ConvertFrom-ApimNotificationJson ($metadataResponse.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()))
            Write-Output 'Government console/system job-log column contract verified read-only; platform event emission remains unproven.'
        }finally{$metadataResponse.Dispose()}
    }
    $context=@{client=$client;target=@{cloudName='AzureUSGovernment'};queryEndpoint='https://api.loganalytics.us'}
    $result=Invoke-ApimGroupUsageQuery $context $WorkspaceId @{query=(New-ApimNotificationHealthFixtureQuery)}
    $count=Assert-ApimNotificationHealthFixtureResult $result
    Write-Output "Synthetic KQL engine checks passed: $count. No customer telemetry was queried; no resource, recipient or email was changed."
}finally{$client.Dispose()}
