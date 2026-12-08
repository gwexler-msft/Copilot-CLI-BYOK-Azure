#requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference='Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'apim-group-notifications.ps1')
$script:checks=0
function Assert-Notification([bool]$Condition,[string]$Message) {
    $script:checks++
    if(-not $Condition){throw $Message}
}
function Assert-NotificationFailure([scriptblock]$Action,[string]$Pattern) {
    $script:checks++
    $message=$null
    try{& $Action}catch{$message=$_.Exception.Message}
    if(-not $message -or $message -notmatch $Pattern){throw "Expected '$Pattern'; actual failure: $message"}
}
function Copy-NotificationValue($Value) { ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 100))) }
function Read-NotificationFixture($Value) {
    $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 100))
    Read-ApimNotificationConfiguration $bytes (Get-ManualPolicySha256 $bytes)
}
$path=Join-Path (Join-Path $PSScriptRoot 'fixtures') 'group-notification-config.synthetic.json'
$bytes=[IO.File]::ReadAllBytes($path)
$config=Read-ApimNotificationConfiguration $bytes (Get-ManualPolicySha256 $bytes)
foreach($text in @('2026-03-08','2026-03-08T12:00:00.0000000+00:00')){
    $roundTrip=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @{timestamp=$text} -Compress)))
    Assert-Notification ($roundTrip.timestamp -is [string] -and $roundTrip.timestamp -ceq $text) 'Notification JSON must preserve exact timestamp strings across input/payload readback.'
}
Assert-Notification (-not $config.mail.enabled) 'Synthetic fixture must not permit mail.'
Assert-NotificationFailure {Read-ApimNotificationConfiguration $bytes ('0'*64)} 'hash'
foreach($mutation in @(
    {param($c)$c.unexpected='invalid'},
    {param($c)$c.mail.enabled=$true},
    {param($c)$c.mail.recipients=@('a@example.invalid','A@example.invalid')},
    {param($c)$c.mail.senderMailbox='Display <a@example.invalid>'},
    {param($c)$c.catalog.blobName='../catalog.json'},
    {param($c)$c.workspaceId='00000000-0000-0000-0000-000000000000'},
    {param($c)$c.appInsightsResourceId=$c.appInsightsResourceId.Replace('11111111-1111-1111-1111-111111111111','33333333-3333-3333-3333-333333333333')},
    {param($c)$c.reportAccess=@{baseUri='https://reports.example.invalid'}},
    {param($c)$c.schedule.workerLeaseMinutes=45},
    {param($c)$c.schemaVersion=1},
    {param($c)$c.mail.graphBaseUri='https://unapproved.example.invalid'},
    {param($c)$c.schedule.timeZone='UTC'}
)) {
    $invalid=Copy-NotificationValue $config
    & $mutation $invalid
    Assert-NotificationFailure {Read-NotificationFixture $invalid} 'Notification|notification'
}
foreach($case in @(
    @{now='2026-03-07T15:00:00Z';slot='2026-03-07T13:00:00Z'},
    @{now='2026-03-08T15:00:00Z';slot='2026-03-08T12:00:00Z'},
    @{now='2026-10-31T15:00:00Z';slot='2026-10-31T12:00:00Z'},
    @{now='2026-11-01T15:00:00Z';slot='2026-11-01T13:00:00Z'},
    @{now='2027-01-01T15:00:00Z';slot='2027-01-01T13:00:00Z'},
    @{now='2028-02-29T15:00:00Z';slot='2028-02-29T13:00:00Z'}
)) {
    $slot=New-ApimNotificationSchedule $config $case.now
    Assert-Notification ((ConvertTo-ApimUsageUtc $slot.scheduledSlotUtc) -eq (ConvertTo-ApimUsageUtc $case.slot)) 'DST/UTC slot changed.'
    Assert-Notification ((ConvertTo-ApimUsageUtc $slot.asOfUtc) -eq (ConvertTo-ApimUsageUtc $case.slot).AddMinutes(-30)) 'Cutoff is not pinned to the intended slot.'
}
foreach($case in @(
    @{date='2026-03-07';candidates=@('2026-03-07T12:00:00Z','2026-03-07T13:00:00Z');expected='2026-03-07T13:00:00Z'},
    @{date='2026-03-08';candidates=@('2026-03-08T12:00:00Z','2026-03-08T13:00:00Z');expected='2026-03-08T12:00:00Z'},
    @{date='2026-10-31';candidates=@('2026-10-31T12:00:00Z','2026-10-31T13:00:00Z');expected='2026-10-31T12:00:00Z'},
    @{date='2026-11-01';candidates=@('2026-11-01T12:00:00Z','2026-11-01T13:00:00Z');expected='2026-11-01T13:00:00Z'}
)){
    $eligible=@($case.candidates | Where-Object {
        $schedule=New-ApimNotificationSchedule $config $_
        ([DateTimeOffset]$_) -ge (ConvertTo-ApimUsageUtc $schedule.scheduledSlotUtc) -and
        ([DateTimeOffset]$_) -lt (ConvertTo-ApimUsageUtc $schedule.deadlineUtc)
    })
    Assert-Notification ($eligible.Count -eq 1 -and $eligible[0] -ceq $case.expected) "The 12:00/13:00 UTC worker candidates must yield exactly one 08:00 Eastern run on $($case.date)."
}
Assert-Notification ((Get-ApimNotificationMonths $config '2027-01-01T12:30:00Z') -join ',' -ceq '2027-01,2026-12') 'Year rollover correction months changed.'
Assert-Notification ((Get-ApimNotificationMonths $config '2026-10-08T11:30:00Z').Count -eq 1) 'Closed correction window must not re-query prior month.'
$report=@{
    version=1;kind='apim-monthly-group-usage';status='Incomplete';generatedUtc='2026-10-30T12:05:00Z'
    period=@{month='2026-10';fromUtc='2026-10-01T00:00:00Z';untilUtcExclusive='2026-10-30T11:30:00Z'}
    summary=@{catalogGroups=3}
    groups=@(
        @{tier='byok-group-observed';groupName='<script>alert(1)</script>';status='Observed';monthlyGroupTokenQuota=100;observedInputTokens=100;observedOutputTokens=100;observedTokens=200},
        @{tier='byok-group-no-data';groupName='Missing';status='NoData';monthlyGroupTokenQuota=100;observedInputTokens=$null;observedOutputTokens=$null;observedTokens=$null},
        @{tier='byok-group-zero';groupName='Observed zero';status='Observed';monthlyGroupTokenQuota=100;observedInputTokens=0;observedOutputTokens=0;observedTokens=0}
    );warnings=@('Incomplete coverage; no retrospective attribution.')
}
$summary=Get-ApimNotificationSummary $report $config 'synthetic-20261030t120000z' ('A'*64)
Assert-Notification ($summary.status -ceq 'Partial' -and $summary.groups.Count -eq 3) 'Incomplete reports must remain deliverable partial snapshots with every group.'
Assert-Notification ($null -eq ($summary.groups | Where-Object tier -CEQ 'byok-group-no-data').observedTokens) 'Missing observations became zero.'
Assert-Notification (($summary.groups | Where-Object tier -CEQ 'byok-group-zero').observedTokens -eq 0) 'Observed zero became missing.'
$mail=New-ApimNotificationMailPayload $summary $config
$html=$mail.graphRequest.message.body.content
Assert-Notification ($html.Contains('&lt;script&gt;') -and -not $html.Contains('<script>')) 'HTML values must be encoded.'
Assert-Notification ($html.Contains('No observations') -and $html.Contains('allowance per pool')) 'Email lost null/pool interpretation.'
Assert-Notification (-not $html.Contains('<a ') -and -not $mail.graphRequest.message.ContainsKey('attachments')) 'Email-only output must not contain report links or attachments.'
Assert-Notification (-not $html.Contains('200%') -and -not $html.Contains('referenceEquivalentUsd')) 'Combined ratios or dollar scenarios leaked into depletion/spend claims.'
Assert-Notification (-not $mail.sendApproved -and $mail.graphRequest.saveToSentItems) 'Disabled mail or sent-item semantics changed.'
Assert-Notification ($mail.graphRequest.message.internetMessageHeaders[0].value -ceq $summary.runId) 'Opaque mail correlation is missing.'
$oversized=Copy-NotificationValue $summary
$oversized.warnings=@('x'*4000)
$small=Copy-NotificationValue $config
$small.mail.maxBodyBytes=4096
Assert-NotificationFailure {New-ApimNotificationMailPayload $oversized $small} 'size limit'
$badReport=Copy-NotificationValue $report
$badReport.groups[1].observedTokens=0
Assert-NotificationFailure {Get-ApimNotificationSummary $badReport $config $summary.runId ('A'*64)} 'invented'
$previous=Copy-NotificationValue $summary
$previous.period=@{month='2026-09';fromUtc='2026-09-01T00:00:00Z';untilUtcExclusive='2026-10-01T00:00:00Z'}
$correction=New-ApimNotificationMailPayload $summary $config @($previous)
Assert-Notification ($correction.graphRequest.message.body.content.Contains('UTC month 2026-09') -and -not $correction.graphRequest.message.body.content.Contains('<a ')) 'Previous-month correction must be an actual inline snapshot.'
$previous.runId='synthetic-unrelated'
Assert-NotificationFailure {New-ApimNotificationMailPayload $summary $config @($previous)} 'Previous-month'
$sized=Copy-NotificationValue $summary
$sized.warnings=@(('a'*3900),(([string][char]0x00e9)*3900))
$large=New-ApimNotificationMailPayload $sized $config
$byteCount=[Text.Encoding]::UTF8.GetByteCount($large.graphRequest.message.body.content)
$exact=Copy-NotificationValue $config;$exact.mail.maxBodyBytes=$byteCount
$null=New-ApimNotificationMailPayload $sized $exact
Assert-Notification ($byteCount -gt 4096) 'UTF-8 boundary test must exceed the minimum configured limit.'
$exact.mail.maxBodyBytes=$byteCount-1
Assert-NotificationFailure {New-ApimNotificationMailPayload $sized $exact} 'size limit'
Assert-NotificationFailure {Get-ApimNotificationJobEntryPoint controller} 'Kind|set'
Assert-NotificationFailure {Get-ApimNotificationJobEntryPoint reporter} 'Kind|set'
Assert-Notification ((Get-ApimNotificationJobEntryPoint)[-1] -ceq '/opt/worker/scripts/run-apim-group-notification-job.ps1') 'Only the single reviewed job entry point may remain.'
$maximumJson=[Text.Encoding]::UTF8.GetBytes(('{"x":"'+('a'*(8388608-8))+'"}'))
$null=ConvertFrom-ApimNotificationJson $maximumJson
Assert-Notification ($maximumJson.Length -eq 8388608) 'JSON boundary fixture must exercise the exact 8 MiB limit.'
Assert-NotificationFailure {ConvertFrom-ApimNotificationJson ([byte[]]::new(8388609))} '8 MiB'
Write-Host "Group-notification contract checks passed: $script:checks."
