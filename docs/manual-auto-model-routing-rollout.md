# Manually roll out the auto-model-routing fragment

This procedure is for an already-approved change to an existing APIM API policy. It intentionally does not provision unrelated infrastructure. Run every step from the repository root, replace every placeholder, and retain the preparation directory until verification and any rollback are complete.

## 1. Prepare an immutable approval package

```powershell
$ErrorActionPreference = 'Stop'
& .\scripts\Use-LocalTools.ps1
. .\scripts\manual-policy-rollout-helpers.ps1
az cloud set --name '<AzureCloud-or-AzureUSGovernment>'
az account set --subscription '<subscription-id>'
if ($LASTEXITCODE -ne 0) { throw 'Unable to select the approved Azure cloud and subscription.' }
$target = New-ManualPolicyTarget -CloudName '<AzureCloud-or-AzureUSGovernment>' -SubscriptionId '<subscription-id>' -ResourceGroup '<resource-group>' -ApimName '<existing-apim-name>' -ApiName '<existing-api-resource-name>' -Provider '<foundry-or-aoai>'
$backupRoot = Join-Path (Get-Location).Path '.azuretmp\policy-rollouts'
$work = New-ManualPolicyBackupDirectory -RepositoryRoot (Get-Location).Path -BackupRoot $backupRoot
$context = New-ManualPolicyArmContext $target
try {
    $service = Read-ManualPolicyVersion $context Service
    $api = Read-ManualPolicyVersion $context Api
    if ($service.status -ne 200 -or $service.body.properties.provisioningState -cne 'Succeeded' -or
        $api.status -ne 200 -or $api.body.properties.subscriptionRequired -ne $true) { throw 'The approved APIM service or API is not ready for a native-key update.' }
    $policyRaw = Read-ManualPolicyVersion $context Policy
    $policyEncoded = Read-ManualPolicyVersion $context Policy -EncodedXml
    if ((Get-ManualPolicyETag $policyRaw.etag) -cne (Get-ManualPolicyETag $policyEncoded.etag)) { throw 'The policy changed between export formats; no deployment is allowed.' }
    $fragment = Read-ManualPolicyVersion $context Fragment -EncodedXml
    Save-ManualPolicyJson (Join-Path $work 'target.json') $target
    Save-ManualPolicyJson (Join-Path $work 'api.before.json') $api
    Save-ManualPolicyJson (Join-Path $work 'policy.before.json') $policyRaw
    [IO.File]::WriteAllText((Join-Path $work 'policy.before.xml'), $policyRaw.body.properties.value, [Text.UTF8Encoding]::new($false))
    Save-ManualPolicyJson (Join-Path $work 'policy.before.encoded.json') $policyEncoded
    Save-ManualPolicyJson (Join-Path $work 'fragment.before.json') $fragment
    $updatedEncoded = New-ManualPolicyRoutingXml $policyEncoded.body.properties.value $target.provider
    [IO.File]::WriteAllText((Join-Path $work 'policy.updated.encoded.xml'), $updatedEncoded, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $work 'policy.updated.xml'), $policyRaw.body.properties.value, [Text.UTF8Encoding]::new($false))
    "Preparation directory: $work"
} finally { $context.client.Dispose() }
```

Review `policy.updated.xml` and the existing-fragment state. Confirm the generated routing extraction is the only intended change before continuing.

## 2. Compile and seal the reviewed package

```powershell
$ErrorActionPreference = 'Stop'
& .\scripts\Use-LocalTools.ps1
. .\scripts\manual-policy-rollout-helpers.ps1
& bicep build .\infra\modules\apim-auto-model-routing.bicep --outfile (Join-Path $work 'routing-fragment.template.json')
if ($LASTEXITCODE -ne 0) { throw 'The frozen routing-fragment template did not compile.' }
$templatePath = Join-Path $work 'routing-fragment.template.json'
$template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json -AsHashtable -Depth 100
$resources = if ($template.resources -is [Collections.IDictionary]) { @($template.resources.Values) } else { @($template.resources) }
$writes = @($resources | Where-Object { -not $_.existing })
$existing = @($resources | Where-Object { $_.existing })
if ($writes.Count -ne 1 -or $existing.Count -ne 1 -or
    $writes[0].type -cne 'Microsoft.ApiManagement/service/policyFragments' -or
    $existing[0].type -cne 'Microsoft.ApiManagement/service' -or
    $writes[0].properties.format -cne 'xml') { throw 'The frozen template must deploy exactly one policy fragment plus its existing APIM parent.' }
if ([string]$template.variables.routingPolicy -notmatch '^<fragment>') { throw 'The frozen template does not contain the reviewed routing fragment.' }
$fragmentSource = [string]$template.variables.routingPolicy
$fragmentPath = Join-Path $work 'routing-fragment.xml'
[IO.File]::WriteAllText($fragmentPath, $fragmentSource, [Text.UTF8Encoding]::new($false))
$encodedBefore = (Get-Content -LiteralPath (Join-Path $work 'policy.before.encoded.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 100)
$expected = New-ManualPolicyRoutingXml $encodedBefore.body.properties.value $target.provider
Assert-ManualPolicyXmlContent (Get-Content -LiteralPath (Join-Path $work 'policy.updated.encoded.xml') -Raw) $expected policies
Save-ManualPolicyJson (Join-Path $work 'routing-fragment.request.json') @{properties=@{format='xml';value=$fragmentSource}}
Save-ManualPolicyJson (Join-Path $work 'policy.updated.request.json') @{properties=@{format='xml';value=(Get-Content -LiteralPath (Join-Path $work 'policy.updated.encoded.xml') -Raw)}}
$manifest = @{version=2;files=[ordered]@{}}
foreach ($name in (Get-ManualPolicyPackageFiles -Version 2)) {
    $manifest.files[$name] = (Get-FileHash -LiteralPath (Join-Path $work $name) -Algorithm SHA256).Hash
}
Save-ManualPolicyJson (Join-Path $work 'manifest.json') $manifest
$approvedManifestSha256 = (Get-FileHash -LiteralPath (Join-Path $work 'manifest.json') -Algorithm SHA256).Hash
Assert-ManualPolicyPackage -Directory $work -ApprovedManifestSha256 $approvedManifestSha256 -RequireXmlVerification | Out-Null
Assert-ManualPolicyBackupPersistence $work
"Approved manifest SHA256: $approvedManifestSha256"
```

Record the manifest hash, review the package, and require an independent approval before publishing.

## 3. Publish the fragment first

```powershell
$ErrorActionPreference = 'Stop'
& .\scripts\Use-LocalTools.ps1
. .\scripts\manual-policy-rollout-helpers.ps1
$work = '<absolute-approved-preparation-directory>'
$approvedManifestSha256 = '<reviewed-manifest-sha256>'
$package = Assert-ManualPolicyPackage -Directory $work -ApprovedManifestSha256 $approvedManifestSha256 -RequireXmlVerification
$target = $package.target
$context = New-ManualPolicyArmContext $target
try {
    $baseline = $package.contents['policy.before.json'] | ConvertFrom-Json -AsHashtable -Depth 100
    $baselineEncoded = $package.contents['policy.before.encoded.json'] | ConvertFrom-Json -AsHashtable -Depth 100
    Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context Policy) $baseline
    Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context Policy -EncodedXml) $baselineEncoded
    $fragmentBefore = $package.contents['fragment.before.json'] | ConvertFrom-Json -AsHashtable -Depth 100
    $liveFragment = Read-ManualPolicyVersion $context Fragment -EncodedXml
    $fragmentRequest = Join-Path $work 'routing-fragment.request.json'
    $fragmentRequestSha = (Get-FileHash -LiteralPath $fragmentRequest -Algorithm SHA256).Hash
    if ($liveFragment.status -eq 404) {
        if ($fragmentBefore.status -ne 404) { throw 'The live policy resource changed; stop and prepare a new package.' }
        $result = az deployment group create --subscription $target.subscriptionId --resource-group $target.resourceGroup --template-file (Join-Path $work 'routing-fragment.template.json') --parameters ('apimName=' + $target.apimName) --only-show-errors
        if ($LASTEXITCODE -ne 0 -or (($result -join "`n") -notmatch 'Succeeded')) { throw 'Routing-fragment deployment did not complete successfully.' }
    } elseif ($liveFragment.status -eq 200) {
        if ($fragmentBefore.status -ne 200) { throw 'The live policy resource changed; stop and prepare a new package.' }
        Assert-ManualPolicyVersion $liveFragment $fragmentBefore
        $null = Write-ManualPolicyVersion -Context $context -Resource Fragment -RequestPath $fragmentRequest -RequestSha256 $fragmentRequestSha -ExpectedETag $liveFragment.etag -ReceiptPath (Join-Path $work 'fragment.write.json') -VerifyReadback
    } else { throw 'Unexpected routing-fragment state; no policy write was sent.' }
    $verifiedFragment = Read-ManualPolicyVersion $context Fragment -EncodedXml
    Assert-ManualPolicyXmlContent $verifiedFragment.body.properties.value $package.contents['routing-fragment.xml'] fragment
    if ($verifiedFragment.status -ne 200 -or $verifiedFragment.body.properties.provisioningState -cne 'Succeeded') { throw 'Routing-fragment publication did not complete successfully.' }
    Save-ManualPolicyJson (Join-Path $work 'fragment.verified.json') $verifiedFragment
} finally { $context.client.Dispose() }
```

Do not continue until the fragment is independently read back as the reviewed XML and reports `Succeeded`.

## 4. Publish the API policy

```powershell
$ErrorActionPreference = 'Stop'
& .\scripts\Use-LocalTools.ps1
. .\scripts\manual-policy-rollout-helpers.ps1
$package = Assert-ManualPolicyPackage -Directory $work -ApprovedManifestSha256 $approvedManifestSha256 -RequireXmlVerification
$context = New-ManualPolicyArmContext $package.target
try {
    $baseline = $package.contents['policy.before.json'] | ConvertFrom-Json -AsHashtable -Depth 100
    $baselineEncoded = $package.contents['policy.before.encoded.json'] | ConvertFrom-Json -AsHashtable -Depth 100
    Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context Policy) $baseline
    Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context Policy -EncodedXml) $baselineEncoded
    $fragmentExpected = Get-Content -LiteralPath (Join-Path $work 'fragment.verified.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 100
    Assert-ManualPolicyVersion (Read-ManualPolicyVersion $context Fragment -EncodedXml) $fragmentExpected
    $requestPath = Join-Path $work 'policy.updated.request.json'
    $null = Write-ManualPolicyVersion -Context $context -Resource Policy -RequestPath $requestPath -RequestSha256 (Get-FileHash -LiteralPath $requestPath -Algorithm SHA256).Hash -ExpectedETag $baseline.etag -ReceiptPath (Join-Path $work 'policy.write.json') -VerifyReadback
} finally { $context.client.Dispose() }
```

The policy write is conditional on the approved baseline ETag and is never retried.

## 5. Conditional rollback

```powershell
$ErrorActionPreference = 'Stop'
& .\scripts\Use-LocalTools.ps1
. .\scripts\manual-policy-rollout-helpers.ps1
$package = Assert-ManualPolicyPackage -Directory $work -ApprovedManifestSha256 $approvedManifestSha256 -RequireXmlVerification
$receiptPath = Join-Path $work 'policy.write.json'
$receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -AsHashtable -Depth 100
if ($receipt.resource -cne 'Policy' -or $receipt.result.status -ne 200 -or
    [string]$receipt.target.apiUrl -cne [string]$package.target.apiUrl -or
    $receipt.requestSha256 -ine (Get-FileHash -LiteralPath (Join-Path $work 'policy.updated.request.json') -Algorithm SHA256).Hash) { throw 'The publication receipt does not belong to the approved policy and target.' }
$publishedETag = if ([string]::IsNullOrWhiteSpace([string]$receipt.result.etag)) {
    $readbackReceipt = Get-Content -LiteralPath ($receiptPath + '.readback.json') -Raw | ConvertFrom-Json -AsHashtable -Depth 100
    Get-ManualPolicyETag $readbackReceipt.verified.etag
} else { Get-ManualPolicyETag $receipt.result.etag }
$context = New-ManualPolicyArmContext $package.target
try {
    $current = Read-ManualPolicyVersion $context Policy -EncodedXml
    if ($current.etag -cne $publishedETag) { throw 'The published policy changed; rollback must not overwrite another change.' }
    Assert-ManualPolicyXmlContent $current.body.properties.value $package.contents['policy.updated.encoded.xml'] policies
    $baselineEncoded = $package.contents['policy.before.encoded.json'] | ConvertFrom-Json -AsHashtable -Depth 100
    $rollbackPath = Join-Path $work 'policy.rollback.request.json'
    if (-not (Test-Path -LiteralPath $rollbackPath)) { Save-ManualPolicyJson $rollbackPath @{properties=@{format='xml';value=$baselineEncoded.body.properties.value}} }
    $null = Write-ManualPolicyVersion -Context $context -Resource Policy -RequestPath $rollbackPath -RequestSha256 (Get-FileHash -LiteralPath $rollbackPath -Algorithm SHA256).Hash -ExpectedETag $publishedETag -ReceiptPath (Join-Path $work 'policy.rollback.json') -VerifyReadback
} finally { $context.client.Dispose() }
```

Rollback restores only the reviewed original policy and only when the published ETag is still current. Inspect receipts instead of retrying an ambiguous PUT.

## 6. Offline verification

```powershell
pwsh -NoProfile -File .\scripts\tests\manual-policy-rollout.Tests.ps1
```
