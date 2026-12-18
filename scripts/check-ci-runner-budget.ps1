#requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Live')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Live')][int]$JobTimeoutMinutes,
    [Parameter(Mandatory, ParameterSetName = 'Definitions')][switch]$DefinitionsOnly
)

$ErrorActionPreference = 'Stop'

function Assert-CiRunnerBudget {
    param([string]$ReplicaTimeoutSeconds, [int]$JobTimeoutMinutes)
    [int]$seconds = 0
    if ($JobTimeoutMinutes -le 0 -or
        -not [int]::TryParse($ReplicaTimeoutSeconds, [Globalization.NumberStyles]::None,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds) -or $seconds -le 0) {
        throw 'Runner execution lifetime metadata is missing or invalid; adopt the verified runner configuration before using this workflow.'
    }
    $reserveSeconds = 900
    $requiredSeconds = [long]$JobTimeoutMinutes * 60 + $reserveSeconds
    if ($seconds -lt $requiredSeconds) {
        throw 'Runner execution lifetime is shorter than the job budget plus 15 minutes of startup/cleanup headroom; no work was started.'
    }
    [ordered]@{
        test = 'ci-runner-budget'
        allowed = $true
        jobTimeoutMinutes = $JobTimeoutMinutes
        replicaTimeoutSeconds = $seconds
        reserveSeconds = $reserveSeconds
    }
}

if ($DefinitionsOnly) { return }

# The container's startup contract cannot be upgraded by changing the Job definition mid-execution.
Assert-CiRunnerBudget $env:BYOK_RUNNER_REPLICA_TIMEOUT_SECONDS $JobTimeoutMinutes | ConvertTo-Json -Compress
exit 0
