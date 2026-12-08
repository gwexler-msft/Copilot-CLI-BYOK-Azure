#requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'apim-group-notification-job.ps1')
if($PSVersionTable.PSVersion.Major -ne 7 -or $PSVersionTable.PSVersion.Minor -ne 6){throw 'Reporting/mail job requires supported PowerShell 7.6 LTS.'}
$inputs=$null;$schedule=$null;$context=$null;$invoked=$false;$skipped=$false
try {
    $inputs=Read-ApimNotificationJobEnvironment
    $now=[DateTimeOffset]::UtcNow
    $schedule=Get-ApimNotificationJobSchedule $inputs $now
    if(-not $inputs.jobEnabled -or $schedule.businessDate -clt $inputs.firstBusinessDate -or
        $now -lt (ConvertTo-ApimUsageUtc $schedule.scheduledSlotUtc) -or $now -ge (ConvertTo-ApimUsageUtc $schedule.deadlineUtc)){
        $skipped=$true
        Write-ApimNotificationJobHealth $inputs $schedule CandidateSkipped Unknown $now
        return
    }
    $context=New-ApimNotificationJobContext $inputs (Read-ApimNotificationInputEnvironment CONFIGURATION) `
        (Read-ApimNotificationInputEnvironment CATALOG) (Read-ApimNotificationInputEnvironment PRICING)
    Initialize-ApimNotificationIdentity ([guid]$inputs.subscriptionId) ([guid]$inputs.clientId)
    $invoked=$true
    $result=Invoke-ApimNotificationJob $context
    if($result.outcome -cnotin @('CandidateSkipped','MailAccepted','ReportReadyMailDisabled')){
        throw 'Notification job did not reach a verified operational outcome.'
    }
} finally {
    try{
        if($inputs -and $schedule -and -not $invoked -and -not $skipped){
            Write-ApimNotificationJobHealth $inputs $schedule RunFailed Unknown ([DateTimeOffset]::UtcNow)
        }
    }finally{if($context -and $context.ownsClient){$context.client.Dispose()}}
}
