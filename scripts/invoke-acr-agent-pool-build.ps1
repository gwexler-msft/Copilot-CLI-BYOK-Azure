#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ReviewFile,
    [Parameter(Mandatory)][string]$ContextManifestFile,
    [Parameter(Mandatory)][string]$SourceRoot,
    [Parameter(Mandatory)][string]$ImageTag,
    [switch]$Execute,[switch]$ApproveAgentAllocation,[switch]$ApproveBuild,[switch]$ApprovePrivateInputs,
    [switch]$ApproveScaleToZero,[switch]$ExclusiveUse,[switch]$PublishImage,[switch]$ApproveImagePublication,
    [switch]$ConfirmCapacityAvailable,
    [ValidateRange(300,3600)][int]$MaxAllocationSeconds=1800,
    [ValidateRange(300,1800)][int]$BuildTimeoutSeconds=300,
    [string]$ResultFile,
    [string]$LocalToolsScript=(Join-Path $PSScriptRoot 'Use-LocalTools.ps1')
)

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'acr-agent-pool.ps1')
if($Execute -and -not $ConfirmCapacityAvailable){throw 'Execute requires capacity-owner clearance; a pending review or customer quota is not capacity confirmation.'}
$context=New-AcrPoolFileLifecycleContext $ReviewFile $ResultFile -Execute:$Execute
if($Execute){& $LocalToolsScript}
try{
    $result=Invoke-AcrAgentPoolBuild $context $SourceRoot $ContextManifestFile $ImageTag `
        -Execute:$Execute -ApproveAgentAllocation:$ApproveAgentAllocation -ApproveBuild:$ApproveBuild -ApprovePrivateInputs:$ApprovePrivateInputs `
        -ApproveScaleToZero:$ApproveScaleToZero -ExclusiveUse:$ExclusiveUse -PublishImage:$PublishImage -ApproveImagePublication:$ApproveImagePublication `
        -ConfirmCapacityAvailable:$ConfirmCapacityAvailable `
        -MaxAllocationSeconds $MaxAllocationSeconds -BuildTimeoutSeconds $BuildTimeoutSeconds
    Write-Output ('ACR lifecycle '+$result.outcome+'; cleanup verified='+$result.cleanupVerified+'; no push='+$result.noPush+'. No atomic cross-repository pool lease is promised.')
}finally{
    if($ResultFile){Save-ManualPolicyJson $context.resultFile $context.result}
}
