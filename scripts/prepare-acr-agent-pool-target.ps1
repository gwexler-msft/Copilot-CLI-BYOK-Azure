#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SettingsFile,
    [Parameter(Mandatory)][string]$OutputDirectory
)

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'acr-agent-pool.ps1')
$path=New-AcrAgentPoolTargetReview $SettingsFile $OutputDirectory
Write-Output "Prepared a pinned local pool target review at $path. No Azure query, approval, allocation or build occurred."
