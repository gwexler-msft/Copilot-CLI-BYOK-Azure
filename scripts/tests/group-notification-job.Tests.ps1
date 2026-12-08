#requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'notification-job-fixture-helpers.ps1')
$script:checks=0
function Assert-Job([bool]$Condition,[string]$Message){$script:checks++;if(-not $Condition){throw $Message}}
function Assert-JobFailure([scriptblock]$Action,[string]$Pattern){
    $script:checks++;$message=$null
    try{$null=& $Action}catch{$message=$_.Exception.Message}
    if(-not $message -or $message -notmatch $Pattern){throw "Expected '$Pattern'; actual failure: $message"}
}

foreach($mode in @('Observed','Partial','NoData','Zero')){
    $f=New-ApimNotificationJobFixture $mode -MailEnabled
    try{
        $result=Invoke-ApimNotificationJob $f.context
        $expected=if($mode -ceq 'Partial'){'Partial'}elseif($mode -ceq 'NoData'){'NoData'}else{'Observed'}
        Assert-Job ($result.outcome -ceq 'MailAccepted' -and $result.coverage -ceq $expected) 'Observed/partial/no-data/zero month-wide reports must remain deliverable.'
        Assert-Job ($f.state.QueryRequests -eq 1 -and $f.state.MailRequests -eq 1) 'One run must make only its report query and one mail POST.'
        $query=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes($f.state.Bodies[0]))
        Assert-Job ($query.query.Contains('2026-10-01T00:00:00') -and $query.query.Contains('2026-10-30T11:30:00') -and $query.query.Contains('sum(Sum)')) 'Reporting must query the full UTC month, not a two-day proxy.'
        $mail=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes($f.state.Bodies[1]))
        $html=$mail.message.body.content
        Assert-Job ($html.Contains('&lt;script&gt;') -and $html.Contains('Missing') -and $html.Contains('Other') -and -not $html.Contains('<script>')) 'Inline mail must preserve every catalog row and encode names.'
        Assert-Job (-not $html.Contains('<a ') -and -not $mail.message.ContainsKey('attachments') -and $html.Contains('allowance per pool')) 'Daily mail must have no private artifacts or invented combined-quota ratio.'
        Assert-Job ($f.state.Uris[1] -ceq 'https://graph.microsoft.us/v1.0/users/reporter%40example.invalid/sendMail') 'Graph must use the exact reviewed sender endpoint.'
        Assert-Job ($f.state.Authorization[0] -ceq 'Bearer synthetic-query-token' -and $f.state.Authorization[1] -ceq 'Bearer synthetic-mail-token') 'Query/mail tokens must use their distinct approved audiences.'
        Assert-Job ($f.events.Count -eq 1 -and $f.events[0].schemaVersion -eq 2 -and $f.events[0].jobExecutionName -ceq $f.inputs.executionName -and $f.events[0].outcome -ceq 'MailAccepted') 'Only a trusted single-job terminal event is success evidence.'
        Assert-Job (-not $mail.ContainsKey('schemaVersion') -and $mail.saveToSentItems) 'Graph receives only its native request, not internal metadata.'
        if($mode -ceq 'NoData'){Assert-Job ($html.Contains('No observations')) 'Missing observations must not become zero.'}
        if($mode -ceq 'Zero'){Assert-Job ($html.Contains('<td>0</td>')) 'Observed zero must remain distinguishable from absence.'}
    }finally{$f.client.Dispose()}
}
foreach($status in @(400,401,403,404,408,409,429,500,503,200,201,204,301,302)){
    $f=New-ApimNotificationJobFixture -MailStatus $status -MailEnabled
    try{
        Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'Mail rejected|Unexpected mail'
        $expected=if($status -ge 400 -and $status -lt 500){'MailFailed'}else{'MailUnknown'}
        Assert-Job ($f.events[-1].outcome -ceq $expected -and $f.state.MailRequests -eq 1) 'Known rejection and ambiguous responses must not retry or follow Location.'
    }finally{$f.client.Dispose()}
}
foreach($failure in @('Transport','Timeout')){
    $f=New-ApimNotificationJobFixture -MailEnabled;$f.state.MailFailure=$failure
    try{
        Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'unknown|timed out'
        Assert-Job ($f.events[-1].outcome -ceq 'MailUnknown' -and $f.state.MailRequests -eq 1) 'Lost mail acknowledgement must be unknown without a replay.'
    }finally{$f.client.Dispose()}
}
foreach($mode in @('QueryFailure','Malformed','BadSchema','InvalidValues','Duplicate')){
    $f=New-ApimNotificationJobFixture $mode -MailEnabled
    try{
        Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'query|metric|invalid|schema|Telemetry|duplicate'
        Assert-Job ($f.state.MailRequests -eq 0 -and $f.events[-1].outcome -ceq 'RunFailed') 'Query/access/schema/duplicate failures must not become empty successful mail.'
    }finally{$f.client.Dispose()}
}
foreach($status in @(400,401,403,404,408,429,500,503)){
    $f=New-ApimNotificationJobFixture -QueryStatus $status -MailEnabled
    try{
        Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'query failed|HTTP'
        Assert-Job ($f.state.QueryRequests -eq 1 -and $f.state.MailRequests -eq 0 -and $f.events[-1].outcome -ceq 'RunFailed') 'Every query rejection must stop after one synthetic request without replay or mail.'
    }finally{$f.client.Dispose()}
}
foreach($mode in @('QueryTransport','QueryTimeout')){
    $f=New-ApimNotificationJobFixture $mode -MailEnabled
    try{
        Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'Synthetic query'
        Assert-Job ($f.state.QueryRequests -eq 1 -and $f.state.MailRequests -eq 0 -and $f.events[-1].outcome -ceq 'RunFailed') 'Interrupted evidence collection must remain a failed run, not partial success.'
    }finally{$f.client.Dispose()}
}
foreach($audience in @('https://api.loganalytics.us','https://graph.microsoft.us')){
    $f=New-ApimNotificationJobFixture -MailEnabled
    try{
        $originalProvider=$f.context.tokenProvider
        $failedAudience=$audience
        $f.context.tokenProvider={
            param($resource,$subscription)
            if($resource -ceq $failedAudience){throw 'Synthetic token acquisition failure.'}
            & $originalProvider $resource $subscription
        }.GetNewClosure()
        Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'Synthetic token'
        $expectedQueries=if($audience -ceq 'https://api.loganalytics.us'){0}else{1}
        Assert-Job ($f.state.QueryRequests -eq $expectedQueries -and $f.state.MailRequests -eq 0 -and $f.events[-1].outcome -ceq 'RunFailed') 'Query/mail token failures must stop at the exact side-effect boundary.'
    }finally{$f.client.Dispose()}
}
$f=New-ApimNotificationJobFixture QueryFailureAfterFirst -MailEnabled
try{
    $f.clock.now=[DateTimeOffset]'2026-01-03T13:05:00Z'
    Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'query failed|HTTP'
    Assert-Job ($f.state.QueryRequests -eq 2 -and $f.state.MailRequests -eq 0 -and $f.events[-1].outcome -ceq 'RunFailed') 'A failed correction-month query must prevent delivery of an incomplete multi-month digest.'
}finally{$f.client.Dispose()}
foreach($guard in @('Disabled','BeforeFirstDate','Early','AtDeadline','AfterDeadline')){
    $f=New-ApimNotificationJobFixture
    try{
        switch($guard){
            Disabled {$f.context.inputs.jobEnabled=$false}
            BeforeFirstDate {$f.context.inputs.firstBusinessDate='2026-11-01'}
            Early {$f.clock.now=[DateTimeOffset]'2026-10-30T11:59:59Z'}
            AtDeadline {$f.clock.now=[DateTimeOffset]'2026-10-30T13:00:00Z'}
            AfterDeadline {$f.clock.now=[DateTimeOffset]'2026-10-30T13:00:01Z'}
        }
        $result=Invoke-ApimNotificationJob $f.context
        Assert-Job ($result.outcome -ceq 'CandidateSkipped' -and $f.state.QueryRequests -eq 0 -and $f.state.MailRequests -eq 0 -and $f.tokenResources.Count -eq 0) 'Disabled/early/pre-first/at-deadline guards must avoid all query/mail side effects.'
    }finally{$f.client.Dispose()}
}
$f=New-ApimNotificationJobFixture
try{
    $result=Invoke-ApimNotificationJob $f.context
    Assert-Job ($result.outcome -ceq 'ReportReadyMailDisabled' -and $f.state.QueryRequests -eq 1 -and $f.state.MailRequests -eq 0) 'Authorized dry run must report without Graph token/submission.'
}finally{$f.client.Dispose()}
foreach($boundary in @('AfterQuery','AfterGraphToken')){
    $f=New-ApimNotificationJobFixture -MailEnabled
    try{
        if($boundary -ceq 'AfterQuery'){$f.clock.afterQuery=$true}else{$f.clock.afterGraphToken=$true}
        Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'deadline'
        Assert-Job ($f.state.MailRequests -eq 0 -and $f.events[-1].outcome -ceq 'RunFailed') 'A deadline exhausted by query/token work must prevent mail, not invent unknown submission.'
    }finally{$f.client.Dispose()}
}
$f=New-ApimNotificationJobFixture -MailEnabled
try{
    $f.clock.now=[DateTimeOffset]'2026-01-03T13:05:00Z'
    $null=Invoke-ApimNotificationJob $f.context
    $mail=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes($f.state.Bodies[-1]))
    Assert-Job ($f.state.QueryRequests -eq 2 -and $mail.message.body.content.Contains('UTC month 2025-12') -and $mail.message.body.content.Contains('UTC month 2026-01')) 'Previous-month corrections must be actual absolute inline summaries, not stored links or summed snapshots.'
}finally{$f.client.Dispose()}
$f=New-ApimNotificationJobFixture -MailEnabled
try{
    $null=Invoke-ApimNotificationJob $f.context
    $null=Invoke-ApimNotificationJob $f.context
    Assert-Job ($f.state.MailRequests -eq 2 -and $f.events.Count -eq 2) 'No durable claim exists: repeated/manual invocations must not pretend to be deduplicated.'
}finally{$f.client.Dispose()}
$f=New-ApimNotificationJobFixture -MailEnabled
try{
    $f.context.configuration.mail.senderMailbox='altered@example.invalid'
    $f.context.configuration.mail.recipients=@('altered@example.invalid')
    $null=Invoke-ApimNotificationJob $f.context
    Assert-Job ($f.state.Uris[-1].Contains('reporter%40example.invalid') -and -not $f.state.Bodies[-1].Contains('altered@example.invalid')) 'Pinned configuration bytes, not mutable objects, must own the mail destination/audience.'
}finally{$f.client.Dispose()}
$f=New-ApimNotificationJobFixture -MailEnabled
try{
    $f.context.catalogBytes[0]=0
    Assert-JobFailure {Invoke-ApimNotificationJob $f.context} 'hash'
    Assert-Job ($f.state.QueryRequests -eq 0 -and $f.state.MailRequests -eq 0) 'Changed input bytes must fail before any query or send.'
}finally{$f.client.Dispose()}
$f=New-ApimNotificationJobFixture
try{
    $invalid=$f.inputs.Clone();$invalid.unexpected=$true
    Assert-JobFailure {Assert-ApimNotificationJobInputs $invalid} 'contract'
    $invalid=$f.inputs.Clone();$invalid.mailEnabled=$true;$invalid.jobEnabled=$false
    Assert-JobFailure {Assert-ApimNotificationJobInputs $invalid} 'disabled'
    Assert-JobFailure {New-ApimNotificationJobContext $f.inputs $f.configurationBytes ([byte[]]@(0)) $f.pricingBytes} 'hash'
    $f.context.tokens=@{}
    $f.context.tokenProvider={@{accessToken='invalid token';expiresUtc=[DateTimeOffset]::UtcNow.AddHours(1)}}
    Assert-JobFailure {Get-ApimNotificationAccessToken $f.context 'https://graph.microsoft.us'} 'credential'
}finally{$f.client.Dispose()}
$f=New-ApimNotificationJobFixture
$environment=[ordered]@{
    REPORT_CLOUD=$f.inputs.cloudName;AZURE_SUBSCRIPTION_ID=$f.inputs.subscriptionId;AZURE_CLIENT_ID=$f.inputs.clientId
    REPORT_SCOPE_ALIAS=$f.inputs.scopeAlias;REPORT_CONFIG_SHA256=$f.inputs.configurationSha256;REPORT_JOB_RESOURCE_ID=$f.inputs.jobResourceId
    REPORT_IMAGE_DIGEST=$f.inputs.imageDigest;CONTAINER_APP_JOB_EXECUTION_NAME=$f.inputs.executionName;REPORT_FIRST_BUSINESS_DATE=$f.inputs.firstBusinessDate
    REPORT_JOB_ENABLED='true';REPORT_MAIL_ENABLED='false';REPORT_LAG_MINUTES='30';REPORT_DEADLINE_MINUTES='60'
    REPORT_CONFIGURATION_BASE64=[Convert]::ToBase64String($f.configurationBytes);REPORT_STORAGE_ACCOUNT=$null
}
$priorEnvironment=@{}
foreach($name in $environment.Keys){$priorEnvironment[$name]=[Environment]::GetEnvironmentVariable($name);[Environment]::SetEnvironmentVariable($name,$environment[$name])}
try{
    $read=Read-ApimNotificationJobEnvironment
    Assert-Job ($read.jobEnabled -and -not $read.mailEnabled -and $read.executionName -ceq $f.inputs.executionName) 'Runtime environment parser must use strict single-job bindings.'
    Assert-Job ((Get-ManualPolicySha256 (Read-ApimNotificationInputEnvironment CONFIGURATION)) -ceq $f.inputs.configurationSha256) 'Controlled secret transport must preserve exact original bytes.'
    [Environment]::SetEnvironmentVariable('REPORT_MAIL_ENABLED','TRUE')
    Assert-JobFailure {Read-ApimNotificationJobEnvironment} 'exact true/false'
    [Environment]::SetEnvironmentVariable('REPORT_MAIL_ENABLED','false')
    [Environment]::SetEnvironmentVariable('REPORT_STORAGE_ACCOUNT','legacy')
    Assert-JobFailure {Read-ApimNotificationJobEnvironment} 'Superseded'
    [Environment]::SetEnvironmentVariable('REPORT_STORAGE_ACCOUNT',$null)
    [Environment]::SetEnvironmentVariable('REPORT_CONFIGURATION_BASE64','not base64')
    Assert-JobFailure {Read-ApimNotificationInputEnvironment CONFIGURATION} 'base64|input'
}finally{
    foreach($name in $priorEnvironment.Keys){[Environment]::SetEnvironmentVariable($name,$priorEnvironment[$name])}
    $f.client.Dispose()
}
$previousAz=Get-Item Function:\az -ErrorAction SilentlyContinue
$previousExit=$global:LASTEXITCODE
$global:notificationCliCalls=[Collections.ArrayList]::new()
$global:notificationCliFailure=''
$global:notificationCliAccount=@{id='11111111-1111-1111-1111-111111111111';environmentName='AzureUSGovernment';state='Enabled'}
function global:az {
    $null=$global:notificationCliCalls.Add(($args -join ' '))
    $global:LASTEXITCODE=0
    if($args[0] -ceq $global:notificationCliFailure){$global:LASTEXITCODE=1;return}
    if($args[0] -ceq 'account'){ConvertTo-Json -InputObject $global:notificationCliAccount -Compress}
}
try{
    Initialize-ApimNotificationIdentity ([guid]'11111111-1111-1111-1111-111111111111') ([guid]'33333333-3333-3333-3333-333333333333')
    Assert-Job ($global:notificationCliCalls.Count -eq 3 -and $global:notificationCliCalls[1].Contains('--identity --client-id')) 'Bootstrap must select government and use managed identity, not user credentials.'
    foreach($failure in @('cloud','login')){
        $global:notificationCliCalls.Clear();$global:notificationCliFailure=$failure
        Assert-JobFailure {Initialize-ApimNotificationIdentity ([guid]'11111111-1111-1111-1111-111111111111') ([guid]'33333333-3333-3333-3333-333333333333')} 'failed'
        Assert-Job ($global:notificationCliCalls.Count -eq $(if($failure -ceq 'cloud'){1}else{2})) 'Failed bootstrap must stop without credential/account fallback.'
    }
    $global:notificationCliFailure=''
    $global:notificationCliAccount.environmentName='AzureCloud'
    Assert-JobFailure {Initialize-ApimNotificationIdentity ([guid]'11111111-1111-1111-1111-111111111111') ([guid]'33333333-3333-3333-3333-333333333333')} 'reviewed'
}finally{
    if($previousAz){Set-Item Function:\az $previousAz.ScriptBlock}else{Remove-Item Function:\az}
    $global:LASTEXITCODE=$previousExit
    Remove-Variable notificationCliCalls,notificationCliFailure,notificationCliAccount -Scope Global
}
Write-Host "Single-job runtime checks passed: $script:checks. Synthetic HTTP only; no Azure authentication, query or mail."
