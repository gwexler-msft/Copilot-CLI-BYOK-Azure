#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DeploymentFile,
    [Parameter(Mandatory)][string]$ConfigurationFile,
    [Parameter(Mandatory)][string]$CatalogFile,
    [Parameter(Mandatory)][string]$PricingFile,
    [Parameter(Mandatory)][string]$OutputRoot,
    [string]$BuildResultFile,
    [string]$LegacyInventoryFile,
    [string]$BicepExecutable='bicep'
)

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'apim-group-notification-deployment.ps1')
. (Join-Path $PSScriptRoot 'apim-group-notification-legacy.ps1')
$root=Split-Path -Parent $PSScriptRoot
$deploymentBytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $DeploymentFile).Path)
$configurationBytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $ConfigurationFile).Path)
$catalogBytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $CatalogFile).Path)
$pricingBytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $PricingFile).Path)
$null=Read-ApimGroupUsageInputs $CatalogFile $PricingFile
$deployment=ConvertFrom-ApimNotificationJson $deploymentBytes
$parameters=New-ApimNotificationDeploymentParameters $deployment $configurationBytes $catalogBytes $pricingBytes
$buildResultHash=$null
$buildRunId=$null
if($BuildResultFile){
    $buildBytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $BuildResultFile).Path)
    $buildResult=ConvertFrom-ApimNotificationJson $buildBytes
    Assert-ApimNotificationBuildHandoff $buildResult $deployment
    $buildResultHash=Get-ManualPolicySha256 $buildBytes
    $buildRunId=$buildResult.runId
}
$date=[datetime]::SpecifyKind([datetime]::ParseExact($deployment.firstBusinessDate+'T08:00:00',"yyyy-MM-dd'T'HH:mm:ss",[Globalization.CultureInfo]::InvariantCulture),[DateTimeKind]::Unspecified)
if([TimeZoneInfo]::ConvertTimeToUtc($date,[TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time')) -le [datetime]::UtcNow){
    throw 'Prepare a reviewed future first 08:00 Eastern slot; do not activate or replay an elapsed schedule.'
}
$legacyReview=$null
if($LegacyInventoryFile){
    $inventory=ConvertFrom-ApimNotificationJson ([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $LegacyInventoryFile).Path))
    $legacyReview=New-ApimNotificationLegacyReview @($inventory)
    if($legacyReview.deploymentBlocked){throw 'Legacy notification topology candidates were found. Review and separately authorize cleanup before preparing another deployment; no resources were changed.'}
}
$output=New-ManualPolicyBackupDirectory $root $OutputRoot
Save-ManualPolicyJson (Join-Path $output 'parameters.json') $parameters
& $BicepExecutable build (Join-Path (Join-Path $root 'infra') 'group-usage-notifications.bicep') --outfile (Join-Path $output 'template.json')
if($LASTEXITCODE -ne 0){throw 'Private deployment preparation failed to compile infrastructure; no Azure changes were attempted.'}
Save-ManualPolicyJson (Join-Path $output 'review.json') ([ordered]@{
    schemaVersion=3;kind='group-notification-disabled-deployment-review'
    deploymentInputSha256=(Get-ManualPolicySha256 $deploymentBytes)
    configurationSha256=$parameters.parameters.configurationSha256.value
    catalogSha256=(Get-ManualPolicySha256 $catalogBytes)
    pricingSha256=(Get-ManualPolicySha256 $pricingBytes)
    templateSha256=(Get-ManualPolicySha256 ([IO.File]::ReadAllBytes((Join-Path $output 'template.json'))))
    parametersSha256=(Get-ManualPolicySha256 ([IO.File]::ReadAllBytes((Join-Path $output 'parameters.json'))))
    image=$deployment.jobImage
    buildResultSha256=$buildResultHash;buildRunId=$buildRunId;buildHandoffVerified=[bool]$BuildResultFile
    entryPoint=(Get-ApimNotificationJobEntryPoint)
    inputTransport='Base64JobSecrets';durableSendRecord=$false;bestEffortDelivery=$true
    firstBusinessDate=$deployment.firstBusinessDate;jobLogSchema=$deployment.jobLogSchema
    cloudName=$deployment.cloudName;subscriptionId=$deployment.subscriptionId;resourceGroup=$deployment.resourceGroup
    jobMode='Disabled';schedulingEnabled=$false;mailSendingEnabled=$false;healthMonitoringEnabled=$false
    linuxImageAccepted=$false;jobLogSchemaProven=$false;triggerPauseProven=$false
    platformProvisioningAccepted=$false;senderScopeProven=$false;inlineAudienceProven=$false;liveHealthRouteProven=$false
    inputSecretsAccepted=$false
    legacyInventoryReviewed=[bool]$LegacyInventoryFile
    legacyInventoryCandidates=$(if($legacyReview){$legacyReview.legacyCandidateCount}else{$null})
    removesPreviouslyDeployedResources=$false
    cleanupAuthorizationRequiredForLegacyResources=$true
})
Write-Output "Prepared a private, disabled review bundle at $output. No Azure deployment or email was performed."
