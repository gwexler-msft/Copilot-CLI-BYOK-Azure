#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigFile,
    [switch]$Login,
    [switch]$Enroll,
    [switch]$EnrollmentStatus,
    [switch]$Logout,
    [switch]$ValidateOnly,
    [switch]$NoExit
)
$ErrorActionPreference = 'Stop'
$exitCode = 1
try {
    if(@($Login,$Enroll,$EnrollmentStatus,$Logout,$ValidateOnly | Where-Object {$_}).Count -gt 1){throw 'Choose one operation.'}
    if(-not (Get-Command node -CommandType Application -ErrorAction SilentlyContinue)){throw 'Node.js 22+ is required.'}
    $configPath = (Resolve-Path -LiteralPath $ConfigFile -ErrorAction Stop).ProviderPath
    $arguments=@((Join-Path $PSScriptRoot 'okta/token.mjs'),'--config',$configPath)
    if($Login){$arguments+='--login'}elseif($Enroll){$arguments+='--enroll'}elseif($EnrollmentStatus){$arguments+='--enrollment-status'}elseif($Logout){$arguments+='--logout'}elseif($ValidateOnly){$arguments+='--validate-config'}
    & node @arguments
    $exitCode = $LASTEXITCODE
} catch {
    Write-Error 'BYOK Okta helper could not start. Install its dependencies and check the nonsecret client settings.' -ErrorAction Continue
}
if($NoExit){$global:LASTEXITCODE=$exitCode}else{exit $exitCode}
