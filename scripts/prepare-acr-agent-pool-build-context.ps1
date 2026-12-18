#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SourceRoot,
    [Parameter(Mandatory)][string]$DockerfileRelativePath,
    [Parameter(Mandatory)][string[]]$Files,
    [Parameter(Mandatory)][string]$OutputFile,
    [ValidateSet('ReviewRequired','ApprovedPrivateAzure',IgnoreCase=$false)][string]$InputPolicy='ReviewRequired',
    [switch]$ApprovePrivateInputs,
    [string[]]$PrivateBaseImages=@(),
    [string[]]$PrivateFeedOrigins=@()
)

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'acr-agent-pool.ps1')
if($InputPolicy -ceq 'ApprovedPrivateAzure' -and -not $ApprovePrivateInputs){throw 'An approved-private manifest requires explicit private-input owner approval; the label is not authorization.'}
$path=[IO.Path]::GetFullPath($OutputFile)
if(Test-Path -LiteralPath $path){throw 'Build-context output already exists; preserve the prior review and prepare a fresh path.'}
if(-not (Test-Path -LiteralPath (Split-Path -Parent $path) -PathType Container)){throw 'Approved controlled output directory must already exist.'}
Assert-AcrControlledOutputPath $path
$manifest=New-AcrBuildContextManifest $SourceRoot $DockerfileRelativePath $Files $InputPolicy $PrivateBaseImages $PrivateFeedOrigins
if($InputPolicy -ceq 'ApprovedPrivateAzure'){
    $temporary=[IO.Directory]::CreateTempSubdirectory('acr-context-validation-').FullName
    $snapshot=$null
    try{
        $candidate=Join-Path $temporary 'context.json'
        Save-ManualPolicyJson $candidate $manifest
        $snapshot=Copy-AcrReviewedBuildContext $SourceRoot $candidate
    }finally{
        if($snapshot){[IO.Directory]::Delete($snapshot.directory,$true)}
        [IO.Directory]::Delete($temporary,$true)
    }
}
Save-ManualPolicyJson $path $manifest
Write-Output ('Prepared '+$manifest.inputPolicy+' build-context metadata at '+$path+'. No Azure call, upload or build occurred; execution/publication approvals remain separate.')
