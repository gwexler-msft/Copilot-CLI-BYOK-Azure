#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ReviewFile,
    [switch]$Execute,[switch]$ConfirmCapacityAvailable,[switch]$ApproveAgentAllocation,
    [switch]$ApproveScaleToZero,[switch]$ExclusiveUse,
    [ValidateRange(300,3600)][int]$MaxAllocationSeconds=600,
    [string]$ResultFile,
    [string]$LocalToolsScript=(Join-Path $PSScriptRoot 'Use-LocalTools.ps1')
)

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'acr-agent-pool.ps1')
if($Execute -and -not $ConfirmCapacityAvailable){throw 'Execute requires capacity-owner clearance; a pending review or customer quota is not capacity confirmation.'}
$context=New-AcrPoolFileLifecycleContext $ReviewFile $ResultFile -Execute:$Execute
if($Execute){& $LocalToolsScript}
try{
    $result=Invoke-AcrAgentPoolReadiness $context -Execute:$Execute -ConfirmCapacityAvailable:$ConfirmCapacityAvailable `
        -ApproveAgentAllocation:$ApproveAgentAllocation -ApproveScaleToZero:$ApproveScaleToZero -ExclusiveUse:$ExclusiveUse `
        -MaxAllocationSeconds $MaxAllocationSeconds
    Write-Output ('ACR readiness '+$result.outcome+'; tier='+$result.tier+'; cleanup verified='+$result.cleanupVerified+'. No build, upload or backing-family guarantee is implied.')
}finally{
    if($ResultFile){Save-ManualPolicyJson $context.resultFile $context.result}
}
