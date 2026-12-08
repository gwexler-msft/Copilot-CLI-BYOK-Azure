#requires -Version 7.4
<#
.SYNOPSIS
  Preview or apply additive catalog-driven gateway app roles and authoritative group assignments.
.DESCRIPTION
  No application/group creation, memberships, consent, Azure RBAC or APIM changes.
  Plan is read-only in Azure. Apply requires its exact SHA256, unchanged source and
  directory state, a plan younger than 30 minutes, and an exclusive directory-change window.
  GroupBindingsPath is private environment input: version=1, tenantId, applicationId,
  bindings=[{tier,groupId}]. Use the existing native registration group IDs.
  Failures are explicit and preserve attempt receipts. Replan to resume a partial additive
  rollout; no writes are automatically retried or undone.
#>
[CmdletBinding()]
param(
    [ValidateSet('Plan','Apply')][string]$Mode = 'Plan',
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName = 'AzureUSGovernment',
    [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory)][guid]$ApplicationId,
    [Parameter(Mandatory)][string]$GroupBindingsPath,
    [Parameter(Mandatory)][string]$PlanPath,
    [string]$ApprovedPlanSha256,
    [string]$ReceiptDirectory,
    [switch]$ConfirmExclusiveDirectoryChangeWindow
)

$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Use-LocalTools.ps1')
. (Join-Path $PSScriptRoot 'entra-group-tiers.ps1')

$definitions = Get-EntraTierDefinitions -ApplicationId $ApplicationId
$bindings = Get-Content -LiteralPath $GroupBindingsPath -Raw | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
$sourceHashes = Get-EntraTierSourceHashes $GroupBindingsPath
$context = New-EntraTierContext -CloudName $CloudName -TenantId $TenantId -ApplicationId $ApplicationId
try {
    if ($Mode -ceq 'Plan') {
        $plan = New-EntraGroupTierPlan $context $definitions $bindings $sourceHashes
        Save-ManualPolicyJson $PlanPath $plan
        [pscustomobject]@{
            status = 'PreviewOnly'
            rolesToAdd = $plan.changes.rolesToAdd.Count
            assignmentsToAdd = $plan.changes.assignmentsToAdd.Count
            existingRoles = $plan.before.application.appRoles.Count
            existingAssignments = $plan.before.assignments.Count
            distinctMappedUsers = $plan.distinctMappedUsers
            planSha256 = (Get-FileHash -LiteralPath $PlanPath -Algorithm SHA256).Hash
        }
    } else {
        Invoke-EntraGroupTierDeployment $context $definitions $bindings $sourceHashes `
            -PlanPath $PlanPath -ApprovedPlanSha256 $ApprovedPlanSha256 -ReceiptDirectory $ReceiptDirectory `
            -ConfirmExclusiveDirectoryChangeWindow:$ConfirmExclusiveDirectoryChangeWindow -Confirm:$false
    }
} finally {
    $context.client.Dispose()
}
