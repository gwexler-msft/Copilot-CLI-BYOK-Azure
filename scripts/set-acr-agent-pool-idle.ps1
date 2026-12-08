#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ReviewFile,
    [switch]$Execute,[switch]$ApproveScaleToZero,[switch]$ExclusiveUse,
    [switch]$RecoverFailedInitialization,[switch]$ApproveFailedInitializationRecovery,
    [string]$ResultFile,
    [string]$LocalToolsScript=(Join-Path $PSScriptRoot 'Use-LocalTools.ps1')
)

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'acr-agent-pool.ps1')
$context=New-AcrPoolFileLifecycleContext $ReviewFile $ResultFile -Execute:$Execute
if($Execute){& $LocalToolsScript}
try{
    $result=Set-AcrAgentPoolIdle $context -Execute:$Execute -ApproveScaleToZero:$ApproveScaleToZero -ExclusiveUse:$ExclusiveUse `
        -RecoverFailedInitialization:$RecoverFailedInitialization -ApproveFailedInitializationRecovery:$ApproveFailedInitializationRecovery
    Write-Output ('ACR pool idle procedure: '+$result.outcome+'. Approval/active-work checks are not an atomic global lease.')
}finally{
    if($ResultFile){Save-ManualPolicyJson $context.resultFile $context.result}
}
