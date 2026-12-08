#requires -Version 7.4
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../check-ci-runner-budget.ps1') -DefinitionsOnly
. (Join-Path $PSScriptRoot '../check-private-client-access-hold.ps1') -DefinitionsOnly
$checks = 0

function Assert-Outcome {
    param([string]$Name, [scriptblock]$Action, [string]$ExpectedError = '')
    $failure = ''
    try { $null = & $Action } catch { $failure = $_.Exception.Message }
    if ($failure -cne $ExpectedError) { throw "Unexpected guard outcome: $Name ($failure)" }
}

$budgetCases = @(
    @{name='teardown-boundary'; seconds='8100'; minutes=120; allowed=$true},
    @{name='one-second-short'; seconds='8099'; minutes=120; allowed=$false},
    @{name='dev-on-pilot'; seconds='8100'; minutes=90; allowed=$true},
    @{name='dev-boundary'; seconds='6300'; minutes=90; allowed=$true},
    @{name='old-execution-after-job-update'; seconds='4500'; minutes=90; allowed=$false},
    @{name='caller-transition'; seconds='4500'; minutes=60; allowed=$true},
    @{name='dev-smoke'; seconds='4500'; minutes=15; allowed=$true},
    @{name='missing-metadata'; seconds=$null; minutes=90; allowed=$false},
    @{name='empty-metadata'; seconds=''; minutes=90; allowed=$false},
    @{name='non-numeric'; seconds='invalid'; minutes=90; allowed=$false},
    @{name='whitespace'; seconds=' 8100'; minutes=90; allowed=$false},
    @{name='signed'; seconds='+8100'; minutes=90; allowed=$false},
    @{name='decimal'; seconds='8100.0'; minutes=90; allowed=$false},
    @{name='negative'; seconds='-8100'; minutes=90; allowed=$false},
    @{name='zero'; seconds='0'; minutes=90; allowed=$false},
    @{name='overflow'; seconds='2147483648'; minutes=90; allowed=$false},
    @{name='large-overflow'; seconds='99999999999999999999999'; minutes=90; allowed=$false},
    @{name='zero-job'; seconds='8100'; minutes=0; allowed=$false},
    @{name='negative-job'; seconds='8100'; minutes=-1; allowed=$false},
    @{name='job-arithmetic-overflow'; seconds='2147483647'; minutes=2147483647; allowed=$false}
)
foreach ($case in $budgetCases) {
    $result = $null
    $failure = ''
    try { $result = Assert-CiRunnerBudget $case.seconds $case.minutes } catch { $failure = $_.Exception.Message }
    if (($failure -eq '') -ne $case.allowed -or
        ($case.allowed -and ($result.allowed -ne $true -or $result.reserveSeconds -ne 900 -or
            $result.replicaTimeoutSeconds -ne [int]$case.seconds -or $result.jobTimeoutMinutes -ne $case.minutes -or
            $result.Keys.Count -ne 5))) {
        throw ('Runner budget boundary failed: ' + $case.name)
    }
    $checks++
}

$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$pwsh = (Get-Command pwsh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$bash = if ($IsWindows) { Join-Path $env:ProgramFiles 'Git\bin\bash.exe' } else {
    (Get-Command bash -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
}
if (-not (Test-Path -LiteralPath $bash -PathType Leaf)) { throw 'Bash is required for lifecycle wrapper regressions.' }
foreach ($shell in @('PowerShell', 'Bash')) {
    foreach ($case in @($budgetCases[0], $budgetCases[1], $budgetCases[4], $budgetCases[7], $budgetCases[12])) {
        $start = [Diagnostics.ProcessStartInfo]::new($(if ($shell -ceq 'PowerShell') { $pwsh } else { $bash }))
        $start.UseShellExecute = $false
        $start.WorkingDirectory = $root
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        if ($null -eq $case.seconds) { $null = $start.Environment.Remove('BYOK_RUNNER_REPLICA_TIMEOUT_SECONDS') } else {
            $start.Environment['BYOK_RUNNER_REPLICA_TIMEOUT_SECONDS'] = $case.seconds
        }
        [string[]]$arguments = if ($shell -ceq 'PowerShell') {
            @('-NoProfile', '-NonInteractive', '-File', (Join-Path $root 'scripts/check-ci-runner-budget.ps1'))
        } else { @('scripts/check-ci-runner-budget.sh') }
        foreach ($argument in ($arguments + @('-JobTimeoutMinutes', [string]$case.minutes))) { $start.ArgumentList.Add($argument) }
        $process = [Diagnostics.Process]::Start($start)
        try {
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(30000)) { $process.Kill($true); throw 'Budget wrapper fixture timed out.' }
            $output = $stdout.GetAwaiter().GetResult()
            $errorOutput = $stderr.GetAwaiter().GetResult()
            if (($process.ExitCode -eq 0) -ne $case.allowed -or
                ($case.allowed -and (($output | ConvertFrom-Json).allowed -ne $true -or $errorOutput)) -or
                (-not $case.allowed -and (-not $errorOutput -or $output -match '"allowed"\s*:\s*true'))) {
                throw "Budget wrapper failed: $shell $($case.name) (exit=$($process.ExitCode); $errorOutput)"
            }
        } finally { $process.Dispose() }
        $checks++
    }
}

$subscription = '/subscriptions/' + [guid]::NewGuid().ToString()
$groupId = $subscription + '/resourceGroups/rg-copilot-byok-comm-dev'
$parentPath = $subscription + '/providers/Microsoft.Resources/deployments'
$nestedPath = $groupId + '/providers/Microsoft.Resources/deployments'
$invalid = 'Deployment inventory cannot be verified.'
$active = 'Active ARM deployments require reconciliation before mutation.'
$invalidGroup = 'Private client-access lifecycle state cannot be verified.'
foreach ($case in @(
    @{name='verified-absence'; status=404; body=@{error=@{code='ResourceGroupNotFound'}}; expected=''},
    @{name='unrelated-404'; status=404; body=@{error=@{code='NotFound'}}; expected=$invalidGroup},
    @{name='malformed-404'; status=404; body=@(@{error=@{code='ResourceGroupNotFound'}}); expected=$invalidGroup},
    @{name='array-error-code'; status=404; body=@{error=@{code=@('ResourceGroupNotFound')}}; expected=$invalidGroup},
    @{name='array-group-id'; status=200; body=@{id=@($groupId); properties=@{provisioningState='Succeeded'}}; expected=$invalidGroup},
    @{name='array-group-state'; status=200; body=@{id=$groupId; properties=@{provisioningState=@('Succeeded')}}; expected=$invalidGroup},
    @{name='array-group-properties'; status=200; body=@{id=$groupId; properties=@(@{provisioningState='Succeeded'})}; expected=$invalidGroup}
)) {
    Assert-Outcome $case.name { Assert-PrivateClientLifecycleState $case.status $case.body $groupId } $case.expected
    $checks++
}

function New-DeploymentFixture {
    param([string]$Path, [string]$State = 'Succeeded', [string]$Name = 'fixture')
    @{
        id = $Path + '/' + $Name
        name = $Name
        type = 'Microsoft.Resources/deployments'
        properties = @{
            provisioningState = $State
            parameters = @{envName=@{value='comm-dev'}; namePrefix=@{value='copilot-byok'}}
        }
    }
}

foreach ($state in @('Succeeded', 'Failed', 'Canceled', 'Cancelled', 'Accepted', 'Running', 'Creating', 'Updating', 'Deleting', 'Canceling', 'Unknown', '', $null)) {
    $expected = if ([string]::IsNullOrWhiteSpace($state)) { $invalid } elseif ($state -in @('Succeeded','Failed','Canceled','Cancelled')) { '' } else { $active }
    $deployment = New-DeploymentFixture $parentPath $state
    Assert-Outcome "parent-$state" { Assert-PrivateClientDeploymentQuiescence @($deployment) @() 'comm-dev' } $expected
    $deployment = New-DeploymentFixture $nestedPath $state
    Assert-Outcome "nested-$state" { Assert-PrivateClientDeploymentQuiescence @() @($deployment) 'comm-dev' } $expected
    $checks += 2
}
foreach ($case in @('other-env', 'other-prefix', 'no-project-parameters', 'uppercase-project', 'missing-env', 'missing-prefix', 'invalid-parameters', 'invalid-env', 'invalid-prefix')) {
    $deployment = New-DeploymentFixture $parentPath 'Running'
    $expected = ''
    switch ($case) {
        'other-env' { $deployment.properties.parameters.envName.value = 'gov-dev' }
        'other-prefix' { $deployment.properties.parameters.namePrefix.value = 'unrelated-fixture' }
        'no-project-parameters' { $deployment.properties.parameters = @{} }
        'uppercase-project' { $deployment.properties.parameters.envName.value = 'COMM-DEV'; $expected = $active }
        'missing-env' { $deployment.properties.parameters.Remove('envName'); $expected = $invalid }
        'missing-prefix' { $deployment.properties.parameters.Remove('namePrefix'); $expected = $invalid }
        'invalid-parameters' { $deployment.properties.parameters = 'malformed'; $expected = $invalid }
        'invalid-env' { $deployment.properties.parameters.envName = @('comm-dev'); $expected = $invalid }
        'invalid-prefix' { $deployment.properties.parameters.namePrefix.value = $null; $expected = $invalid }
    }
    Assert-Outcome $case { Assert-PrivateClientDeploymentQuiescence @($deployment) @() 'comm-dev' } $expected
    $checks++
}
Assert-Outcome 'null-parents' { Assert-PrivateClientDeploymentQuiescence $null @() 'comm-dev' } $invalid
Assert-Outcome 'null-nested' { Assert-PrivateClientDeploymentQuiescence @() $null 'comm-dev' } $invalid
$checks += 2

foreach ($hostName in @('management.azure.com', 'management.usgovcloudapi.net')) {
    $baseUrl = 'https://' + $hostName + $parentPath + '?api-version=2022-09-01'
    foreach ($case in @('empty', 'single', 'paged', 'explicit-port', 'case-sensitive-token', 'null-value', 'missing-value', 'object-value', 'null-page',
        'malformed-body', 'unauthorized', 'forbidden', 'not-found', 'redirect', 'server-error', 'transport-error',
        'bad-item', 'array-item-type', 'wrong-item-scope', 'missing-state', 'duplicate-item', 'duplicate-page', 'page-cycle', 'page-limit',
        'relative-link', 'http-link', 'foreign-host', 'foreign-path', 'foreign-port', 'user-info', 'fragment', 'invalid-link')) {
        $item = New-DeploymentFixture $parentPath
        $responses = @(@{status=200; body=@{value=@($item)}})
        $expected = $invalid
        $expectedCalls = 1
        $expectedCount = 1
        switch ($case) {
            'empty' { $responses[0].body.value = @(); $expected = ''; $expectedCount = 0 }
            'single' { $expected = '' }
            { $_ -in @('paged','explicit-port') } {
                $next = $baseUrl + '&$skiptoken=next'
                if ($case -ceq 'explicit-port') { $next = $next.Replace($hostName, $hostName + ':443') }
                $responses[0].body.nextLink = $next
                $responses += @{status=200; body=@{value=@((New-DeploymentFixture $parentPath 'Failed' 'second'))}}
                $expected = ''; $expectedCalls = 2; $expectedCount = 2
            }
            'case-sensitive-token' {
                $responses[0].body.nextLink = $baseUrl + '&$skiptoken=A'
                $responses += @{status=200; body=@{value=@(); nextLink=($baseUrl + '&$skiptoken=a')}}
                $responses += @{status=200; body=@{value=@()}}
                $expected = ''; $expectedCalls = 3
            }
            'null-value' { $responses[0].body.value = $null }
            'missing-value' { $responses[0].body.Remove('value') }
            'object-value' { $responses[0].body.value = $item }
            'null-page' { $responses = @($null) }
            'malformed-body' { $responses[0].body = 'not-json' }
            'unauthorized' { $responses[0].status = 401 }
            'forbidden' { $responses[0].status = 403 }
            'not-found' { $responses[0].status = 404 }
            'redirect' { $responses[0].status = 302 }
            'server-error' { $responses[0].status = 500 }
            'transport-error' { $responses = @() }
            'bad-item' { $responses[0].body.value = @($null) }
            'array-item-type' { $item.type = @('Microsoft.Resources/deployments') }
            'wrong-item-scope' { $item.id = $nestedPath + '/fixture' }
            'missing-state' { $item.properties.Remove('provisioningState') }
            'duplicate-item' { $responses[0].body.value = @($item, $item) }
            'duplicate-page' {
                $responses[0].body.nextLink = $baseUrl + '&$skiptoken=next'
                $responses += @{status=200; body=@{value=@($item)}}
                $expectedCalls = 2
            }
            'page-cycle' { $responses[0].body.nextLink = $baseUrl }
            'page-limit' {
                $responses = @(1..32 | ForEach-Object { @{status=200; body=@{value=@(); nextLink=($baseUrl + '&$skiptoken=' + $_)}} })
                $expectedCalls = 32
            }
            'relative-link' { $responses[0].body.nextLink = '/relative' }
            'http-link' { $responses[0].body.nextLink = $baseUrl.Replace('https:', 'http:') }
            'foreign-host' { $responses[0].body.nextLink = $baseUrl.Replace($hostName, 'example.invalid') }
            'foreign-path' { $responses[0].body.nextLink = $baseUrl.Replace($parentPath, $nestedPath) }
            'foreign-port' { $responses[0].body.nextLink = $baseUrl.Replace($hostName, $hostName + ':444') }
            'user-info' { $responses[0].body.nextLink = $baseUrl.Replace('https://', 'https://fixture@') }
            'fragment' { $responses[0].body.nextLink = $baseUrl + '#fragment' }
            'invalid-link' { $responses[0].body.nextLink = @{malformed=$true} }
        }
        $calls = [Collections.Generic.List[string]]::new()
        $read = {
            param($requestUrl)
            $calls.Add($requestUrl)
            if ($calls.Count -gt $responses.Count) { throw 'Deployment inventory cannot be verified.' }
            $responses[$calls.Count - 1]
        }.GetNewClosure()
        $result = $null
        $failure = ''
        try { $result = Read-PrivateClientDeploymentCollection $baseUrl $read } catch { $failure = $_.Exception.Message }
        if ($failure -cne $expected -or $calls.Count -ne $expectedCalls -or
            (-not $expected -and ($result -isnot [array] -or $result.Count -ne $expectedCount))) {
            throw "Collection fixture failed: $hostName $case ($failure; calls=$($calls.Count))"
        }
        $checks++
    }
}

foreach ($groupExists in @($false, $true)) {
    foreach ($state in @('Succeeded', 'Running')) {
        $parent = New-DeploymentFixture $parentPath $state
        $calls = [Collections.Generic.List[string]]::new()
        $read = {
            param($requestUrl)
            $calls.Add($requestUrl)
            if (([uri]$requestUrl).AbsolutePath -ceq $parentPath) { return @{status=200; body=@{value=@($parent)}} }
            if (([uri]$requestUrl).AbsolutePath -ceq $nestedPath) { return @{status=200; body=@{value=@()}} }
            throw 'Deployment inventory cannot be verified.'
        }.GetNewClosure()
        $expected = if ($state -ceq 'Running') { $active } else { '' }
        Assert-Outcome "group-exists-$groupExists-parent-$state" {
            Assert-PrivateClientArmQuiescence 'https://management.azure.com' $groupId $groupExists 'comm-dev' $read
        } $expected
        if ($calls.Count -ne $(if ($groupExists) { 2 } else { 1 })) { throw 'An absent resource group bypassed parent verification.' }
        $checks++
    }
}

$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../check-private-client-access-hold.ps1') -Raw
if ($source -notmatch '\$handler\.AllowAutoRedirect = \$false' -or
    $source -notmatch 'if \(\$IncludeActiveDeployments\)' -or
    $source -notmatch 'reason = if .*active-deployments' -or
    $source -notmatch 'finally \{ \$pageResponse\.Dispose\(\) \}') {
    throw 'Live ARM reads must remain opt-in, nonredirecting, sanitized and disposable.'
}
$checks++
Write-Output "PASS: $checks offline runner-budget, wrapper, ARM-state and pagination scenarios; no Azure calls."
