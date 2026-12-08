#requires -Version 7.4
<#
.SYNOPSIS
  Report observed UTC-month group tokens and published-reference equivalent USD.
.DESCRIPTION
  Queries Log Analytics only. No APIM/directory writes, subscription reads, keys
  or model calls. Missing observations stay null. Dollar figures are a scenario,
  not actual billed spend, a remaining-quota ledger or a financial cap.
  Exit 0: attributed observations; 2: missing/incomplete data; 1: input/query failure.
#>
[CmdletBinding()]
param(
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName='AzureUSGovernment',
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$ApimName,
    [Parameter(Mandatory)][guid]$WorkspaceId,
    [Parameter(Mandatory)][string]$AppInsightsResourceId,
    [Parameter(Mandatory)][string]$GatewayRole,
    [string]$Month=[DateTime]::UtcNow.ToString('yyyy-MM'),
    [string]$AsOfUtc=[DateTimeOffset]::UtcNow.ToString('o'),
    [Parameter(Mandatory)][string]$ReportPath,
    [string]$CatalogPath=(Join-Path $PSScriptRoot '..\infra\apim-tier-catalog.example.json'),
    [string]$PricingPath=(Join-Path $PSScriptRoot '..\infra\apim-monthly-token-sizing.example.json'),
    [string]$CsvPath
)
$ErrorActionPreference='Stop'
if($IsWindows){& (Join-Path $PSScriptRoot 'Use-LocalTools.ps1')}
. (Join-Path $PSScriptRoot 'apim-group-usage.ps1')
$ReportPath=[IO.Path]::GetFullPath($ReportPath)
foreach($path in @($ReportPath,$CsvPath | Where-Object {$_})) {
    if((Test-Path -LiteralPath $path) -or -not (Test-Path -LiteralPath (Split-Path -Parent ([IO.Path]::GetFullPath($path))) -PathType Container)){
        throw 'Choose new report/CSV filenames in an existing directory; outputs are never overwritten.'
    }
}
if($CsvPath -and [IO.Path]::GetFullPath($CsvPath) -ieq $ReportPath){throw 'JSON and CSV output paths must differ.'}
$target=New-ManualPolicyServiceTarget $CloudName $SubscriptionId $ResourceGroup $ApimName
$inputs=Read-ApimGroupUsageInputs $CatalogPath $PricingPath
$query=New-ApimGroupUsageQuery $inputs $Month $AsOfUtc $AppInsightsResourceId $GatewayRole
if(-not $AppInsightsResourceId.StartsWith('/subscriptions/'+$SubscriptionId.ToString()+'/',[StringComparison]::OrdinalIgnoreCase)){
    throw 'The approved Application Insights resource must be in the selected subscription.'
}
$context=New-ManualPolicyAzureContext $target -Audience LogAnalytics
try {
    $result=Invoke-ApimGroupUsageQuery $context $WorkspaceId $query
    $rows=ConvertFrom-ApimGroupUsageResult $result $query
    $report=Get-ApimGroupUsageReport $inputs $query $rows $target $WorkspaceId
    $completion=Save-ApimGroupUsageReport $report $ReportPath $CsvPath
    [pscustomobject]$completion
    foreach($warning in $report.warnings){Write-Warning $warning}
} finally {$context.client.Dispose()}
exit $completion.exitCode
