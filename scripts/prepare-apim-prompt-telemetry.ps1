#requires -Version 7.4
<#
.SYNOPSIS
  Prepare, never apply, an immutable R0.2 telemetry-only Foundry API-policy review.
#>
[CmdletBinding()]
param(
    [ValidateSet('AzureCloud','AzureUSGovernment')][string]$CloudName='AzureUSGovernment',
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$ApimName,
    [Parameter(Mandatory)][string]$CatalogPath,
    [Parameter(Mandatory)][string]$PackageDirectory,
    [string]$BicepExecutable='bicep'
)
$ErrorActionPreference = 'Stop'
if ($IsWindows) { & (Join-Path $PSScriptRoot 'Use-LocalTools.ps1') }
. (Join-Path $PSScriptRoot 'apim-prompt-telemetry.ps1')
$CatalogPath = (Resolve-Path -LiteralPath $CatalogPath).ProviderPath
$PackageDirectory = [IO.Path]::GetFullPath($PackageDirectory)
if (Test-Path -LiteralPath $PackageDirectory) { throw 'Choose a new private package directory; existing evidence is never overwritten.' }
$root = Split-Path -Parent $PSScriptRoot
if ($PackageDirectory.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    git -C $root --no-pager check-ignore --quiet --no-index -- (Join-Path $PackageDirectory 'review.json')
    if ($LASTEXITCODE -ne 0) { throw 'A review inside the checkout must be Git-ignored.' }
}
$sources = @((Get-ApimPromptTelemetrySources)) + @(@{path=$CatalogPath;sha256=(Get-FileHash -LiteralPath $CatalogPath -Algorithm SHA256).Hash})
$tiers = @(Get-ApimPromptTelemetryTiers $CatalogPath)
$target = New-ManualPolicyTarget $CloudName $SubscriptionId $ResourceGroup $ApimName copilot-byok-foundry foundry
$context = New-ManualPolicyArmContext $target
try {
    $api = Read-ManualPolicyVersion $context Api
    $before = Read-ManualPolicyVersion $context Policy -EncodedXml
    if ($api.status -ne 200 -or $api.body.id -ine ([uri]$target.apiUrl).AbsolutePath -or
        $before.body.id -ine (([uri]$target.apiUrl).AbsolutePath + '/policies/policy')) {
        throw 'The API or policy export returned an unexpected resource.'
    }
    Assert-ApimPromptTelemetryBaseline $before.body.properties.value
    $null = New-Item -ItemType Directory -Path $PackageDirectory
    $baselinePath = Join-Path $PackageDirectory 'baseline.json'
    Save-ManualPolicyJson $baselinePath @{policy=$before.body.properties.value;tierNames=$tiers;version=$before;api=$api}
    $previous = [Environment]::GetEnvironmentVariable('BYOK_PROMPT_TELEMETRY_BASELINE', 'Process')
    try {
        $env:BYOK_PROMPT_TELEMETRY_BASELINE = [IO.Path]::GetRelativePath($PSScriptRoot, $baselinePath).Replace('\', '/')
        $renderedPath = Join-Path $PackageDirectory 'candidate.json'
        & $BicepExecutable build-params (Join-Path $PSScriptRoot 'prompt-telemetry-candidates.bicepparam') --outfile $renderedPath
        if ($LASTEXITCODE -ne 0) { throw 'Prompt telemetry rendering failed; nothing was applied.' }
    } finally { [Environment]::SetEnvironmentVariable('BYOK_PROMPT_TELEMETRY_BASELINE', $previous, 'Process') }
    $candidate = (Read-ApimTierJson $renderedPath).parameters.policy.value
    Assert-ApimPromptTelemetryUpgrade $before.body.properties.value $candidate $tiers
    $size = [Text.Encoding]::UTF8.GetByteCount($candidate)
    if ($size -gt 131072) { throw 'The prompt telemetry candidate exceeds the conservative 128 KiB review budget.' }
    $forwardPath = Join-Path $PackageDirectory 'copilot-byok-foundry.forward.json'
    $rollbackPath = Join-Path $PackageDirectory 'copilot-byok-foundry.rollback.json'
    Save-ManualPolicyJson $forwardPath @{properties=@{format='xml';value=$candidate}}
    Save-ManualPolicyJson $rollbackPath @{properties=@{format='xml';value=$before.body.properties.value}}
    foreach ($source in $sources) {
        if ((Get-FileHash -LiteralPath $source.path -Algorithm SHA256).Hash -cne $source.sha256) { throw 'Source changed during preparation; prepare a fresh coherent review.' }
    }
    $current = Read-ManualPolicyVersion $context Policy -EncodedXml
    if ($current.body.id -ine $before.body.id) { throw 'The policy recheck returned an unexpected resource.' }
    Assert-ManualPolicyVersion $current $before
    $apiAfter = Read-ManualPolicyVersion $context Api
    if ((Get-ApimTierTextHash (ConvertTo-Json -InputObject $apiAfter.body -Depth 100 -Compress)) -cne
        (Get-ApimTierTextHash (ConvertTo-Json -InputObject $api.body -Depth 100 -Compress))) {
        throw 'API properties changed during preparation; prepare a fresh review.'
    }
    $reviewPath = Join-Path $PackageDirectory 'review.json'
    Save-ManualPolicyJson $reviewPath @{
        version=1;kind='apim-prompt-telemetry-review';status='PreparedNotApplied';preparedUtc=[DateTimeOffset]::UtcNow.ToString('o')
        target=$target;baselineETag=$before.etag;baselinePath=$baselinePath
        baselineSha256=(Get-FileHash -LiteralPath $baselinePath -Algorithm SHA256).Hash
        forward=@{path=$forwardPath;sha256=(Get-FileHash -LiteralPath $forwardPath -Algorithm SHA256).Hash}
        rollback=@{path=$rollbackPath;sha256=(Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash}
        sourceHashes=$sources;tierNames=$tiers;maximumTierValues=$tiers.Count+1;conservativeMaximumSeries=($tiers.Count+1)*3*3*2
        namespace='copilot.byok.prompt';candidateUtf8Bytes=$size
        minimalSupport='Gateway dispatch/upstream-2xx counts and bounded structured attachments; optional untrusted client header. Stock CLI/VS Code client file context remains unknown.'
        scope=@{azureWrites=0;modelRequests=0;subscriptionKeyReads=0;directoryWrites=0;callerFragmentWrites=0;productWrites=0}
        approvalRequired='Exact review SHA, source/request hashes, unchanged API properties and specific ETag; conditional verified PUT only after explicit approval. No automatic apply/retry/rollback.'
        futureIac='After approved publication, merge the prompt telemetry overlay last into reviewed main/focused inputs. Generic defaults stay false.'
    }
    [pscustomobject]@{status='PreparedNotApplied';reviewPath=$reviewPath;reviewSha256=(Get-FileHash -LiteralPath $reviewPath -Algorithm SHA256).Hash
        candidateUtf8Bytes=$size;maximumTierValues=$tiers.Count+1;conservativeMaximumSeries=($tiers.Count+1)*3*3*2;azureWrites=0}
} finally { $context.client.Dispose() }
