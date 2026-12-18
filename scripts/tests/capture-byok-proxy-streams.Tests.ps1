#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$capturePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../capture-byok-proxy-streams.ps1'))
. $capturePath -DefinitionsOnly
$readArmDefinition = (Get-Command Read-ControlArm).ScriptBlock
$endpointAddressDefinition = (Get-Command Get-ControlPrivateEndpointAddress).ScriptBlock
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($capturePath, [ref]$null, [ref]$errors)
if ($errors.Count) { throw 'Capture helper failed syntax validation.' }
$main = [scriptblock]::Create([string]::Join("`n", @($ast.EndBlock.Statements | Where-Object {
    $_ -isnot [Management.Automation.Language.FunctionDefinitionAst]
} | ForEach-Object { $_.Extent.Text })))
$checks = 0

function Assert-Capture {
    param([bool]$Condition, [string]$Name)
    if (-not $Condition) { throw ('Capture regression failed: ' + $Name) }
    $script:checks++
}

function Assert-CaptureRejects {
    param([scriptblock]$Action, [string]$Name)
    $rejected = $false
    try { $null = & $Action } catch [InvalidOperationException] { $rejected = $true }
    Assert-Capture $rejected $Name
}

$terminal = "data: {`"type`":`"response.completed`",`"response`":{`"id`":`"PRIVATE_ID`",`"status`":`"completed`"}}`n`ndata: [DONE]`n`n"
$summary = Get-SafeSseSummary $terminal
Assert-Capture ($summary.frameCount -eq 2 -and $summary.completedFrameObserved -and $summary.doneAfterCompletedFrame) 'terminal ordering'
Assert-Capture (($summary | ConvertTo-Json -Depth 8) -notmatch 'PRIVATE_ID') 'response identifier redaction'
$summary = Get-SafeSseSummary "data: {`"type`":`"response.output_text.delta`",`"delta`":`"[DONE] PRIVATE_TEXT`"}`n`n"
Assert-Capture (-not $summary.doneMarkerObserved -and $summary.frames[0].dataKind -ceq 'object') 'marker inside JSON content'
Assert-Capture (($summary | ConvertTo-Json -Depth 8) -notmatch 'PRIVATE_TEXT|\[DONE\]') 'content redaction'
$summary = Get-SafeSseSummary ([char]0xFEFF + "event: PRIVATE_EVENT`rdata: {`rdata: `"type`":`"PRIVATE_TYPE`",`rdata: `"delta`":`"PRIVATE_TEXT`"}`r`r")
Assert-Capture ($summary.frames[0].dataKind -ceq 'object' -and $summary.frames[0].event -ceq '[redacted-unknown-type]') 'BOM and multiline data'
Assert-Capture (($summary | ConvertTo-Json -Depth 8) -notmatch 'PRIVATE_') 'unknown event redaction'
$summary = Get-SafeSseSummary "data: [1,2]`n`ndata: PRIVATE_INVALID`n`ndata: {`"type`":`"response.completed`",`"response`":{`"status`":`"completed`"}}"
Assert-Capture ($summary.frames[0].dataKind -ceq 'array' -and $summary.frames[1].dataKind -ceq 'invalid-json' -and -not $summary.completedFrameObserved) 'malformed and unfinished frames'
Assert-Capture ((Get-SafeSseSummary '').frameCount -eq 0) 'empty stream'
Assert-Capture (-not (Get-SafeSseSummary "data: {`"type`":`"response.incomplete`",`"response`":{`"status`":`"incomplete`"}}`n`n").completedFrameObserved) 'incomplete is not completed'
Assert-Capture ((Get-SafeSseSummary ('x' * 1048576)).frameCount -eq 0) 'exact character limit'
Assert-CaptureRejects { Get-SafeSseSummary ('x' * 1048577) } 'over character limit'
$maximumFrames = "data: [DONE]`n`n" * 1024
Assert-Capture ((Get-SafeSseSummary $maximumFrames).frameCount -eq 1024) 'exact frame limit'
Assert-CaptureRejects { Get-SafeSseSummary ($maximumFrames + "data: [DONE]`n`n") } 'over blank-line frame limit'
Assert-CaptureRejects { Get-SafeSseSummary ($maximumFrames + 'data: [DONE]') } 'over EOF frame limit'

$SubscriptionId = [guid]::NewGuid()
$TenantId = [guid]::NewGuid()
$baseId = '/subscriptions/' + $SubscriptionId.ToString() + '/resourceGroups/fixture-group/providers/'
$backendId = $baseId + 'Microsoft.CognitiveServices/accounts/fixture-account'
$endpointId = $baseId + 'Microsoft.Network/privateEndpoints/fixture-endpoint'
$privateAddress = [Net.IPAddress]::new([byte[]]@(10, 0, 0, 1))
$publicAddress = [Net.IPAddress]::new([byte[]]@(192, 0, 2, 1))
Assert-Capture ((ConvertTo-ControlPrivateAddress @($privateAddress.ToString(), $privateAddress.ToString())).Equals($privateAddress)) 'duplicate equivalent private addresses'
Assert-CaptureRejects { ConvertTo-ControlPrivateAddress @() } 'missing address'
Assert-CaptureRejects { ConvertTo-ControlPrivateAddress @($publicAddress.ToString()) } 'public address'
Assert-CaptureRejects { ConvertTo-ControlPrivateAddress @($privateAddress.ToString(), [Net.IPAddress]::Loopback.ToString()) } 'ambiguous addresses'
Assert-CaptureRejects { ConvertTo-ControlPrivateAddress @([Net.IPAddress]::IPv6Loopback.ToString()) } 'unsupported address family'
Assert-ControlResourceId $backendId $SubscriptionId 'Microsoft.CognitiveServices/accounts'
Assert-CaptureRejects { Assert-ControlResourceId $backendId ([guid]::NewGuid()) 'Microsoft.CognitiveServices/accounts' } 'cross-subscription binding'
Assert-CaptureRejects { Assert-ControlResourceId $backendId $SubscriptionId 'Microsoft.Network/privateEndpoints' } 'wrong resource type'
Assert-CaptureRejects { Get-ControlHttpsUri 'http://proxy.example.invalid/' '.example.invalid' } 'insecure URI'
Assert-CaptureRejects { Get-ControlHttpsUri 'https://user@proxy.example.invalid/' '.example.invalid' } 'userinfo URI'
Assert-CaptureRejects { Get-ControlHttpsUri 'https://proxy.example.invalid/?private=true' '.example.invalid' } 'query URI'
Assert-CaptureRejects { Get-ControlHttpsUri 'https://proxy.example.invalid/#private' '.example.invalid' } 'fragment URI'
Assert-CaptureRejects { Get-ControlHttpsUri 'https://proxy.example.invalid:8443/' '.example.invalid' } 'unexpected port'
Assert-CaptureRejects { Get-ControlHttpsUri 'https://proxy.example.invalid/' '.azure-api.us' } 'wrong cloud domain'
Assert-CaptureRejects { Register-ControlCredentialMask '' } 'absent credential'
Assert-CaptureRejects { Register-ControlCredentialMask '<APIM_SUBSCRIPTION_KEY>' } 'placeholder credential'
Assert-CaptureRejects { Register-ControlCredentialMask "fixture`nkey" } 'newline credential'
Assert-CaptureRejects { & $readArmDefinition 'https://management.usgovcloudapi.net' '/unapproved/listSecrets' '2024-05-01' '@' post } 'unapproved secret read'

$script:ControlReadTrace = [Collections.Generic.List[object]]::new()
foreach ($shape in @(
    @{ text = '{"value":"PRIVATE_VALUE"}'; kind = 'object' },
    @{ text = '"PRIVATE_VALUE"'; kind = 'string' },
    @{ text = '["PRIVATE_VALUE"]'; kind = 'array' }
)) {
    $value = ConvertFrom-ControlAzureResult @{ exitCode = 0; stdout = $shape.text; stderr = '' } 'fixture-read'
    $last = $script:ControlReadTrace[$script:ControlReadTrace.Count - 1]
    Assert-Capture ($last.jsonKind -ceq $shape.kind -and $last.parseStatus -ceq 'parsed') ('raw JSON shape: ' + $shape.kind)
}
Assert-CaptureRejects { ConvertFrom-ControlAzureResult @{exitCode=0;stdout='PRIVATE_INVALID_OUTPUT';stderr='PRIVATE_ERROR'} 'fixture-read' } 'invalid raw output rejects'
Assert-Capture ($script:ControlReadTrace[-1].parseStatus -ceq 'not-json') 'invalid JSON phase is precise'
Assert-CaptureRejects { ConvertFrom-ControlAzureResult @{exitCode=1;stdout='';stderr='AuthorizationFailed PRIVATE_RESOURCE'} 'fixture-read' } 'native command failure rejects'
Assert-Capture ($script:ControlReadTrace[-1].parseStatus -ceq 'command-failed' -and $script:ControlReadTrace[-1].failureKinds -ccontains 'AuthorizationFailed') 'native failure classification'
Assert-Capture (($script:ControlReadTrace | ConvertTo-Json -Depth 6) -notmatch 'PRIVATE_') 'raw diagnostics do not expose native data'

& {
    param($Reader)
    $observed = @{ arguments = $null }
    function Invoke-ControlAzureRead {
        param([string[]]$Arguments)
        $observed.arguments = $Arguments
        $stdout = if ($Arguments -ccontains 'Accept=application/json') {
            '"<policies>PRIVATE_POLICY</policies>"'
        } else {
            '<policies>PRIVATE_POLICY</policies>'
        }
        ConvertFrom-ControlAzureResult @{ exitCode = 0; stdout = $stdout; stderr = '' } 'api-policy'
    }
    $policyId = $baseId + 'Microsoft.ApiManagement/service/fixture-apim/apis/byok-openai/policies/policy'
    $value = & $Reader 'https://management.usgovcloudapi.net' $policyId '2022-08-01' properties.value
    $headerIndex = [Array]::IndexOf($observed.arguments, '--headers')
    $queryIndex = [Array]::IndexOf($observed.arguments, '--query')
    Assert-Capture ($headerIndex -ge 0 -and $observed.arguments[$headerIndex + 1] -ceq 'Accept=application/json') 'ARM policy reads explicitly negotiate JSON'
    Assert-Capture ($queryIndex -ge 0 -and $observed.arguments[$queryIndex + 1] -ceq 'properties.value') 'JSON negotiation preserves policy projection'
    Assert-Capture ($value -ceq '<policies>PRIVATE_POLICY</policies>' -and $script:ControlReadTrace[-1].parseStatus -ceq 'parsed') 'negotiated JSON preserves the policy string'
    Assert-Capture (($script:ControlReadTrace | ConvertTo-Json -Depth 6) -notmatch 'PRIVATE_') 'policy negotiation diagnostics withhold policy content'
} $readArmDefinition

& {
    param($Resolver)
    $interfaceId = $baseId + 'Microsoft.Network/networkInterfaces/fixture-interface'
    $state = @{}
    $script:ControlEndpointShapes = [Collections.Generic.List[object]]::new()
    function Read-ControlArm {
        param($Arm, $ResourceId, $ApiVersion, $Query = '@', $Method = 'get')
        Assert-Capture ($Method -ceq 'get') 'endpoint discovery is read-only'
        if ($ResourceId -ceq $endpointId) {
            $state.endpointReads++
            Assert-Capture ($Query.Contains('properties.networkInterfaces[].id')) 'endpoint discovery selects attached interfaces'
            return @{ links = @($state.resourceId); interfaces = $state.interfaces; dns = $state.dns }
        }
        if ($ResourceId -ceq $interfaceId) {
            $state.interfaceReads++
            Assert-Capture ($Query.Contains('properties.privateEndpoint.id') -and $Query.Contains('properties.ipConfigurations[].properties.privateIPAddress')) 'interface read verifies ownership and assigned addresses'
            $configurations = if ($state.ContainsKey('configurations')) { $state.configurations } else { @($state.addresses | ForEach-Object {
                @{ address = $_; fqdns = @('backend.example.invalid', '*.example.invalid') }
            }) }
            return @{ endpoint = $state.interfaceOwner; addresses = $state.addresses; configurations = $configurations }
        }
        throw 'Unexpected private endpoint fixture read.'
    }
    foreach ($case in @('dns-absent', 'dns-ambiguous', 'duplicate-address', 'pending-endpoint', 'wrong-resource', 'no-interface', 'two-interfaces', 'foreign-interface', 'wrong-interface-type', 'wrong-interface-owner', 'no-address', 'ambiguous-address', 'public-address', 'ipv6-address')) {
        $state = @{
            resourceId = $backendId; interfaceOwner = $endpointId
            interfaces = @($interfaceId); addresses = @($privateAddress.ToString())
            dns = @(); endpointReads = 0; interfaceReads = 0
        }
        $status = 'Approved'
        switch ($case) {
            'dns-ambiguous' { $state.dns = @(@{ ipAddresses = @($privateAddress.ToString(), $publicAddress.ToString()) }) }
            'duplicate-address' { $state.addresses += $privateAddress.ToString() }
            'pending-endpoint' { $status = 'Pending' }
            'wrong-resource' { $state.resourceId = $baseId + 'Microsoft.CognitiveServices/accounts/wrong-account' }
            'no-interface' { $state.interfaces = @() }
            'two-interfaces' { $state.interfaces += $interfaceId }
            'foreign-interface' { $state.interfaces = @($interfaceId.Replace($SubscriptionId.ToString(), [guid]::NewGuid().ToString())) }
            'wrong-interface-type' { $state.interfaces = @($endpointId) }
            'wrong-interface-owner' { $state.interfaceOwner = $baseId + 'Microsoft.Network/privateEndpoints/wrong-endpoint' }
            'no-address' { $state.addresses = @() }
            'ambiguous-address' { $state.addresses += [Net.IPAddress]::Loopback.ToString() }
            'public-address' { $state.addresses = @($publicAddress.ToString()) }
            'ipv6-address' { $state.addresses = @([Net.IPAddress]::IPv6Loopback.ToString()) }
        }
        $shapeCount = $script:ControlEndpointShapes.Count
        $resource = @{ properties = @{ privateEndpointConnections = @(@{ properties = @{
            privateLinkServiceConnectionState = @{ status = $status }; privateEndpoint = @{ id = $endpointId }
        } }) } }
        if ($case -cin @('dns-absent', 'dns-ambiguous', 'duplicate-address')) {
            $address = & $Resolver 'https://management.usgovcloudapi.net' $SubscriptionId $backendId $resource 'backend.example.invalid'
            Assert-Capture ($address.Equals($privateAddress) -and $state.endpointReads -eq 1 -and $state.interfaceReads -eq 1) ('owned interface address: ' + $case)
        } else {
            Assert-CaptureRejects { & $Resolver 'https://management.usgovcloudapi.net' $SubscriptionId $backendId $resource 'backend.example.invalid' } ('unsafe endpoint discovery: ' + $case)
        }
        if ($case -cin @('dns-absent', 'dns-ambiguous', 'duplicate-address', 'no-address', 'ambiguous-address', 'public-address', 'ipv6-address')) {
            Assert-Capture ($script:ControlEndpointShapes.Count -eq $shapeCount + 1) ('shape retained before address validation: ' + $case)
            $shape = $script:ControlEndpointShapes[-1]
            Assert-Capture ($shape.interfaceUniqueAddressCount -eq @($state.addresses | Sort-Object -Unique).Count) ('exact safe address count: ' + $case)
            Assert-Capture ($shape.interfaceExactHostConfigurationCount -eq $state.addresses.Count -and $shape.interfaceWildcardHostConfigurationCount -eq $state.addresses.Count) ('safe host-match counts: ' + $case)
            Assert-Capture (($shape | ConvertTo-Json) -notmatch 'example.invalid|PRIVATE_|/subscriptions/|https?://|(?:[0-9]{1,3}\.){3}[0-9]{1,3}') ('shape metadata privacy: ' + $case)
        }
    }
    $secondAddress = [Net.IPAddress]::new([byte[]]@(10, 0, 0, 2)).ToString()
    $thirdAddress = [Net.IPAddress]::new([byte[]]@(10, 0, 0, 3)).ToString()
    foreach ($case in @('exact-host', 'wildcard-host', 'duplicate-host-hints', 'ambiguous-host', 'unmapped-address', 'missing-host', 'multilabel-wildcard')) {
        $state = @{
            resourceId = $backendId; interfaceOwner = $endpointId; interfaces = @($interfaceId)
            addresses = @($privateAddress.ToString(), $secondAddress, $thirdAddress)
            dns = @(@{ fqdn = 'different.example.invalid'; ipAddresses = @($secondAddress) })
            endpointReads = 0; interfaceReads = 0
            configurations = @(
                @{ address = $privateAddress.ToString(); fqdns = @('backend.example.invalid') },
                @{ address = $secondAddress; fqdns = @('different.example.invalid') },
                @{ address = $thirdAddress; fqdns = @('third.example.invalid') }
            )
        }
        $target = 'backend.example.invalid'
        switch ($case) {
            'wildcard-host' { $state.configurations[0].fqdns = @('*.example.invalid') }
            'duplicate-host-hints' { $state.configurations[0].fqdns += '*.example.invalid' }
            'ambiguous-host' { $state.configurations[1].fqdns = @($target) }
            'unmapped-address' { $state.configurations[0].address = [Net.IPAddress]::Loopback.ToString() }
            'missing-host' { $target = 'missing.example.invalid' }
            'multilabel-wildcard' { $target = 'nested.backend.example.invalid'; $state.configurations[0].fqdns = @('*.example.invalid') }
        }
        $resource = @{ properties = @{ privateEndpointConnections = @(@{ properties = @{
            privateLinkServiceConnectionState = @{ status = 'Approved' }; privateEndpoint = @{ id = $endpointId }
        } }) } }
        if ($case -cin @('exact-host', 'wildcard-host', 'duplicate-host-hints')) {
            $address = & $Resolver 'https://management.usgovcloudapi.net' $SubscriptionId $backendId $resource $target
            Assert-Capture ($address.Equals($privateAddress)) ('exact verified destination in multi-address interface: ' + $case)
            Assert-Capture ($script:ControlEndpointShapes[-1].interfaceUniqueAddressCount -eq 3 -and $script:ControlEndpointShapes[-1].interfaceHostMatchedUniqueAddressCount -eq 1) ('three-address shape with one host binding: ' + $case)
        } else {
            Assert-CaptureRejects { & $Resolver 'https://management.usgovcloudapi.net' $SubscriptionId $backendId $resource $target } ('unsafe multi-address host binding: ' + $case)
        }
    }
} $endpointAddressDefinition

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
public sealed class ByokCaptureRecorder : HttpMessageHandler {
    public static readonly List<Dictionary<string, object>> Requests = new List<Dictionary<string, object>>();
    public static string Reply;
    public static string MediaType = "text/event-stream";
    public static HttpStatusCode Status = HttpStatusCode.OK;
    public static bool FailTransport;
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        Requests.Add(new Dictionary<string, object> {
            ["method"] = request.Method.Method,
            ["uri"] = request.RequestUri.AbsoluteUri,
            ["version"] = request.Version.ToString(),
            ["versionPolicy"] = request.VersionPolicy.ToString(),
            ["authorization"] = request.Headers.Authorization?.ToString(),
            ["apiKey"] = request.Headers.TryGetValues("api-key", out var keys) ? keys.Single() : null,
            ["accept"] = request.Headers.Accept.ToString(),
            ["body"] = await request.Content.ReadAsStringAsync(cancellationToken)
        });
        if (FailTransport) throw new HttpRequestException("PRIVATE_TRANSPORT_DETAILS");
        var response = new HttpResponseMessage(Status) {
            Version = request.Version,
            Content = new StringContent(Reply, System.Text.Encoding.UTF8, MediaType)
        };
        response.Headers.Add("x-byok-tokens-remaining", "PRIVATE_HEADER_VALUE");
        return response;
    }
}
'@
[ByokCaptureRecorder]::Reply = $terminal
$client = [Net.Http.HttpClient]::new([ByokCaptureRecorder]::new())
$uri = [uri]'https://proxy.example.invalid/openai/v1/responses'
try {
    foreach ($boundary in @('aca', 'native-apim', 'backend')) {
        $probe = Invoke-ControlStream $client $uri $boundary full fixture-model fixture-key ([version]'2.0') ([Net.Http.HttpVersionPolicy]::RequestVersionOrLower)
        $sent = [ByokCaptureRecorder]::Requests[[ByokCaptureRecorder]::Requests.Count - 1]
        $payload = $sent.body | ConvertFrom-Json
        Assert-Capture ($sent.method -ceq 'POST' -and $sent.accept -ceq 'text/event-stream' -and $sent.version -ceq '2.0' -and
            $payload.store -eq $false -and $payload.stream -eq $true -and $payload.max_output_tokens -eq 128 -and
            $payload.input -ceq 'Reply with OK.' -and @($payload.PSObject.Properties).Count -eq 5) ('bounded request: ' + $boundary)
        if ($boundary -ceq 'native-apim') {
            Assert-Capture ($sent.apiKey -ceq 'fixture-key' -and $null -eq $sent.authorization) 'native-key-only credential placement'
        } else {
            Assert-Capture ($sent.authorization -ceq 'Bearer fixture-key' -and $null -eq $sent.apiKey) ('bearer-only credential placement: ' + $boundary)
        }
        Assert-Capture ($probe.captureStatus -ceq 'observed' -and $probe.stream.doneAfterCompletedFrame -and $probe.tierTokenHeaderPresent) ('observed stream: ' + $boundary)
        Assert-Capture (($probe | ConvertTo-Json -Depth 10) -notmatch 'fixture-key|fixture-model|example.invalid|PRIVATE_') ('probe privacy: ' + $boundary)
    }
    [ByokCaptureRecorder]::Status = [Net.HttpStatusCode]::Forbidden
    [ByokCaptureRecorder]::Reply = 'PRIVATE_HTTP_ERROR'
    $probe = Invoke-ControlStream $client $uri backend full fixture-model fixture-token ([version]'1.1') ([Net.Http.HttpVersionPolicy]::RequestVersionExact)
    Assert-Capture ($probe.httpStatus -eq 403 -and $probe.captureStatus -ceq 'http-rejected' -and $null -eq $probe.stream) 'denied backend is explicit'
    Assert-Capture (($probe | ConvertTo-Json -Depth 8) -notmatch 'PRIVATE_|fixture-token') 'HTTP-error redaction'
    [ByokCaptureRecorder]::Status = [Net.HttpStatusCode]::OK
    [ByokCaptureRecorder]::MediaType = 'application/json'
    $probe = Invoke-ControlStream $client $uri aca full fixture-model fixture-key ([version]'2.0') ([Net.Http.HttpVersionPolicy]::RequestVersionOrLower)
    Assert-Capture ($probe.captureStatus -ceq 'non-sse') 'HTTP200 JSON is not SSE'
    [ByokCaptureRecorder]::FailTransport = $true
    $probe = Invoke-ControlStream $client $uri aca full fixture-model fixture-key ([version]'2.0') ([Net.Http.HttpVersionPolicy]::RequestVersionOrLower)
    Assert-Capture ($probe.captureStatus -ceq 'transport-error' -and ($probe | ConvertTo-Json -Depth 8) -notmatch 'PRIVATE_TRANSPORT_DETAILS') 'transport failure redaction'
} finally { $client.Dispose() }

$ownedClient = New-ControlHttpClient $uri $privateAddress
$wrongRequest = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://wrong.example.invalid/')
try {
    $rejected = $false
    try { $null = $ownedClient.SendAsync($wrongRequest).GetAwaiter().GetResult() } catch [Management.Automation.MethodInvocationException] {
        $rejected = $_.Exception.GetBaseException().Message -ceq 'Private control destination mismatch.'
    }
    Assert-Capture $rejected 'private transport cannot send to another host'
    Assert-Capture ($ownedClient.Timeout.TotalSeconds -eq 120 -and $ownedClient.MaxResponseContentBufferSize -eq 4194304) 'transport timeout and byte cap'
} finally { $wrongRequest.Dispose(); $ownedClient.Dispose() }

$fixture = @{}
$backendFixtureEndpointId = $endpointId
function Invoke-ControlAzureRead {
    param([string[]]$Arguments)
    if ($Arguments[0] -ceq 'cloud') { return @{ name = 'AzureUSGovernment' } }
    if ($Arguments[1] -ceq 'show') { return @{ id = $SubscriptionId.ToString(); tenantId = $TenantId.ToString() } }
    if ($Arguments[1] -ceq 'get-access-token') {
        $fixture.tokenReads++
        Assert-Capture ($Arguments -ccontains 'https://cognitiveservices.azure.us') 'cloud-specific backend token audience'
        if ($fixture.denyToken) { throw [InvalidOperationException]::new('Azure read failed; private output withheld.') }
        return @{ tenant = $TenantId.ToString(); subscription = $SubscriptionId.ToString(); accessToken = 'fixture-backend-token' }
    }
    throw 'Unexpected Azure fixture read.'
}

function Read-ControlArm {
    param($Arm, $ResourceId, $ApiVersion, $Query = '@', $Method = 'get')
    Assert-Capture ($Method -ceq 'get' -or $ResourceId.EndsWith('/subscriptions/dev1/listSecrets')) 'only approved read operations'
    if ($ResourceId.EndsWith('/subscriptions/dev1/listSecrets')) { $fixture.keyReads++; return 'fixture-subscription-key' }
    if ($ResourceId.EndsWith('/policies/policy')) {
        return '<policies><inbound><authentication-managed-identity resource="https://cognitiveservices.azure.us"/><set-backend-service backend-id="{{byok-openai-foundry-backend-id}}"/></inbound><backend><forward-request buffer-request-body="true"/></backend></policies>'
    }
    if ($ResourceId.Contains('/namedValues/')) { return @{ secret = $false; value = 'fixture-backend' } }
    if ($ResourceId.Contains('/backends/')) { return $fixture.backendOrigin }
    if ($ResourceId.EndsWith('/apis/byok-openai')) { return @{ path = 'byok-openai'; subscriptionRequired = $true } }
    if ($ResourceId.Contains('/Microsoft.ApiManagement/service/')) { return @{ gateway = $fixture.apimOrigin; addresses = @($privateAddress.ToString()) } }
    if ($ResourceId -ceq $BackendAccountResourceId) {
        return @{ id = $ResourceId; properties = @{
            publicNetworkAccess = 'Disabled'
            endpoints = @{ OpenAI = if ($fixture.wrongBackend) { 'https://wrong.example.invalid/' } else { $fixture.backendOrigin } }
            privateEndpointConnections = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' }; privateEndpoint = @{ id = $endpointId } } })
        } }
    }
    if ($ResourceId -ceq $backendFixtureEndpointId -or $ResourceId -ceq $proxyEndpointId) {
        $linkedResource = if ($ResourceId -ceq $backendFixtureEndpointId) { $BackendAccountResourceId } else { $baseId + 'Microsoft.App/managedEnvironments/fixture-environment' }
        $interfaceId = $ResourceId.Replace('Microsoft.Network/privateEndpoints/', 'Microsoft.Network/networkInterfaces/')
        return @{ interfaces = @($interfaceId); links = @($linkedResource) }
    }
    if ($ResourceId.Contains('/Microsoft.Network/networkInterfaces/')) {
        return @{ endpoint = $ResourceId.Replace('Microsoft.Network/networkInterfaces/', 'Microsoft.Network/privateEndpoints/'); addresses = @($privateAddress.ToString()) }
    }
    if ($ResourceId.EndsWith('/containerApps/ca-byok-proxy')) { return @{ environment = $baseId + 'Microsoft.App/managedEnvironments/fixture-environment'; ingress = @{ allowInsecure = $false; fqdn = $fixture.appHost } } }
    if ($ResourceId.Contains('/managedEnvironments/')) {
        return @{ properties = @{
            vnetConfiguration = @{ internal = -not $fixture.privateLinkProxy; infrastructureSubnetId = 'fixture-subnet' }
            staticIp = $privateAddress.ToString(); publicNetworkAccess = 'Disabled'
            privateEndpointConnections = @(@{ properties = @{
                privateLinkServiceConnectionState = @{ status = 'Approved' }; privateEndpoint = @{ id = $proxyEndpointId }
            } })
        } }
    }
    throw 'Unexpected ARM fixture read.'
}

function New-ControlHttpClient {
    param($Uri, $PrivateAddress)
    [Net.Http.HttpClient]::new([ByokCaptureRecorder]::new())
}

$tempDirectory = Join-Path ([IO.Path]::GetTempPath()) ('byok-capture-tests-' + [guid]::NewGuid().ToString('n'))
$null = New-Item -ItemType Directory -Path $tempDirectory
$proxyEndpointId = $baseId + 'Microsoft.Network/privateEndpoints/fixture-proxy-endpoint'
try {
    foreach ($case in @('complete', 'backend-token-denied', 'backend-host-mismatch', 'management-only', 'management-only-private-link', 'gateway-only', 'gateway-management-only')) {
        $Cloud = 'AzureUSGovernment'
        $ApimResourceGroup = 'fixture-group'
        $ApimName = 'fixture-apim'
        $ProxyResourceGroup = 'fixture-group'
        $BackendAccountResourceId = $backendId
        $FullModel = 'fixture-full-model'
        $MiniModel = 'fixture-mini-model'
        $ApimApiId = 'byok-openai'
        $ProxyApiPath = 'openai'
        $OutputPath = Join-Path $tempDirectory ($case + '.json')
        $DefinitionsOnly = $false
        $ManagementOnly = $case -cin @('management-only', 'management-only-private-link', 'gateway-management-only')
        $GatewayOnly = $case -cin @('gateway-only', 'gateway-management-only')
        $fixture = @{
            keyReads = 0; tokenReads = 0
            denyToken = $case -cin @('backend-token-denied', 'gateway-only')
            wrongBackend = $case -ceq 'backend-host-mismatch'
            privateLinkProxy = $case -ceq 'management-only-private-link'
            apimOrigin = 'https://' + [guid]::NewGuid().ToString('n') + '.azure-api.us/'
            backendOrigin = 'https://' + [guid]::NewGuid().ToString('n') + '.openai.azure.us/'
            appHost = [guid]::NewGuid().ToString('n') + '.azurecontainerapps.us'
        }
        [ByokCaptureRecorder]::Requests.Clear()
        [ByokCaptureRecorder]::FailTransport = $false
        [ByokCaptureRecorder]::Reply = $terminal
        [ByokCaptureRecorder]::MediaType = 'text/event-stream'
        $fixture.failure = ''
        $console = @(& {
            try { . $main } catch [Management.Automation.RuntimeException] {
                if ($_.Exception.Message -cne 'Boundary capture is incomplete; inspect the sanitized report. No permissions or isolation were changed.') { throw }
                $fixture.failure = $_.Exception.Message
            }
        })
        $failure = $fixture.failure
        $raw = Get-Content -LiteralPath $OutputPath -Raw
        $result = $raw | ConvertFrom-Json
        $begin = [array]::IndexOf($console, 'BYOK_STREAM_CONTROL_REPORT_BEGIN')
        $end = [array]::IndexOf($console, 'BYOK_STREAM_CONTROL_REPORT_END')
        Assert-Capture ($begin -ge 0 -and $end -gt $begin) ('persistent report delimiters: ' + $case)
        $logged = [string]::Join("`n", $console[($begin + 1)..($end - 1)])
        Assert-Capture ($logged -ceq $raw.TrimEnd("`r", "`n")) ('logged report matches file: ' + $case)
        Assert-Capture ($raw -notmatch 'fixture-key|fixture-subscription-key|fixture-backend-token|fixture-full-model|fixture-mini-model|PRIVATE_ID|PRIVATE_HEADER_VALUE|/subscriptions/|https://') ('report privacy: ' + $case)
        Assert-Capture ($raw -notmatch [regex]::Escape($SubscriptionId.ToString()) -and $raw -notmatch [regex]::Escape($TenantId.ToString())) ('context privacy: ' + $case)
        if ($case -ceq 'complete') {
            Assert-Capture (-not $failure -and $result.captureComplete -and $result.probes.Count -eq 6 -and [ByokCaptureRecorder]::Requests.Count -eq 6) 'exact six-probe success'
            Assert-Capture (-not $result.gatewayOnly -and $result.maximumInferenceRequests -eq 6) 'default six-boundary contract preserved'
            foreach ($sent in [ByokCaptureRecorder]::Requests) {
                $payload = $sent.body | ConvertFrom-Json
                Assert-Capture ($payload.store -eq $false -and $payload.max_output_tokens -eq 128) 'six-probe payload budget'
                if ($sent.uri -eq ($fixture.apimOrigin.TrimEnd('/') + '/byok-openai/v1/responses')) {
                    Assert-Capture ($sent.apiKey -ceq 'fixture-subscription-key' -and $null -eq $sent.authorization -and $sent.version -ceq '1.1') 'native APIM mirrors proxy upstream'
                } elseif ($sent.uri -eq ($fixture.backendOrigin.TrimEnd('/') + '/openai/v1/responses')) {
                    Assert-Capture ($sent.authorization -ceq 'Bearer fixture-backend-token' -and $null -eq $sent.apiKey -and $sent.version -ceq '1.1') 'backend never receives APIM key'
                } else {
                    Assert-Capture ($sent.authorization -ceq 'Bearer fixture-subscription-key' -and $null -eq $sent.apiKey) 'ACA uses same test key'
                }
            }
            Assert-Capture ($fixture.keyReads -eq 1 -and $fixture.tokenReads -eq 1) 'credential reads are bounded'
            Assert-Capture (-not $result.nativeClientAcceptance) 'controls are not IDE acceptance'
            $duplicate = @($result.probes[0]) * 6
            Assert-Capture (-not (Test-ControlCaptureComplete $duplicate)) 'duplicate boundary rows do not pass'
        } elseif ($case -ceq 'gateway-only') {
            Assert-Capture (-not $failure -and $result.captureComplete -and $result.gatewayOnly -and $result.maximumInferenceRequests -eq 4) 'explicit four-request gateway contract'
            Assert-Capture ($result.probes.Count -eq 4 -and [ByokCaptureRecorder]::Requests.Count -eq 4) 'exact gateway-only request count'
            Assert-Capture ($fixture.keyReads -eq 1 -and $fixture.tokenReads -eq 0) 'gateway-only reads one CI key and no backend token'
            Assert-Capture (@($result.probes | Where-Object boundary -CEQ 'backend').Count -eq 0) 'gateway-only contains no backend observation'
            Assert-Capture (-not $result.nativeClientAcceptance) 'gateway smoke is not native client acceptance'
            Assert-Capture (Test-ControlCaptureComplete $result.probes -GatewayOnly) 'gateway-only completeness requires its explicit scope'
            Assert-Capture (-not (Test-ControlCaptureComplete $result.probes)) 'gateway-only cannot pass default six-boundary completeness'
            Assert-Capture (-not (Test-ControlCaptureComplete (@($result.probes[0]) * 4) -GatewayOnly)) 'duplicate gateway rows do not pass'
            foreach ($sent in [ByokCaptureRecorder]::Requests) {
                $payload = $sent.body | ConvertFrom-Json
                Assert-Capture ($payload.store -eq $false -and $payload.max_output_tokens -eq 128) 'gateway-only payload budget'
                Assert-Capture ($sent.uri -ne ($fixture.backendOrigin.TrimEnd('/') + '/openai/v1/responses')) 'gateway-only never sends direct inference'
                if ($sent.uri -eq ($fixture.apimOrigin.TrimEnd('/') + '/byok-openai/v1/responses')) {
                    Assert-Capture ($sent.apiKey -ceq 'fixture-subscription-key' -and $null -eq $sent.authorization -and $sent.version -ceq '1.1') 'gateway smoke APIM credential and wire version'
                } else {
                    Assert-Capture ($sent.authorization -ceq 'Bearer fixture-subscription-key' -and $null -eq $sent.apiKey) 'gateway smoke ACA credential placement'
                }
            }
        } elseif ($ManagementOnly) {
            Assert-Capture (-not $failure -and $result.managementOnly -and $result.managementComplete -and -not $result.captureComplete) ('management-only completes without claiming inference: ' + $case)
            Assert-Capture ([ByokCaptureRecorder]::Requests.Count -eq 0 -and $fixture.keyReads -eq 0 -and $fixture.tokenReads -eq 0) ('management-only has zero data-plane operations: ' + $case)
            if ($GatewayOnly) { Assert-Capture ($result.gatewayOnly -and $result.maximumInferenceRequests -eq 4) 'gateway-scoped setup remains management-only' }
        } elseif ($case -ceq 'backend-token-denied') {
            Assert-Capture ($failure -and -not $result.captureComplete -and $result.probes.Count -eq 6 -and [ByokCaptureRecorder]::Requests.Count -eq 4) 'denied token retains four boundary observations'
            Assert-Capture (@($result.probes | Where-Object captureStatus -CEQ 'authentication-unavailable').Count -eq 2) 'denied token is not fabricated backend completion'
        } else {
            Assert-Capture ($failure -and $result.setupStatus -ceq 'failed' -and [ByokCaptureRecorder]::Requests.Count -eq 0 -and $fixture.keyReads -eq 0 -and $fixture.tokenReads -eq 0) 'wrong backend binding blocks credentials and inference'
        }
    }
} finally {
    foreach ($name in @('complete.json', 'backend-token-denied.json', 'backend-host-mismatch.json', 'management-only.json', 'management-only-private-link.json', 'gateway-only.json', 'gateway-management-only.json')) {
        $path = Join-Path $tempDirectory $name
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path }
    }
    Remove-Item -LiteralPath $tempDirectory
}

$workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.github/workflows/runner-ping.yml') -Raw
$wrapper = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../capture-byok-proxy-streams.sh') -Raw
$pingCondition = 'if: ${{ inputs.diagnostic_mode == ''ping'' }}'
$diagnosticCondition = 'if: ${{ inputs.diagnostic_mode != ''ping'' }}'
Assert-Capture ($workflow.Contains($pingCondition) -and $workflow.Contains($diagnosticCondition)) 'default ping and diagnostics are mutually exclusive'
Assert-Capture ($workflow -match '- gateway-smoke' -and $workflow.Contains('GatewayOnly = $event.inputs.diagnostic_mode -ceq ''gateway-smoke''')) 'gateway smoke is explicitly selected'
Assert-Capture ($workflow -match 'group: dev-env-\$\{\{ inputs\.label \}\}' -and $workflow -match '-IncludeActiveDeployments') 'existing lifecycle lock and guard'
Assert-Capture ($workflow -notmatch 'upload-artifact|contents: write|pull-requests: write|azd provision|az deployment|listKeys') 'no artifact quota dependency or deployment'
Assert-Capture ($wrapper -match 'exec pwsh -NoProfile -NonInteractive -File "\$script_dir/capture-byok-proxy-streams.ps1" "\$@"') 'paired wrapper shares capture engine'
Write-Output ("PASS: $checks sanitized private stream capture checks.")
