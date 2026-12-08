#requires -Version 7.4
[CmdletBinding()]
param()

function Save-ManualPolicyJson {
    param([string]$Path, $Value)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Value -Depth 100))
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write($bytes) } finally { $stream.Dispose() }
}

function Get-ManualPolicySha256 {
    param([byte[]]$Bytes)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Read-ManualPolicyXmlDocument {
    param([string]$Xml, [ValidateSet('fragment','policies')][string]$RootName)
    if ([string]::IsNullOrWhiteSpace($Xml)) { throw 'Encoded policy XML is required for verification.' }
    $source = [IO.StringReader]::new($Xml)
    $reader = [Xml.XmlTextReader]::new($source)
    $reader.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $reader.XmlResolver = $null
    # APIM's xml format follows XML 1.0 attribute and line-ending normalization.
    $reader.Normalization = $true
    try {
        $document = [Xml.XmlDocument]::new()
        $document.PreserveWhitespace = $true
        $document.XmlResolver = $null
        $document.Load($reader)
        if ($document.DocumentElement.LocalName -cne $RootName -or $document.DocumentElement.NamespaceURI -cne '') {
            throw 'The encoded policy XML has an unexpected root.'
        }
        return ,$document
    } catch [Xml.XmlException] {
        throw 'Policy verification requires well-formed encoded XML; rawxml exports and DTDs are not accepted.'
    } finally { $reader.Dispose(); $source.Dispose() }
}

function Get-ManualPolicyXmlContent {
    param([string]$Xml, [ValidateSet('fragment','policies')][string]$RootName)
    $document = Read-ManualPolicyXmlDocument $Xml $RootName
    $containers = @('fragment','policies','inbound','backend','outbound','on-error','choose','when','otherwise',
        'return-response','send-request','send-one-way-request','set-header','set-query-parameter',
        'retry','wait','limit-concurrency','trace','emit-metric','llm-emit-token-metric','azure-openai-emit-token-metric')
    foreach ($element in @($document.SelectNodes('//*'))) {
        $structural = $true
        for ($ancestor = $element.ParentNode; $ancestor -is [Xml.XmlElement]; $ancestor = $ancestor.ParentNode) {
            if ($ancestor.NamespaceURI -cne '' -or $ancestor.LocalName -cnotin $containers) {
                $structural = $false
                break
            }
        }
        if (-not $structural) { continue }
        $attributes = @($element.Attributes | Sort-Object -Property NamespaceURI,LocalName,Prefix -CaseSensitive)
        $element.Attributes.RemoveAll()
        foreach ($attribute in $attributes) { $null = $element.Attributes.Append($attribute) }
        if ($element.NamespaceURI -ceq '' -and $element.LocalName -cin $containers) {
            foreach ($child in @($element.ChildNodes)) {
                if ($child.NodeType -eq [Xml.XmlNodeType]::Whitespace) { $null = $element.RemoveChild($child) }
            }
        }
    }
    foreach ($child in @($document.ChildNodes)) {
        if ($child.NodeType -in @([Xml.XmlNodeType]::Whitespace,[Xml.XmlNodeType]::XmlDeclaration)) {
            $null = $document.RemoveChild($child)
        }
    }
    $document.OuterXml
}

function Assert-ManualPolicyXmlContent {
    param([string]$ActualXml, [string]$ExpectedXml, [ValidateSet('fragment','policies')][string]$RootName)
    if ((Get-ManualPolicyXmlContent $ActualXml $RootName) -cne (Get-ManualPolicyXmlContent $ExpectedXml $RootName)) {
        throw 'XML readback differs from the reviewed policy content; stop without weakening verification.'
    }
}

function New-ManualPolicyRoutingXml {
    param([string]$OriginalXml, [ValidateSet('foundry','aoai')][string]$Provider)
    $document = Read-ManualPolicyXmlDocument $OriginalXml policies
    $starts = @($document.SelectNodes('/policies/inbound/set-variable[@name="autoDecision" and @value="none"]'))
    if ($starts.Count -ne 1 -or $document.SelectNodes('//include-fragment[@fragment-id="byok-auto-model-routing"]').Count) {
        throw 'Expected exactly one original inline router and no routing include in the encoded baseline.'
    }
    $start = $starts[0]
    $node = $start
    $remove = [Collections.Generic.List[Xml.XmlNode]]::new()
    foreach ($name in @('autoDecision','autoRouteReason','autoTextLength','autoLengthBand','autoIsCoding','isAutoRoute')) {
        if ($null -eq $node -or $node.LocalName -cne 'set-variable' -or $node.GetAttribute('name') -cne $name) {
            throw 'The encoded inline-router initialization differs from the reviewed extraction shape.'
        }
        $remove.Add($node)
        $node = $node.NextSibling
        while ($node -and $node.NodeType -in @([Xml.XmlNodeType]::Whitespace,[Xml.XmlNodeType]::Comment)) {
            $remove.Add($node)
            $node = $node.NextSibling
        }
    }
    if ($null -eq $node -or $node.LocalName -cne 'choose' -or
        $node.SelectNodes('./when').Count -ne 1 -or
        $node.SelectSingleNode('./when').GetAttribute('condition') -cne '@((bool)context.Variables["isAutoRoute"])') {
        throw 'The encoded routing choose block differs from the reviewed extraction shape.'
    }
    $remove.Add($node)
    $settings = [ordered]@{
        autoRouteClassifierBackend = $Provider
        autoRouteClassifierAudience = '{{' + $Provider + '-mi-audience}}'
        autoRouteClassifierBaseUrl = '{{' + $Provider + '-private-base-url}}'
    }
    foreach ($name in $settings.Keys) {
        $variable = $document.CreateElement('set-variable')
        $variable.SetAttribute('name', $name)
        $variable.SetAttribute('value', $settings[$name])
        $null = $start.ParentNode.InsertBefore($variable, $start)
    }
    $include = $document.CreateElement('include-fragment')
    $include.SetAttribute('fragment-id', 'byok-auto-model-routing')
    $null = $start.ParentNode.InsertBefore($include, $start)
    foreach ($old in $remove) { $null = $old.ParentNode.RemoveChild($old) }
    $document.OuterXml
}

function New-ManualPolicyServiceTarget {
    param(
        [string]$CloudName, [guid]$SubscriptionId, [string]$ResourceGroup,
        [string]$ApimName
    )
    if ($CloudName -cnotin @('AzureCloud','AzureUSGovernment') -or $SubscriptionId -eq [guid]::Empty -or
        @($ResourceGroup,$ApimName | Where-Object { [string]::IsNullOrWhiteSpace($_) -or $_ -match '[<>\r\n/\\?#]' }).Count) {
        throw 'Set and review the exact customer target and provider first.'
    }
    $arm = if ($CloudName -ceq 'AzureCloud') { 'https://management.azure.com' } else { 'https://management.usgovcloudapi.net' }
    $serviceUrl = $arm + '/subscriptions/' + $SubscriptionId.ToString() + '/resourceGroups/' + [uri]::EscapeDataString($ResourceGroup) +
        '/providers/Microsoft.ApiManagement/service/' + [uri]::EscapeDataString($ApimName)
    [ordered]@{
        cloudName = $CloudName; subscriptionId = $SubscriptionId.ToString(); resourceGroup = $ResourceGroup
        apimName = $ApimName; arm = $arm; serviceUrl = $serviceUrl
    }
}

function New-ManualPolicyTarget {
    param(
        [string]$CloudName, [guid]$SubscriptionId, [string]$ResourceGroup,
        [string]$ApimName, [string]$ApiName, [string]$Provider
    )
    if ($Provider -cnotin @('foundry','aoai') -or [string]::IsNullOrWhiteSpace($ApiName) -or $ApiName -match '[<>\r\n/\\?#]') {
        throw 'Set and review the exact customer target and provider first.'
    }
    $service = New-ManualPolicyServiceTarget $CloudName $SubscriptionId $ResourceGroup $ApimName
    $apiUrl = $service.serviceUrl + '/apis/' + [uri]::EscapeDataString($ApiName)
    [ordered]@{
        cloudName = $service.cloudName; subscriptionId = $service.subscriptionId; resourceGroup = $ResourceGroup
        apimName = $ApimName; apiName = $ApiName; provider = $Provider; arm = $service.arm; serviceUrl = $service.serviceUrl
        apiUrl = $apiUrl
        policyUrl = $apiUrl + '/policies/policy?api-version=2024-05-01'
        fragmentUrl = $service.serviceUrl + '/policyFragments/byok-auto-model-routing?api-version=2024-05-01'
    }
}

function New-ManualPolicyArmContext {
    param($Target)
    New-ManualPolicyAzureContext $Target -Audience ARM
}

function New-ManualPolicyAzureContext {
    param($Target, [ValidateSet('ARM','LogAnalytics', IgnoreCase = $false)][string]$Audience = 'ARM')
    $resource = if ($Audience -ceq 'ARM') { $Target.arm } else {
        switch -CaseSensitive ($Target.cloudName) {
            'AzureCloud' { 'https://api.loganalytics.io' }
            'AzureUSGovernment' { 'https://api.loganalytics.us' }
            default { throw 'Unsupported Log Analytics cloud.' }
        }
    }
    $accountText = az account show --subscription $Target.subscriptionId --only-show-errors -o json
    if ($LASTEXITCODE -ne 0) { throw 'Cannot verify the approved Azure subscription context.' }
    $account = ($accountText -join "`n") | ConvertFrom-Json -AsHashtable
    if ($account.id -ine $Target.subscriptionId -or $account.environmentName -cne $Target.cloudName -or $account.state -cne 'Enabled') {
        throw 'Azure CLI context does not match the approved cloud and subscription.'
    }
    $tokenText = az account get-access-token --subscription $Target.subscriptionId --resource $resource --only-show-errors -o json
    if ($LASTEXITCODE -ne 0) { throw "$Audience token acquisition failed; no service request was sent." }
    $token = ($tokenText -join "`n") | ConvertFrom-Json -AsHashtable
    if ([string]::IsNullOrWhiteSpace($token.accessToken)) { throw "$Audience token acquisition returned no access token." }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds(60)
    $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token.accessToken)
    $client.DefaultRequestHeaders.Accept.ParseAdd('application/json')
    $token = $null
    $tokenText = $null
    $context = @{target = $Target; client = $client}
    if ($Audience -ceq 'LogAnalytics') { $context['queryEndpoint'] = $resource }
    $context
}

function Get-ManualPolicyETag {
    param([string]$ETag)
    if ([string]::IsNullOrWhiteSpace($ETag) -or $ETag -ceq '*') { throw 'A specific resource ETag is required; wildcard or missing ETags are forbidden.' }
    [Net.Http.Headers.EntityTagHeaderValue]::Parse($ETag).ToString()
}

function Invoke-ManualPolicyArm {
    param(
        $Context, [ValidateSet('GET','PUT')][string]$Method,
        [ValidateSet('Service','Api','Policy','Fragment')][string]$Resource,
        [string]$ETag = '', [byte[]]$Body = $null, [switch]$EncodedXml
    )
    $target = $Context.target
    $url = switch ($Resource) {
        'Service' { $target.serviceUrl + '?api-version=2024-05-01' }
        'Api' { $target.apiUrl + '?api-version=2024-05-01' }
        'Policy' { $target.policyUrl + $(if ($Method -ceq 'GET') { '&format=' + $(if ($EncodedXml) { 'xml' } else { 'rawxml' }) } else { '' }) }
        'Fragment' { $target.fragmentUrl + $(if ($Method -ceq 'GET') { '&format=xml' } else { '' }) }
    }
    if ($Method -ceq 'PUT' -and ($Resource -cnotin @('Policy','Fragment') -or $null -eq $Body)) {
        throw 'Only an approved existing API policy or routing fragment may be updated.'
    }
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), $url)
    try {
        if ($Method -ceq 'PUT') {
            $request.Headers.IfMatch.Add([Net.Http.Headers.EntityTagHeaderValue]::Parse((Get-ManualPolicyETag $ETag)))
            $request.Content = [Net.Http.ByteArrayContent]::new($Body)
            $request.Content.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json; charset=utf-8')
        }
        $response = $Context.client.SendAsync($request).GetAwaiter().GetResult()
        try {
            $status = [int]$response.StatusCode
            if ($status -eq 412) { throw 'ARM precondition failed (HTTP 412). The resource changed; no write was retried.' }
            if ($status -cnotin @(200,201,404) -or ($Method -ceq 'GET' -and $status -eq 201) -or
                ($status -eq 404 -and ($Method -cne 'GET' -or $Resource -cne 'Fragment'))) {
                throw ('ARM ' + $Method + ' ' + $Resource + ' failed with HTTP ' + $status + '; raw response suppressed and no write retried.')
            }
            $bodyValue = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable -Depth 100
            if ($status -eq 404 -and $bodyValue.error.code -cnotin @('ResourceNotFound','NotFound','EntityNotFound')) {
                throw 'Routing-fragment absence could not be verified.'
            }
            @{status = $status; body = $bodyValue; etag = [string]$response.Headers.ETag}
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Read-ManualPolicyVersion {
    param($Context, [ValidateSet('Service','Api','Policy','Fragment')][string]$Resource, [switch]$EncodedXml)
    $version = Invoke-ManualPolicyArm $Context GET $Resource -EncodedXml:$EncodedXml
    if ($Resource -cin @('Policy','Fragment') -and $version.status -eq 200) {
        $version.etag = Get-ManualPolicyETag $version.etag
        if ([string]::IsNullOrWhiteSpace($version.body.properties.value)) { throw 'A policy resource returned no content.' }
    }
    $version
}

function Assert-ManualPolicyVersion {
    param($Current, $Expected)
    if ($Current.status -ne $Expected.status -or
        ($Expected.status -eq 200 -and ($Current.etag -cne $Expected.etag -or
        $Current.body.properties.value -cne $Expected.body.properties.value))) {
        throw 'The live policy resource changed. Stop, export and obtain approval again.'
    }
}

function Write-ManualPolicyVersion {
    param(
        $Context, [ValidateSet('Policy','Fragment')][string]$Resource,
        [string]$RequestPath, [string]$RequestSha256, [string]$ExpectedETag, [string]$ReceiptPath,
        [switch]$VerifyReadback, [ValidateRange(1,13)][int]$ReadbackAttempts = 13
    )
    $etag = Get-ManualPolicyETag $ExpectedETag
    $bytes = [IO.File]::ReadAllBytes($RequestPath)
    if ($RequestSha256 -notmatch '\A[0-9a-fA-F]{64}\z' -or (Get-ManualPolicySha256 $bytes) -ine $RequestSha256) {
        throw 'The approved request changed; no policy update was sent.'
    }
    $requested = $null
    $rootName = if ($Resource -ceq 'Fragment') { 'fragment' } else { 'policies' }
    if ($VerifyReadback) {
        $requested = [Text.UTF8Encoding]::new($false, $true).GetString($bytes) | ConvertFrom-Json -AsHashtable -Depth 100 -ErrorAction Stop
        if ($requested.properties.format -cne 'xml') { throw 'Verified publication requires a reviewed encoded-XML request.' }
        $null = Read-ManualPolicyXmlDocument $requested.properties.value $rootName
    }
    $attempt = @{resource = $Resource; target = $Context.target; expectedETag = $etag; requestSha256 = $RequestSha256}
    if ((Test-Path -LiteralPath $ReceiptPath) -or (Test-Path -LiteralPath ($ReceiptPath + '.attempt.json')) -or
        (Test-Path -LiteralPath ($ReceiptPath + '.readback.json'))) {
        throw 'A write receipt or attempt already exists; inspect state instead of retrying.'
    }
    Save-ManualPolicyJson ($ReceiptPath + '.attempt.json') $attempt
    $response = Invoke-ManualPolicyArm $Context PUT $Resource -ETag $etag -Body $bytes
    $receipt = @{resource = $Resource; target = $Context.target; expectedETag = $etag; requestSha256 = $RequestSha256; result = $response}
    Save-ManualPolicyJson $ReceiptPath $receipt
    if ($VerifyReadback) {
        $publishedETag = if ([string]::IsNullOrWhiteSpace($response.etag)) { '' } else { Get-ManualPolicyETag $response.etag }
        $url = if ($Resource -ceq 'Fragment') { $Context.target.fragmentUrl } else { $Context.target.policyUrl }
        for ($read = 1; $read -le $ReadbackAttempts; $read++) {
            $after = Read-ManualPolicyVersion $Context $Resource -EncodedXml
            Save-ManualPolicyJson ($ReceiptPath + '.observation-' + $read.ToString('D2') + '.json') @{
                observedUtc=[DateTimeOffset]::UtcNow.ToString('o');resource=$Resource;target=$Context.target;result=$after
            }
            if ($after.status -ne 200 -or $after.body.id -ine ([uri]$url).AbsolutePath) {
                throw 'Verified publication readback has an unexpected status or resource ID; no write was retried.'
            }
            if ($publishedETag -and $after.etag -cne $etag -and $after.etag -cne $publishedETag) {
                throw 'Verified publication readback has an unexpected ETag; no write was retried.'
            }
            $hasState = $after.body.properties.Contains('provisioningState')
            $state = if ($hasState) { $after.body.properties.provisioningState } else { 'NotProvided' }
            if ($hasState -and $state -cnotin @('Succeeded','Accepted','Creating','Updating','InProgress')) {
                throw ('Verified publication readback has an unexpected provisioning state: ' + $state + '; no write was retried.')
            }
            if ($after.etag -cne $etag -and (-not $hasState -or $state -ceq 'Succeeded')) {
                if ($requested.properties.Contains('description') -and $after.body.properties.description -cne $requested.properties.description) {
                    throw 'Verified publication readback has an unexpected description; no write was retried.'
                }
                Assert-ManualPolicyXmlContent $after.body.properties.value $requested.properties.value $rootName
                Save-ManualPolicyJson ($ReceiptPath + '.readback.json') @{
                    resource=$Resource;target=$Context.target;expectedETag=$etag;requestSha256=$RequestSha256
                    responseETagMissing=([string]::IsNullOrEmpty($publishedETag));readbackAttempts=$read;verified=$after
                }
                if (-not $publishedETag) { Write-Information 'PUT response omitted its ETag; exact independent GET content and a specific new ETag were verified and recorded.' -InformationAction Continue }
                return $after
            }
            if ($read -eq $ReadbackAttempts) {
                throw ('Verified publication did not converge after ' + $read + ' independent GETs; last ETag ' + $after.etag +
                    ', provisioning state ' + $state + '. Inspect the saved observations; no write was retried.')
            }
            Write-Information 'Publication is not yet verified; waiting five seconds before another GET. No PUT will be retried.' -InformationAction Continue
            Start-Sleep -Seconds 5
        }
    }
    $response.etag = Get-ManualPolicyETag $response.etag
    $response
}

function New-ManualPolicyBackupDirectory {
    param([string]$RepositoryRoot, [string]$BackupRoot, [string[]]$Extensions=@('json','xml','txt'))
    if (-not [IO.Path]::IsPathFullyQualified($BackupRoot)) { throw 'Choose an explicit, durable absolute backup directory.' }
    $root = [IO.Path]::GetFullPath($RepositoryRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $backup = [IO.Path]::GetFullPath($BackupRoot)
    if ($backup.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
        $backup.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        Push-Location $root
        try {
            foreach ($extension in $Extensions) {
                git --no-pager check-ignore --quiet --no-index -- (Join-Path $backup ('private-backup.' + $extension))
                if ($LASTEXITCODE -ne 0) { throw 'Backup files inside the checkout must all be Git-ignored.' }
            }
        } finally { Pop-Location }
    }
    $directory = Join-Path $backup ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $directory -ErrorAction Stop
    $directory
}

function Get-ManualPolicyPackageFiles {
    param([ValidateSet(1,2)][int]$Version = 2)
    $names = @('target.json','api.before.json','policy.before.json','policy.before.xml','fragment.before.json',
        'policy.updated.xml','policy.updated.request.json','routing-fragment.xml','routing-fragment.template.json','routing-fragment.request.json')
    if ($Version -eq 2) { $names += @('policy.before.encoded.json','policy.updated.encoded.xml') }
    $names
}

function Assert-ManualPolicyPackage {
    param([string]$Directory, [string]$ApprovedManifestSha256, [switch]$RequireXmlVerification)
    $manifestBytes = [IO.File]::ReadAllBytes((Join-Path $Directory 'manifest.json'))
    if ($ApprovedManifestSha256 -notmatch '\A[0-9a-fA-F]{64}\z' -or
        (Get-ManualPolicySha256 $manifestBytes) -ine $ApprovedManifestSha256) { throw 'The package manifest is not the explicitly approved version.' }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $manifest = $utf8.GetString($manifestBytes) | ConvertFrom-Json -AsHashtable -Depth 100
    if ($manifest.version -notin @(1,2)) { throw 'The approved package version is unsupported.' }
    if ($RequireXmlVerification -and $manifest.version -ne 2) {
        throw 'An XML-verification package is required; prepare and approve a new version-2 package before any write.'
    }
    $names = @(Get-ManualPolicyPackageFiles -Version $manifest.version)
    if ($manifest.files -isnot [Collections.IDictionary] -or $manifest.files.Count -ne $names.Count) {
        throw 'The approved package inventory is invalid.'
    }
    $contents = @{}
    foreach ($name in $names) {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $Directory $name))
        if (-not $manifest.files.Contains($name) -or $manifest.files[$name] -notmatch '\A[0-9a-fA-F]{64}\z' -or
            (Get-ManualPolicySha256 $bytes) -ine $manifest.files[$name]) { throw ('An approved package file changed: ' + $name) }
        $contents[$name] = $utf8.GetString($bytes)
    }
    $storedTarget = $contents['target.json'] | ConvertFrom-Json -AsHashtable
    $target = New-ManualPolicyTarget -CloudName $storedTarget.cloudName -SubscriptionId $storedTarget.subscriptionId `
        -ResourceGroup $storedTarget.resourceGroup -ApimName $storedTarget.apimName -ApiName $storedTarget.apiName -Provider $storedTarget.provider
    if (($target | ConvertTo-Json -Compress) -cne ($storedTarget | ConvertTo-Json -Compress)) { throw 'The approved target is inconsistent.' }
    if ($manifest.version -eq 2) {
        $rawBefore = $contents['policy.before.json'] | ConvertFrom-Json -AsHashtable -Depth 100
        $encodedBefore = $contents['policy.before.encoded.json'] | ConvertFrom-Json -AsHashtable -Depth 100
        if ($rawBefore.status -ne 200 -or $encodedBefore.status -ne 200 -or
            (Get-ManualPolicyETag $rawBefore.etag) -cne (Get-ManualPolicyETag $encodedBefore.etag)) {
            throw 'The encoded and raw policy backups are not the same baseline version.'
        }
        $expected = New-ManualPolicyRoutingXml $encodedBefore.body.properties.value $target.provider
        Assert-ManualPolicyXmlContent $contents['policy.updated.encoded.xml'] $expected policies
    }
    @{manifest = $manifest; contents = $contents; target = $target}
}

function Assert-ManualPolicyBackupPersistence {
    param([string]$Directory)
    $manifest = Get-Content -LiteralPath (Join-Path $Directory 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
    $names = @('manifest.json') + @(Get-ManualPolicyPackageFiles -Version $manifest.version)
    $checks = @($names | ForEach-Object {
        $path = Join-Path $Directory $_
        @{path = $path; hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash}
    })
    $json = (ConvertTo-Json -InputObject $checks -Compress).Replace("'", "''")
    $code = '$ErrorActionPreference="Stop"; $files=''' + $json + '''|ConvertFrom-Json; foreach($file in $files){if((Get-FileHash -LiteralPath $file.path -Algorithm SHA256).Hash -cne $file.hash){throw "Backup hash mismatch."}}'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    $executable = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
    & $executable -NoProfile -NonInteractive -EncodedCommand $encoded
    if ($LASTEXITCODE -ne 0) { throw 'Backups cannot be verified from a fresh PowerShell process; do not deploy.' }
}
