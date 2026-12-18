#requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Live')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Live')][ValidateSet('comm-dev','gov-dev','comm-pilot','gov-pilot')][string]$EnvironmentName,
    [Parameter(Mandatory, ParameterSetName = 'Live')][guid]$SubscriptionId,
    [Parameter(Mandatory, ParameterSetName = 'Live')][ValidateSet('AzureCloud','AzureUSGovernment')][string]$Cloud,
    [Parameter(ParameterSetName = 'Live')][switch]$IncludeCallerTransition,
    [Parameter(ParameterSetName = 'Live')][switch]$IncludeActiveDeployments,
    [Parameter(Mandatory, ParameterSetName = 'Definitions')][switch]$DefinitionsOnly
)

$ErrorActionPreference = 'Stop'

function Assert-PrivateClientLifecycleState {
    param([int]$StatusCode, $Group, [string]$ExpectedGroupId, [bool]$IncludeCallerTransition = $false)
    if ($StatusCode -eq 404 -and $Group -is [Collections.IDictionary] -and
        $Group.error -is [Collections.IDictionary] -and $Group.error.code -is [string] -and
        $Group.error.code -ceq 'ResourceGroupNotFound') { return }
    if ($StatusCode -ne 200 -or $Group -isnot [Collections.IDictionary] -or
        $Group.id -isnot [string] -or $Group.id -ine $ExpectedGroupId -or
        $Group.properties -isnot [Collections.IDictionary] -or $Group.properties.provisioningState -isnot [string] -or
        $Group.properties.provisioningState -cne 'Succeeded' -or
        ($null -ne $Group.tags -and $Group.tags -isnot [Collections.IDictionary])) {
        throw 'Private client-access lifecycle state cannot be verified.'
    }
    if (@($Group.tags.Keys | Where-Object {$_ -ieq 'byokPrivateClientAccess'}).Count) {
        throw 'Private client access requires cleanup before mutation.'
    }
    if ($IncludeCallerTransition -and @($Group.tags.Keys | Where-Object {$_ -ieq 'byokCallerTransition'}).Count) {
        throw 'Caller transition requires reconciliation before mutation.'
    }
}

function Read-PrivateClientDeploymentCollection {
    param([string]$CollectionUrl, [scriptblock]$ReadPage)
    $origin = [uri]$CollectionUrl
    if (-not $origin.IsAbsoluteUri -or $origin.Scheme -cne 'https' -or $origin.Port -ne 443 -or
        $origin.Host -cnotin @('management.azure.com', 'management.usgovcloudapi.net') -or
        $origin.UserInfo -or $origin.Fragment -or -not $origin.AbsolutePath.EndsWith('/providers/Microsoft.Resources/deployments', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Deployment inventory cannot be verified.'
    }
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $items = [Collections.Generic.List[object]]::new()
    $url = $CollectionUrl
    while ($url) {
        $pageUri = [uri]$url
        if (-not $pageUri.IsAbsoluteUri -or $pageUri.Scheme -cne $origin.Scheme -or
            $pageUri.Host -ine $origin.Host -or $pageUri.Port -ne $origin.Port -or
            $pageUri.AbsolutePath -ine $origin.AbsolutePath -or $pageUri.UserInfo -or $pageUri.Fragment -or
            $visited.Count -ge 32 -or -not $visited.Add($pageUri.AbsoluteUri)) {
            throw 'Deployment inventory cannot be verified.'
        }
        $page = & $ReadPage $pageUri.AbsoluteUri
        if ($page -isnot [Collections.IDictionary] -or $page.status -ne 200 -or
            $page.body -isnot [Collections.IDictionary] -or $page.body.value -isnot [array]) {
            throw 'Deployment inventory cannot be verified.'
        }
        foreach ($item in $page.body.value) {
            if ($item -isnot [Collections.IDictionary] -or $item.id -isnot [string] -or
                $item.name -isnot [string] -or [string]::IsNullOrWhiteSpace($item.name) -or
                $item.name -match '[/\\?#]' -or $item.id -ine ($origin.AbsolutePath + '/' + $item.name) -or
                $item.type -isnot [string] -or $item.type -ine 'Microsoft.Resources/deployments' -or
                $item.properties -isnot [Collections.IDictionary] -or
                $item.properties.provisioningState -isnot [string] -or [string]::IsNullOrWhiteSpace($item.properties.provisioningState) -or
                -not $ids.Add($item.id)) {
                throw 'Deployment inventory cannot be verified.'
            }
            $items.Add($item)
        }
        if ($null -ne $page.body.nextLink -and $page.body.nextLink -isnot [string]) {
            throw 'Deployment inventory cannot be verified.'
        }
        $url = $page.body.nextLink
    }
    return ,$items.ToArray()
}

function Assert-PrivateClientDeploymentQuiescence {
    param([object[]]$Parents, [object[]]$Nested, [string]$EnvironmentName)
    if ($null -eq $Parents -or $null -eq $Nested -or $EnvironmentName -cnotin @('comm-dev', 'gov-dev', 'comm-pilot', 'gov-pilot')) {
        throw 'Deployment inventory cannot be verified.'
    }
    $terminal = @('Succeeded', 'Failed', 'Canceled', 'Cancelled')
    foreach ($parent in $Parents) {
        if ($parent -isnot [Collections.IDictionary] -or $parent.properties -isnot [Collections.IDictionary] -or
            $parent.properties.provisioningState -isnot [string] -or [string]::IsNullOrWhiteSpace($parent.properties.provisioningState) -or
            ($null -ne $parent.properties.parameters -and $parent.properties.parameters -isnot [Collections.IDictionary])) {
            throw 'Deployment inventory cannot be verified.'
        }
        $parameters = $parent.properties.parameters
        foreach ($name in @('envName', 'namePrefix')) {
            if ($parameters -and $parameters.Contains($name) -and
                ($parameters[$name] -isnot [Collections.IDictionary] -or $parameters[$name].value -isnot [string])) {
                throw 'Deployment inventory cannot be verified.'
            }
        }
        if (($parameters.envName.value -ieq $EnvironmentName -and -not $parameters.Contains('namePrefix')) -or
            ($parameters.namePrefix.value -ieq 'copilot-byok' -and -not $parameters.Contains('envName'))) {
            throw 'Deployment inventory cannot be verified.'
        }
        if ($parameters.envName.value -ieq $EnvironmentName -and $parameters.namePrefix.value -ieq 'copilot-byok' -and
            $parent.properties.provisioningState -notin $terminal) {
            throw 'Active ARM deployments require reconciliation before mutation.'
        }
    }
    foreach ($deployment in $Nested) {
        if ($deployment -isnot [Collections.IDictionary] -or $deployment.properties -isnot [Collections.IDictionary] -or
            $deployment.properties.provisioningState -isnot [string] -or [string]::IsNullOrWhiteSpace($deployment.properties.provisioningState)) {
            throw 'Deployment inventory cannot be verified.'
        }
        if ($deployment.properties.provisioningState -notin $terminal) {
            throw 'Active ARM deployments require reconciliation before mutation.'
        }
    }
}

function Assert-PrivateClientArmQuiescence {
    param([string]$Arm, [string]$GroupId, [bool]$GroupExists, [string]$EnvironmentName, [scriptblock]$ReadPage)
    $subscriptionPath = $GroupId.Substring(0, $GroupId.IndexOf('/resourceGroups/', [StringComparison]::OrdinalIgnoreCase))
    $parents = Read-PrivateClientDeploymentCollection ($Arm + $subscriptionPath + '/providers/Microsoft.Resources/deployments?api-version=2022-09-01') $ReadPage
    $nested = @()
    if ($GroupExists) {
        $nested = Read-PrivateClientDeploymentCollection ($Arm + $GroupId + '/providers/Microsoft.Resources/deployments?api-version=2022-09-01') $ReadPage
    }
    Assert-PrivateClientDeploymentQuiescence $parents $nested $EnvironmentName
}

function Invoke-PrivateClientLifecycleAzureRead {
    param([string[]]$Arguments, [switch]$RawResult)
    $launcher = Get-Command az -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $executable = $launcher.Source
    if ($IsWindows -and [IO.Path]::GetExtension($executable) -in @('.cmd','.bat')) {
        $executable = Join-Path (Split-Path (Split-Path $executable)) 'python.exe'
        $Arguments = @('-m','azure.cli') + $Arguments
    }
    $start = [Diagnostics.ProcessStartInfo]::new($executable)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $start.Environment['PYTHONIOENCODING'] = 'utf-8'
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $output = $stdout.GetAwaiter().GetResult()
        $errorOutput = $stderr.GetAwaiter().GetResult()
        if ($RawResult) { return @{exitCode = $process.ExitCode;stdout = $output;stderr = $errorOutput} }
        if ($process.ExitCode -ne 0) { throw 'Private client-access lifecycle state cannot be verified.' }
        $output | ConvertFrom-Json -AsHashtable -Depth 30
    } finally { $process.Dispose();$output = $null;$errorOutput = $null }
}

if ($DefinitionsOnly) { return }

$client = $null
$token = $null
try {
    $expectedCloud = if ($EnvironmentName.StartsWith('gov-', [StringComparison]::Ordinal)) { 'AzureUSGovernment' } else { 'AzureCloud' }
    if ($Cloud -cne $expectedCloud -or $SubscriptionId -eq [guid]::Empty) { throw 'Private client-access lifecycle state cannot be verified.' }
    $account = Invoke-PrivateClientLifecycleAzureRead @('account','show','--subscription',$SubscriptionId.ToString(),'--output','json')
    if ($account.id -ine $SubscriptionId.ToString() -or $account.environmentName -cne $Cloud) { throw 'Private client-access lifecycle state cannot be verified.' }
    $groupId = '/subscriptions/' + $SubscriptionId.ToString() + '/resourceGroups/rg-copilot-byok-' + $EnvironmentName
    $arm = if ($Cloud -ceq 'AzureUSGovernment') { 'https://management.usgovcloudapi.net' } else { 'https://management.azure.com' }
    $token = Invoke-PrivateClientLifecycleAzureRead @('account','get-access-token','--subscription',$SubscriptionId.ToString(),'--resource-type','arm','--output','json')
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token.accessToken)
    $client.DefaultRequestHeaders.Accept.ParseAdd('application/json')
    $token = $null
    $response = $client.GetAsync($arm + $groupId + '?api-version=2022-09-01').GetAwaiter().GetResult()
    try {
        $group = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable -Depth 30
        Assert-PrivateClientLifecycleState ([int]$response.StatusCode) $group $groupId -IncludeCallerTransition:$IncludeCallerTransition
        $groupExists = [int]$response.StatusCode -eq 200
    } finally { $response.Dispose() }
    if ($IncludeActiveDeployments) {
        $readPage = {
            param($url)
            $pageResponse = $client.GetAsync($url).GetAwaiter().GetResult()
            try {
                @{
                    status = [int]$pageResponse.StatusCode
                    body = ($pageResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable -Depth 30)
                }
            } finally { $pageResponse.Dispose() }
        }
        Assert-PrivateClientArmQuiescence $arm $groupId $groupExists $EnvironmentName $readPage
    }
    $result = @{test = 'private-client-access-lifecycle';allowed = $true;environment = $EnvironmentName}
    if ($IncludeActiveDeployments) { $result.deploymentStateVerified = $true }
    $result | ConvertTo-Json -Compress
} catch {
    $held = $_.Exception.Message -cin @('Private client access requires cleanup before mutation.','Caller transition requires reconciliation before mutation.')
    $result = @{test = 'private-client-access-lifecycle';allowed = $false;held = $held;rawInputsSuppressed = $true}
    if ($IncludeActiveDeployments) {
        $result.reason = if ($_.Exception.Message -ceq 'Active ARM deployments require reconciliation before mutation.') { 'active-deployments' } else { 'lifecycle-state-unverifiable' }
    }
    $result | ConvertTo-Json -Compress
    exit 2
} finally {
    if ($client) { $client.Dispose() }
    $token = $null
    $account = $null
    $group = $null
}
exit 0