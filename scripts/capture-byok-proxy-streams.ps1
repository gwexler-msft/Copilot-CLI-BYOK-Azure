#requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Live')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Live')][ValidateSet('AzureCloud', 'AzureUSGovernment')][string]$Cloud,
    [Parameter(Mandatory, ParameterSetName = 'Live')][guid]$SubscriptionId,
    [Parameter(Mandatory, ParameterSetName = 'Live')][guid]$TenantId,
    [Parameter(Mandatory, ParameterSetName = 'Live')][string]$ApimResourceGroup,
    [Parameter(Mandatory, ParameterSetName = 'Live')][string]$ApimName,
    [Parameter(Mandatory, ParameterSetName = 'Live')][string]$ProxyResourceGroup,
    [Parameter(Mandatory, ParameterSetName = 'Live')][string]$BackendAccountResourceId,
    [Parameter(Mandatory, ParameterSetName = 'Live')][string]$FullModel,
    [Parameter(Mandatory, ParameterSetName = 'Live')][string]$OutputPath,
    [string]$MiniModel = 'gpt-4.1-mini',
    [string]$ApimApiId = 'byok-openai',
    [string]$ProxyApiPath = 'openai',
    [switch]$ManagementOnly,
    [switch]$GatewayOnly,
    [Parameter(Mandatory, ParameterSetName = 'Definitions')][switch]$DefinitionsOnly
)

$ErrorActionPreference = 'Stop'

function Get-SafeSseType {
    param([AllowNull()][string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return $null }
    $known = @(
        'message', 'ping', 'error', 'response.created', 'response.in_progress',
        'response.completed', 'response.failed', 'response.incomplete',
        'response.output_item.added', 'response.output_item.done',
        'response.content_part.added', 'response.content_part.done',
        'response.output_text.delta', 'response.output_text.done',
        'response.refusal.delta', 'response.refusal.done',
        'response.reasoning_summary_part.added', 'response.reasoning_summary_part.done',
        'response.reasoning_summary_text.delta', 'response.reasoning_summary_text.done',
        'response.reasoning_text.delta', 'response.reasoning_text.done',
        'response.function_call_arguments.delta', 'response.function_call_arguments.done'
    )
    if ($known -ccontains $Value) { return $Value }
    return '[redacted-unknown-type]'
}

function ConvertTo-SafeSseFrame {
    param([int]$Index, [AllowNull()][string]$EventName, [AllowEmptyString()][string]$Data, [bool]$Terminated)
    $frame = [ordered]@{
        index = $Index
        event = Get-SafeSseType $EventName
        dataKind = $null
        payloadType = $null
        responseStatus = $null
        dataBytes = [Text.Encoding]::UTF8.GetByteCount($Data)
        terminatedByBlankLine = $Terminated
    }
    if ($Data.Trim() -ceq '[DONE]') {
        $frame.dataKind = 'done-marker'
        return [pscustomobject]$frame
    }
    $document = $null
    try {
        $document = [Text.Json.JsonDocument]::Parse($Data)
        $root = $document.RootElement
        $frame.dataKind = $root.ValueKind.ToString().ToLowerInvariant()
        if ($root.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
            $property = [Text.Json.JsonElement]::new()
            if ($root.TryGetProperty('type', [ref]$property) -and $property.ValueKind -eq [Text.Json.JsonValueKind]::String) {
                $frame.payloadType = Get-SafeSseType $property.GetString()
            }
            $response = [Text.Json.JsonElement]::new()
            if ($root.TryGetProperty('response', [ref]$response) -and $response.ValueKind -eq [Text.Json.JsonValueKind]::Object -and
                $response.TryGetProperty('status', [ref]$property) -and $property.ValueKind -eq [Text.Json.JsonValueKind]::String) {
                $status = $property.GetString()
                $frame.responseStatus = if (@('completed', 'failed', 'incomplete', 'in_progress', 'queued', 'cancelled') -ccontains $status) { $status } else { '[redacted-unknown-status]' }
            }
        }
    } catch [Text.Json.JsonException] {
        $frame.dataKind = 'invalid-json'
    } finally {
        if ($null -ne $document) { $document.Dispose() }
    }
    return [pscustomobject]$frame
}

function Get-SafeSseSummary {
    param([AllowEmptyString()][string]$Text)
    if ($Text.Length -gt 1048576) { throw [InvalidOperationException]::new('SSE observation exceeded the character limit.') }
    $frames = [Collections.Generic.List[object]]::new()
    $data = [Collections.Generic.List[string]]::new()
    $eventName = $null
    $comments = 0
    foreach ($line in [regex]::Split($Text.TrimStart([char]0xFEFF), '\r\n|\r|\n')) {
        if ($line.Length -eq 0) {
            if ($data.Count -gt 0) {
                $frames.Add((ConvertTo-SafeSseFrame $frames.Count $eventName ([string]::Join("`n", $data)) $true))
                $data.Clear()
                if ($frames.Count -gt 1024) { throw [InvalidOperationException]::new('SSE observation exceeded the frame limit.') }
            }
            $eventName = $null
            continue
        }
        if ($line.StartsWith(':', [StringComparison]::Ordinal)) { $comments++; continue }
        $separator = $line.IndexOf(':')
        $field = if ($separator -lt 0) { $line } else { $line.Substring(0, $separator) }
        $value = if ($separator -lt 0) { '' } else { $line.Substring($separator + 1) }
        if ($value.StartsWith(' ', [StringComparison]::Ordinal)) { $value = $value.Substring(1) }
        if ($field -ceq 'data') { $data.Add($value) }
        elseif ($field -ceq 'event') { $eventName = $value }
    }
    if ($data.Count -gt 0) {
        if ($frames.Count -ge 1024) { throw [InvalidOperationException]::new('SSE observation exceeded the frame limit.') }
        $frames.Add((ConvertTo-SafeSseFrame $frames.Count $eventName ([string]::Join("`n", $data)) $false))
    }
    $complete = @($frames | Where-Object { $_.terminatedByBlankLine -and $_.payloadType -ceq 'response.completed' -and $_.responseStatus -ceq 'completed' })
    $done = @($frames | Where-Object dataKind -CEQ 'done-marker')
    [pscustomobject]@{
        frameCount = $frames.Count
        commentLineCount = $comments
        completedFrameObserved = $complete.Count -gt 0
        doneMarkerObserved = $done.Count -gt 0
        doneAfterCompletedFrame = $complete.Count -gt 0 -and $done.Count -gt 0 -and $done[0].index -gt $complete[0].index
        frames = $frames.ToArray()
    }
}

function Invoke-ControlAzureRead {
    param([string[]]$Arguments)
    $raw = & {
        param($ReadArguments)
        . (Join-Path $PSScriptRoot 'check-private-client-access-hold.ps1') -DefinitionsOnly
        Invoke-PrivateClientLifecycleAzureRead $ReadArguments -RawResult
    } $Arguments
    $stage = if ($Arguments[0] -ceq 'cloud') { 'context-cloud' } elseif ($Arguments[0] -ceq 'account' -and $Arguments[1] -ceq 'show') { 'context-account' } else { $script:ControlReadStage }
    ConvertFrom-ControlAzureResult $raw $stage
}

function ConvertFrom-ControlAzureResult {
    param($Raw, [string]$Stage)
    $trace = [ordered]@{
        stage = $Stage
        exitCode = $Raw.exitCode
        stdoutCharacters = ([string]$Raw.stdout).Length
        jsonKind = $null
        parseStatus = 'pending'
    }
    $document = $null
    try {
        if ($Raw.exitCode -ne 0) {
            $trace.parseStatus = 'command-failed'
            $trace.failureKinds = @('AuthorizationFailed', 'AuthenticationFailed', 'ResourceNotFound', 'ResourceGroupNotFound', 'Invalid jmespath', 'unrecognized arguments') |
                Where-Object { ([string]$Raw.stderr).Contains($_, [StringComparison]::OrdinalIgnoreCase) }
            throw [InvalidOperationException]::new('Azure read failed; private output withheld.')
        }
        try {
            $document = [Text.Json.JsonDocument]::Parse([string]$Raw.stdout)
            $trace.jsonKind = $document.RootElement.ValueKind.ToString().ToLowerInvariant()
        } catch [Text.Json.JsonException] {
            $trace.parseStatus = 'not-json'
            throw [InvalidOperationException]::new('Azure read returned invalid JSON; private output withheld.')
        }
        $result = $Raw.stdout | ConvertFrom-Json -AsHashtable -Depth 30
        $trace.parseStatus = 'parsed'
        return $result
    } catch [ArgumentException] {
        $trace.parseStatus = 'powershell-conversion-failed'
        throw [InvalidOperationException]::new('Azure read returned invalid JSON; private output withheld.')
    } finally {
        if ($null -ne $document) { $document.Dispose() }
        if ($null -ne $script:ControlReadTrace) { $script:ControlReadTrace.Add([pscustomobject]$trace) }
        $Raw = $null
    }
}

function Read-ControlArm {
    param([string]$Arm, [string]$ResourceId, [string]$ApiVersion, [string]$Query = '@', [ValidateSet('get', 'post')][string]$Method = 'get')
    if ($Method -ceq 'post' -and -not $ResourceId.EndsWith('/subscriptions/dev1/listSecrets', [StringComparison]::Ordinal)) {
        throw [InvalidOperationException]::new('Only the approved CI test subscription key may be read.')
    }
    Invoke-ControlAzureRead @('rest', '--method', $Method, '--url', ($Arm + $ResourceId + '?api-version=' + $ApiVersion),
        '--headers', 'Accept=application/json', '--query', $Query, '--only-show-errors', '--output', 'json')
}

function Assert-ControlResourceId {
    param([string]$ResourceId, [guid]$SubscriptionId, [string]$ResourceType)
    $pattern = '^/subscriptions/' + [regex]::Escape($SubscriptionId.ToString()) + '/resourceGroups/[^/]+/providers/' + [regex]::Escape($ResourceType) + '/[^/]+$'
    if ($SubscriptionId -eq [guid]::Empty -or $ResourceId -notmatch $pattern -or $ResourceId -match '[\\?#]') {
        throw [InvalidOperationException]::new('Resource binding is outside the approved subscription or type.')
    }
}

function ConvertTo-ControlPrivateAddress {
    param([string[]]$Addresses)
    $unique = @($Addresses | Sort-Object -Unique)
    $address = $null
    if ($unique.Count -ne 1 -or -not [Net.IPAddress]::TryParse($unique[0], [ref]$address)) {
        throw [InvalidOperationException]::new('Expected one unambiguous private endpoint address.')
    }
    $bytes = $address.GetAddressBytes()
    if ($address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
        -not ($bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or ($bytes[0] -eq 192 -and $bytes[1] -eq 168))) {
        throw [InvalidOperationException]::new('Control destination must be a private IPv4 address.')
    }
    return $address
}

function Get-ControlPrivateEndpointAddress {
    param([string]$Arm, [guid]$SubscriptionId, [string]$ResourceId, $Resource, [string]$TargetHost)
    $approved = @($Resource.properties.privateEndpointConnections | Where-Object { $_.properties.privateLinkServiceConnectionState.status -ceq 'Approved' })
    if ($approved.Count -ne 1) { throw [InvalidOperationException]::new('Expected one approved private endpoint.') }
    $endpointId = [string]$approved[0].properties.privateEndpoint.id
    Assert-ControlResourceId $endpointId $SubscriptionId 'Microsoft.Network/privateEndpoints'
    $script:ControlReadStage = 'private-endpoint-address'
    $endpoint = Read-ControlArm $Arm $endpointId '2023-09-01' '{interfaces:properties.networkInterfaces[].id,links:properties.privateLinkServiceConnections[].properties.privateLinkServiceId,dns:properties.customDnsConfigs}'
    if (@($endpoint.links) -inotcontains $ResourceId) { throw [InvalidOperationException]::new('Private endpoint ownership does not match the selected resource.') }
    $interfaces = @($endpoint.interfaces)
    if ($interfaces.Count -ne 1) { throw [InvalidOperationException]::new('Expected one private endpoint network interface.') }
    $interfaceId = [string]$interfaces[0]
    Assert-ControlResourceId $interfaceId $SubscriptionId 'Microsoft.Network/networkInterfaces'
    $script:ControlReadStage = 'private-endpoint-interface'
    $interface = Read-ControlArm $Arm $interfaceId '2023-09-01' '{endpoint:properties.privateEndpoint.id,addresses:properties.ipConfigurations[].properties.privateIPAddress,configurations:properties.ipConfigurations[].properties.{address:privateIPAddress,fqdns:privateLinkConnectionProperties.fqdns}}'
    if ($interface.endpoint -ine $endpointId) { throw [InvalidOperationException]::new('Network interface ownership does not match the approved private endpoint.') }
    $addresses = @($interface.addresses | Sort-Object -Unique)
    $configurations = @($interface.configurations | Where-Object { $null -ne $_ })
    $dns = @($endpoint.dns | Where-Object { $null -ne $_ })
    $dnsAddresses = @($dns | ForEach-Object { $_.ipAddresses } | Sort-Object -Unique)
    $exactConfigurations = @($configurations | Where-Object { @($_.fqdns) -icontains $TargetHost })
    $wildcardMatch = {
        param($Hint)
        $hintText = [string]$Hint
        if (-not $hintText.StartsWith('*.') -or -not $TargetHost.EndsWith($hintText.Substring(1), [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $prefix = $TargetHost.Substring(0, $TargetHost.Length - $hintText.Length + 1)
        $prefix.Length -gt 0 -and -not $prefix.Contains('.')
    }
    $wildcardConfigurations = @($configurations | Where-Object {
        @($_.fqdns | Where-Object { & $wildcardMatch $_ }).Count -gt 0
    })
    $ipv4Count = 0
    $invalidCount = 0
    foreach ($candidate in $addresses) {
        $parsed = $null
        if (-not [Net.IPAddress]::TryParse([string]$candidate, [ref]$parsed)) { $invalidCount++ }
        elseif ($parsed.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) { $ipv4Count++ }
    }
    if ($null -ne $script:ControlEndpointShapes) {
        $script:ControlEndpointShapes.Add([pscustomobject][ordered]@{
            dnsConfigurationCount = $dns.Count
            dnsUniqueAddressCount = $dnsAddresses.Count
            dnsExactHostConfigurationCount = @($dns | Where-Object { $_.fqdn -ieq $TargetHost }).Count
            dnsWildcardHostConfigurationCount = @($dns | Where-Object { & $wildcardMatch $_.fqdn }).Count
            interfaceConfigurationCount = $configurations.Count
            interfaceUniqueAddressCount = $addresses.Count
            interfaceIpv4AddressCount = $ipv4Count
            interfaceInvalidAddressCount = $invalidCount
            interfaceExactHostConfigurationCount = $exactConfigurations.Count
            interfaceWildcardHostConfigurationCount = $wildcardConfigurations.Count
            interfaceHostMatchedUniqueAddressCount = @(@($exactConfigurations + $wildcardConfigurations) | ForEach-Object { $_.address } | Sort-Object -Unique).Count
        })
    }
    $hostConfigurations = @($exactConfigurations + $wildcardConfigurations)
    if ($hostConfigurations.Count -gt 0) {
        $matchedAddresses = @($hostConfigurations | ForEach-Object { $_.address } | Sort-Object -Unique)
        if (@($matchedAddresses | Where-Object { $addresses -inotcontains $_ }).Count -gt 0) {
            throw [InvalidOperationException]::new('Hostname-mapped address does not belong to the approved network interface.')
        }
        return ConvertTo-ControlPrivateAddress $matchedAddresses
    }
    ConvertTo-ControlPrivateAddress $addresses
}

function Get-ControlHttpsUri {
    param([string]$Value, [string]$Domain)
    $uri = $null
    if (-not [uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -cne 'https' -or $uri.Port -ne 443 -or
        $uri.UserInfo -or $uri.Query -or $uri.Fragment -or -not $uri.DnsSafeHost.EndsWith($Domain, [StringComparison]::OrdinalIgnoreCase)) {
        throw [InvalidOperationException]::new('Control endpoint is not an approved cloud HTTPS endpoint.')
    }
    return $uri
}

function Register-ControlCredentialMask {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -match '[\r\n]' -or $Value -match '^<[^>]+>$') {
        throw [InvalidOperationException]::new('Control credential is absent or invalid.')
    }
    if ($env:GITHUB_ACTIONS -ceq 'true') { Write-Host ('::add-mask::' + $Value.Replace('%', '%25')) }
}

function New-ControlHttpClient {
    param([uri]$Uri, [Net.IPAddress]$PrivateAddress)
    if ($null -eq ('ByokStreamControlTransport' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
public static class ByokStreamControlTransport {
    public static HttpClient Create(string host, string privateAddress) {
        var address = IPAddress.Parse(privateAddress);
        var handler = new SocketsHttpHandler {
            AllowAutoRedirect = false,
            UseProxy = false,
            ConnectTimeout = TimeSpan.FromSeconds(30)
        };
        // Pin only the owned private address; the original URI still controls TLS/SNI validation.
        handler.ConnectCallback = async (context, cancellationToken) => {
            if (!string.Equals(context.DnsEndPoint.Host, host, StringComparison.OrdinalIgnoreCase) || context.DnsEndPoint.Port != 443)
                throw new InvalidOperationException("Private control destination mismatch.");
            var socket = new Socket(address.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
            try {
                await socket.ConnectAsync(new IPEndPoint(address, 443), cancellationToken);
                return new NetworkStream(socket, ownsSocket: true);
            } catch {
                socket.Dispose();
                throw;
            }
        };
        return new HttpClient(handler) {
            Timeout = TimeSpan.FromSeconds(120),
            MaxResponseContentBufferSize = 4194304
        };
    }
}
'@
    }
    [ByokStreamControlTransport]::Create($Uri.DnsSafeHost, $PrivateAddress.ToString())
}

function Invoke-ControlStream {
    param(
        [Net.Http.HttpClient]$Client, [uri]$Uri, [ValidateSet('aca', 'native-apim', 'backend')][string]$Boundary,
        [ValidateSet('full', 'mini')][string]$ModelRole, [string]$Model, [string]$Credential,
        [version]$HttpVersion, [Net.Http.HttpVersionPolicy]$VersionPolicy
    )
    $probe = [ordered]@{ boundary = $Boundary; modelRole = $ModelRole; captureStatus = 'pending'; httpStatus = $null; httpVersion = $null; tierTokenHeaderPresent = $false; stream = $null }
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, $Uri)
    $response = $null
    $text = $null
    try {
        if ([string]::IsNullOrWhiteSpace($Credential) -or $Credential -match '[\r\n]') { throw [InvalidOperationException]::new('Control credential is absent or invalid.') }
        $request.Version = $HttpVersion
        $request.VersionPolicy = $VersionPolicy
        $request.Headers.Accept.ParseAdd('text/event-stream')
        if ($Boundary -ceq 'native-apim') { $request.Headers.Add('api-key', $Credential) }
        else { $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $Credential) }
        $body = @{ model = $Model; input = 'Reply with OK.'; stream = $true; store = $false; max_output_tokens = 128 } | ConvertTo-Json -Compress
        $request.Content = [Net.Http.StringContent]::new($body, [Text.Encoding]::UTF8, 'application/json')
        $response = $Client.SendAsync($request).GetAwaiter().GetResult()
        $probe.httpStatus = [int]$response.StatusCode
        $probe.httpVersion = $response.Version.ToString()
        $probe.tierTokenHeaderPresent = $response.Headers.Contains('x-byok-tokens-remaining')
        if ($probe.httpStatus -ne 200) { $probe.captureStatus = 'http-rejected' }
        elseif ($response.Content.Headers.ContentType.MediaType -ine 'text/event-stream') { $probe.captureStatus = 'non-sse' }
        else {
            $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $probe.stream = Get-SafeSseSummary $text
            $probe.captureStatus = 'observed'
        }
    } catch [InvalidOperationException] {
        $probe.captureStatus = 'observation-or-contract-error'
        $probe.exceptionType = 'InvalidOperationException'
    } catch [Management.Automation.MethodInvocationException] {
        $cause = $_.Exception.GetBaseException()
        if ($cause -isnot [Net.Http.HttpRequestException] -and $cause -isnot [Net.Sockets.SocketException] -and
            $cause -isnot [IO.IOException] -and $cause -isnot [Threading.Tasks.TaskCanceledException] -and
            $cause -isnot [TimeoutException] -and $cause -isnot [Security.Authentication.AuthenticationException]) { throw }
        $probe.captureStatus = 'transport-error'
        $probe.exceptionType = $cause.GetType().Name
        if ($cause -is [Net.Sockets.SocketException]) { $probe.socketError = $cause.SocketErrorCode.ToString() }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        $request.Dispose()
        $text = $null
        $body = $null
    }
    return [pscustomobject]$probe
}

function Test-ControlCaptureComplete {
    param([object[]]$Probes, [switch]$GatewayOnly)
    $boundaries = if ($GatewayOnly) { @('aca', 'native-apim') } else { @('aca', 'native-apim', 'backend') }
    if ($Probes.Count -ne ($boundaries.Count * 2)) { return $false }
    foreach ($boundary in $boundaries) {
        foreach ($role in @('full', 'mini')) {
            $match = @($Probes | Where-Object { $_.boundary -ceq $boundary -and $_.modelRole -ceq $role })
            if ($match.Count -ne 1 -or $match[0].captureStatus -cne 'observed' -or -not $match[0].stream.completedFrameObserved) { return $false }
        }
    }
    return $true
}

if ($DefinitionsOnly) { return }

$report = [ordered]@{
    capturedUtc = (Get-Date).ToUniversalTime().ToString('o')
    cloud = $Cloud
    requestApi = 'Responses'
    requestedStore = $false
    requestedMaxOutputTokens = 128
    maximumInferenceRequests = if ($GatewayOnly) { 4 } else { 6 }
    observation = 'Completed-body boundary controls, not incremental latency or exact IDE request reproduction.'
    nativeClientAcceptance = $false
    captureComplete = $false
    setupStatus = 'pending'
    setupStage = 'context'
    managementOnly = [bool]$ManagementOnly
    gatewayOnly = [bool]$GatewayOnly
    managementComplete = $false
    probes = @()
}
$probes = [Collections.Generic.List[object]]::new()
$clients = [Collections.Generic.List[Net.Http.HttpClient]]::new()
$key = $null
$backendToken = $null
$script:ControlReadTrace = [Collections.Generic.List[object]]::new()
$script:ControlEndpointShapes = [Collections.Generic.List[object]]::new()
$script:ControlReadStage = 'context'
try {
    if ($SubscriptionId -eq [guid]::Empty -or $TenantId -eq [guid]::Empty -or
        $ApimResourceGroup -notmatch '^[A-Za-z0-9_.()-]{1,90}$' -or $ProxyResourceGroup -notmatch '^[A-Za-z0-9_.()-]{1,90}$' -or
        $ApimName -notmatch '^[A-Za-z0-9-]{1,50}$' -or $ApimApiId -notmatch '^[A-Za-z0-9_-]{1,31}$' -or
        $ProxyApiPath -notmatch '^[A-Za-z0-9_-]{1,80}$' -or $FullModel -notmatch '^[A-Za-z0-9_.:-]{1,128}$' -or
        $MiniModel -notmatch '^[A-Za-z0-9_.:-]{1,128}$') { throw [InvalidOperationException]::new('Capture inputs are missing or invalid.') }
    $account = Invoke-ControlAzureRead @('account', 'show', '--only-show-errors', '--output', 'json')
    $cloudState = Invoke-ControlAzureRead @('cloud', 'show', '--only-show-errors', '--output', 'json')
    if ($account.id -ine $SubscriptionId.ToString() -or $account.tenantId -ine $TenantId.ToString() -or $cloudState.name -cne $Cloud) {
        throw [InvalidOperationException]::new('Pinned cloud/account does not match the protected environment.')
    }
    $arm = if ($Cloud -ceq 'AzureUSGovernment') { 'https://management.usgovcloudapi.net' } else { 'https://management.azure.com' }
    $apimDomain = if ($Cloud -ceq 'AzureUSGovernment') { '.azure-api.us' } else { '.azure-api.net' }
    $appDomain = if ($Cloud -ceq 'AzureUSGovernment') { '.azurecontainerapps.us' } else { '.azurecontainerapps.io' }
    $aiDomain = if ($Cloud -ceq 'AzureUSGovernment') { '.azure.us' } else { '.azure.com' }
    $audience = if ($Cloud -ceq 'AzureUSGovernment') { 'https://cognitiveservices.azure.us' } else { 'https://cognitiveservices.azure.com' }
    $apimId = '/subscriptions/' + $SubscriptionId.ToString() + '/resourceGroups/' + $ApimResourceGroup + '/providers/Microsoft.ApiManagement/service/' + $ApimName
    $report.setupStage = 'routing'
    $script:ControlReadStage = 'apim-service'
    $apim = Read-ControlArm $arm $apimId '2022-08-01' '{gateway:properties.gatewayUrl,addresses:properties.privateIPAddresses}'
    $apimOrigin = Get-ControlHttpsUri ([string]$apim.gateway) $apimDomain
    $apimAddress = ConvertTo-ControlPrivateAddress @($apim.addresses)
    $apiId = $apimId + '/apis/' + $ApimApiId
    $script:ControlReadStage = 'proxy-api'
    $api = Read-ControlArm $arm $apiId '2022-08-01' '{path:properties.path,subscriptionRequired:properties.subscriptionRequired}'
    if ($api.path -notmatch '^[A-Za-z0-9_-]{1,80}$' -or $api.subscriptionRequired -ne $true) {
        throw [InvalidOperationException]::new('Selected API is not the expected native-key proxy API.')
    }
    $script:ControlReadStage = 'api-policy'
    $policyText = Read-ControlArm $arm ($apiId + '/policies/policy') '2022-08-01' properties.value
    $policy = [Xml.XmlDocument]::new()
    try { $policy.LoadXml([string]$policyText) } catch [Management.Automation.MethodInvocationException] {
        if ($_.Exception.GetBaseException() -isnot [Xml.XmlException]) { throw }
        throw [InvalidOperationException]::new('XML-formatted API policy could not be parsed; raw policy withheld.')
    }
    $identities = @($policy.SelectNodes('/policies/inbound//authentication-managed-identity'))
    $routes = @($policy.SelectNodes('/policies/inbound//set-backend-service'))
    $forward = @($policy.SelectNodes('/policies/backend//forward-request'))
    if ($identities.Count -ne 1 -or $identities[0].GetAttribute('resource') -cne $audience -or
        $routes.Count -ne 1 -or $routes[0].GetAttribute('backend-id') -cne ('{{' + $ApimApiId + '-foundry-backend-id}}') -or $forward.Count -ne 1) {
        throw [InvalidOperationException]::new('Live routing/authentication policy is outside the supported control contract.')
    }
    $backendVersion = switch -CaseSensitive ($forward[0].GetAttribute('http-version')) {
        '' { [version]'1.1' }
        '1' { [version]'1.1' }
        '2' { [version]'2.0' }
        '2or1' { [version]'2.0' }
        default { throw [InvalidOperationException]::new('Backend HTTP version cannot be verified.') }
    }
    $backendVersionPolicy = if ($forward[0].GetAttribute('http-version') -ceq '2or1') { [Net.Http.HttpVersionPolicy]::RequestVersionOrLower } else { [Net.Http.HttpVersionPolicy]::RequestVersionExact }
    $script:ControlReadStage = 'backend-reference'
    $namedValue = Read-ControlArm $arm ($apimId + '/namedValues/' + $ApimApiId + '-foundry-backend-id') '2022-08-01' properties
    if ($namedValue.secret -eq $true -or $namedValue.value -notmatch '^[A-Za-z0-9_.-]{1,80}$') {
        throw [InvalidOperationException]::new('Backend reference is not a non-secret named value.')
    }
    $script:ControlReadStage = 'backend-url'
    $backendUrl = Read-ControlArm $arm ($apimId + '/backends/' + $namedValue.value) '2022-08-01' properties.url
    $backendOrigin = Get-ControlHttpsUri ([string]$backendUrl) $aiDomain
    if ($backendOrigin.DnsSafeHost -notmatch '\.(openai|cognitiveservices|services\.ai|inference\.ai)\.azure\.(us|com)$') {
        throw [InvalidOperationException]::new('Backend is not an approved AI service endpoint.')
    }
    Assert-ControlResourceId $BackendAccountResourceId $SubscriptionId 'Microsoft.CognitiveServices/accounts'
    $script:ControlReadStage = 'backend-account'
    $backendAccount = Read-ControlArm $arm $BackendAccountResourceId '2023-05-01'
    $matched = @($backendAccount.properties.endpoints.Values | Where-Object {
        $endpointUri = $null
        [uri]::TryCreate([string]$_, [UriKind]::Absolute, [ref]$endpointUri) -and $endpointUri.DnsSafeHost -ieq $backendOrigin.DnsSafeHost
    })
    if ($backendAccount.id -ine $BackendAccountResourceId -or $matched.Count -lt 1 -or $backendAccount.properties.publicNetworkAccess -cne 'Disabled') {
        throw [InvalidOperationException]::new('Backend account/private-access binding could not be verified.')
    }
    $report.setupStage = 'private-endpoints'
    $backendAddress = Get-ControlPrivateEndpointAddress $arm $SubscriptionId $BackendAccountResourceId $backendAccount $backendOrigin.DnsSafeHost
    $proxyId = '/subscriptions/' + $SubscriptionId.ToString() + '/resourceGroups/' + $ProxyResourceGroup + '/providers/Microsoft.App/containerApps/ca-byok-proxy'
    $script:ControlReadStage = 'proxy-app'
    $proxy = Read-ControlArm $arm $proxyId '2024-03-01' '{environment:properties.managedEnvironmentId,ingress:properties.configuration.ingress}'
    if ($proxy.ingress.allowInsecure -ne $false) { throw [InvalidOperationException]::new('Proxy must disallow insecure ingress.') }
    $proxyOrigin = Get-ControlHttpsUri ('https://' + [string]$proxy.ingress.fqdn) $appDomain
    Assert-ControlResourceId ([string]$proxy.environment) $SubscriptionId 'Microsoft.App/managedEnvironments'
    $script:ControlReadStage = 'proxy-environment'
    $environment = Read-ControlArm $arm ([string]$proxy.environment) '2024-10-02-preview'
    if ([string]::IsNullOrWhiteSpace([string]$environment.properties.vnetConfiguration.infrastructureSubnetId)) {
        throw [InvalidOperationException]::new('Proxy environment is not VNet-integrated.')
    }
    if ($environment.properties.vnetConfiguration.internal -eq $true) {
        $proxyAddress = ConvertTo-ControlPrivateAddress @([string]$environment.properties.staticIp)
    } elseif ($environment.properties.publicNetworkAccess -ceq 'Disabled') {
        $proxyAddress = Get-ControlPrivateEndpointAddress $arm $SubscriptionId ([string]$proxy.environment) $environment $proxyOrigin.DnsSafeHost
    } else { throw [InvalidOperationException]::new('Proxy environment does not have approved private-only ingress.') }
    $proxyUri = [uri]::new($proxyOrigin, '/' + $ProxyApiPath + '/v1/responses')
    $apimUri = [uri]::new($apimOrigin, '/' + $api.path + '/v1/responses')
    $backendUri = [uri]::new($backendOrigin, '/openai/v1/responses')
    $report.setupStatus = 'verified'
    $report.managementComplete = $true
    if (-not $ManagementOnly) {
    $report.setupStage = 'test-key'
    $script:ControlReadStage = 'ci-test-key'
    $key = [string](Read-ControlArm $arm ($apimId + '/subscriptions/dev1/listSecrets') '2024-05-01' primaryKey post)
    Register-ControlCredentialMask $key
    $report.setupStage = 'capture'
    $models = @(@{ role = 'full'; name = $FullModel }, @{ role = 'mini'; name = $MiniModel })
    foreach ($target in @(
        @{ boundary = 'aca'; uri = $proxyUri; address = $proxyAddress; version = [version]'2.0'; policy = [Net.Http.HttpVersionPolicy]::RequestVersionOrLower },
        @{ boundary = 'native-apim'; uri = $apimUri; address = $apimAddress; version = [version]'1.1'; policy = [Net.Http.HttpVersionPolicy]::RequestVersionExact }
    )) {
        $client = New-ControlHttpClient $target.uri $target.address
        $clients.Add($client)
        foreach ($model in $models) {
            $probes.Add((Invoke-ControlStream $client $target.uri $target.boundary $model.role $model.name $key $target.version $target.policy))
        }
    }
    $key = $null
    $report.backendHttpVersionMatchesForwardPolicy = $backendVersion.ToString()
    if (-not $GatewayOnly) {
    try {
        $script:ControlReadStage = 'backend-token'
        $tokenResult = Invoke-ControlAzureRead @('account', 'get-access-token', '--resource', $audience, '--only-show-errors', '--output', 'json')
        if ($tokenResult.tenant -ine $TenantId.ToString() -or $tokenResult.subscription -ine $SubscriptionId.ToString()) {
            throw [InvalidOperationException]::new('Backend token context does not match the protected environment.')
        }
        $backendToken = [string]$tokenResult.accessToken
        $tokenResult = $null
        Register-ControlCredentialMask $backendToken
    } catch [InvalidOperationException] {
        $backendToken = $null
        $tokenResult = $null
        foreach ($model in $models) { $probes.Add([pscustomobject]@{ boundary = 'backend'; modelRole = $model.role; captureStatus = 'authentication-unavailable'; stream = $null }) }
    }
    if ($backendToken) {
        $client = New-ControlHttpClient $backendUri $backendAddress
        $clients.Add($client)
        foreach ($model in $models) {
            $probes.Add((Invoke-ControlStream $client $backendUri backend $model.role $model.name $backendToken $backendVersion $backendVersionPolicy))
        }
    }
    }
    $report.captureComplete = Test-ControlCaptureComplete $probes.ToArray() -GatewayOnly:$GatewayOnly
    }
} catch [InvalidOperationException] {
    $report.setupStatus = 'failed'
    $report.setupFailureType = 'InvalidOperationException'
    $report.setupReason = $_.Exception.Message
} finally {
    foreach ($client in $clients) { $client.Dispose() }
    $key = $null
    $backendToken = $null
    $tokenResult = $null
    $report.probes = $probes.ToArray()
    $report.managementReads = $script:ControlReadTrace.ToArray()
    $report.privateEndpointShapes = $script:ControlEndpointShapes.ToArray()
    $json = $report | ConvertTo-Json -Depth 12
    Write-Output 'BYOK_STREAM_CONTROL_REPORT_BEGIN'
    Write-Output $json
    Write-Output 'BYOK_STREAM_CONTROL_REPORT_END'
    $json | Set-Content -LiteralPath $OutputPath -Encoding utf8
}
if (-not ($report.captureComplete -or ($ManagementOnly -and $report.managementComplete))) { throw 'Boundary capture is incomplete; inspect the sanitized report. No permissions or isolation were changed.' }
if ($ManagementOnly) { Write-Output 'Verified management bindings only; no CI key, backend token or inference requested.' }
elseif ($GatewayOnly) { Write-Output 'Captured four completed ACA/APIM Responses controls; no backend token requested. This is not full release or native IDE acceptance.' }
else { Write-Output 'Captured six completed Responses boundary controls; this is not native IDE acceptance.' }
