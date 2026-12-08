#requires -Version 7.4
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$psSource = Get-Content -LiteralPath (Join-Path $root 'scripts/smoke-test.ps1') -Raw
$shSource = (Get-Content -LiteralPath (Join-Path $root 'scripts/smoke-test.sh') -Raw).Replace("`r`n", "`n")
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($psSource, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'PowerShell smoke source does not parse.' }
$definition = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-TokenLimitProbe'
}, $false))
if ($definition.Count -ne 1) { throw 'Expected one PowerShell token-limit probe.' }
. ([scriptblock]::Create($definition[0].Extent.Text))
$start = $shSource.IndexOf("token_limit_probe() {`n", [StringComparison]::Ordinal)
$end = $shSource.IndexOf("`n# ---------- assertion 5:", [StringComparison]::Ordinal)
if ($start -lt 0 -or $end -le $start) { throw 'Bash token-limit probe boundary is missing.' }
$bashDefinition = $shSource.Substring($start, $end - $start)
if ($psSource -notmatch '\$OversizedTokens\s*=\s*8000' -or $psSource -notmatch '\$TokenBurstMax\s*=\s*20' -or
    $shSource -notmatch '(?m)^OVERSIZED_TOKENS=8000$' -or $shSource -notmatch '(?m)^TOKEN_BURST_MAX=20$') {
    throw 'The production token-burst limits changed.'
}

$cases = @(
    @{name='completed-policy-429'; steps=@(@{status=200; exit=0; body='fresh'}, @{status=429; exit=0; body='fresh'}); outcome='PASS'; detail='HTTP 429 after burst'}
    @{name='timeout-after-success'; steps=@(@{status=200; exit=0; body='stale'}, @{status=100; exit=28; body='none'}); outcome='FAIL'; detail='transport failure'}
    @{name='partial-429-is-not-acceptance'; steps=@(@{status=429; exit=28; body='partial'}); outcome='FAIL'; detail='transport failure'}
    @{name='connection-failure'; steps=@(@{status=0; exit=7; body='none'}); outcome='FAIL'; detail='transport failure'}
    @{name='interim-response-only'; steps=@(@{status=100; exit=0; body='none'}); outcome='FAIL'; detail='(?:incomplete HTTP response|expected 429)'}
    @{name='backend-capacity-429'; steps=@(@{status=429; exit=0; body='backend'}); outcome='FAIL'; detail='MODEL DEPLOYMENT'}
    @{name='completed-http-error'; steps=@(@{status=401; exit=0; body='fresh'}); outcome='FAIL'; detail='expected 429'}
    @{name='burst-ceiling'; steps=@(@{status=200; exit=0; body='fresh'}, @{status=200; exit=0; body='fresh'}, @{status=200; exit=0; body='fresh'}); outcome='FAIL'; detail='expected 429'}
    @{name='production-prompt-size'; steps=@(@{status=429; exit=0; body='fresh'}); outcome='PASS'; detail='HTTP 429 after burst'; promptTokens=8000}
)
$state = @{}

function Write-Pass { param($Name, $Detail) $state.results.Add(@{name=$Name;outcome='PASS';detail=$Detail}) }
function Write-Fail { param($Name, $Detail) $state.results.Add(@{name=$Name;outcome='FAIL';detail=$Detail}) }
function Invoke-WebRequest {
    [CmdletBinding()]
    param($Method, $Uri, $Headers, $ContentType, $Body, $TimeoutSec, [switch]$SkipHttpErrorCheck)
    $state.calls++
    $payload = $Body | ConvertFrom-Json
    if ($Method -cne 'Post' -or $Uri -cne 'https://example.invalid/openai/v1/chat/completions' -or
        $Headers['api-key'] -cne 'fixture-key' -or $ContentType -cne 'application/json' -or
        $TimeoutSec -ne 30 -or -not $SkipHttpErrorCheck -or $PSBoundParameters.ErrorAction -cne 'Stop' -or
        $payload.model -cne 'fixture-model' -or $payload.max_completion_tokens -ne 16 -or
        $payload.messages.Count -ne 1 -or $payload.messages[0].role -cne 'user' -or
        $payload.messages[0].content -cne ('token ' * $state.promptTokens)) {
        $state.contractFailed = $true
        throw 'Unexpected mocked request contract.'
    }
    if ($state.calls -gt $state.steps.Count) { throw 'Unexpected additional request.' }
    $step = $state.steps[$state.calls - 1]
    if ($step.exit -ne 0) { throw [TimeoutException]::new('PRIVATE_ERROR_DETAILS') }
    $content = switch ($step.body) {
        'backend' { 'pricing tier fixture' }
        'stale' { 'STALE_BODY' }
        'none' { '' }
        default { 'CURRENT_BODY' }
    }
    [pscustomobject]@{StatusCode=$step.status;Content=$content;Headers=@{'Retry-After'='60'}}
}

function Assert-ProbeResult {
    param($Case, [string]$Outcome, [string]$Detail, [int]$Requests)
    if ($Outcome -cne $Case.outcome -or $Requests -ne $Case.steps.Count -or $Detail -notmatch $Case.detail) {
        throw "Unexpected outcome or request count: $($Case.name): $Outcome, $Requests, $Detail"
    }
    if ($Detail -notmatch ("attempt=" + $Requests + '/3(?:;|\b)') -or $Detail -notmatch 'elapsed=[0-9]+(?:\.[0-9]+)?s' -or
        $Detail -match 'STALE_BODY|PARTIAL_BODY|PRIVATE_ERROR|fixture-key') {
        throw "Missing transfer evidence or leaked stale/private data: $($Case.name)"
    }
}

$bashFixture = @'
set -uo pipefail
trap '' PIPE
export TMPDIR="$(pwd -P)"
IFS=, read -r -a statuses <<< "$1"
IFS=, read -r -a exits <<< "$2"
IFS=, read -r -a bodies <<< "$3"
fixture_mode="$4"
PRIMARY_MODEL=fixture-model
OVERSIZED_TOKENS="$5"
TOKEN_BURST_MAX=3
APIM_GW=https://example.invalid
printf '0' > requests
add_result() { printf '%s|%s|%s\n' "$1" "$2" "$3"; }
jq() {
  if [[ "$fixture_mode" == payload-failure ]]; then return 1; fi
  local prompt="$7"
  if [[ $# -ne 8 || "$1" != -nc || "$2" != --arg || "$3" != m || "$4" != fixture-model ||
        "$5" != --arg || "$6" != p || ${#prompt} -ne $((OVERSIZED_TOKENS * 6)) || -n "${prompt//token /}" ||
        "$8" != '{model:$m, messages:[{role:"user", content:$p}], max_completion_tokens:16}' ]]; then
    printf 'jq contract\n' >> mock-errors
    return 91
  fi
  printf 'fixture-payload'
}
mktemp() {
  if [[ "$fixture_mode" == temp-failure ]]; then return 1; fi
  command mktemp "$@"
}
grep() {
  if [[ "$fixture_mode" == body-read-failure ]]; then return 2; fi
  command grep "$@"
}
curl() {
  local n output_file="" write_out="" max_time="" method="" payload="" url="" insecure=0 key_headers=0 content_headers=0
  n="$(<requests)"
  printf '%s' "$((n + 1))" > requests
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -sk) insecure=1; shift;;
      --max-time) max_time="$2"; shift 2;;
      -o) output_file="$2"; shift 2;;
      -w) write_out="$2"; shift 2;;
      -X) method="$2"; shift 2;;
      -d) payload="$2"; shift 2;;
      -H)
        case "$2" in
          'api-key: fixture-key') key_headers=$((key_headers + 1));;
          'Content-Type: application/json') content_headers=$((content_headers + 1));;
          *) printf 'header contract\n' >> mock-errors;;
        esac
        shift 2;;
      https://example.invalid/openai/v1/chat/completions) url="$1"; shift;;
      *) printf 'unexpected curl argument\n' >> mock-errors; return 91;;
    esac
  done
  if [[ $n -ge ${#statuses[@]} || "$max_time" != 30 || "$method" != POST || "$payload" != fixture-payload ||
        "$write_out" != '%{http_code} %{time_total}' || "$url" != "$APIM_GW/openai/v1/chat/completions" ||
        $insecure -ne 1 || $key_headers -ne 1 || $content_headers -ne 1 ||
        "$output_file" != "$TMPDIR/"* || ! -f "$output_file" ]]; then
    printf 'curl contract\n' >> mock-errors
    return 91
  fi
  if [[ -s "$output_file" ]]; then printf 'stale body was not reset\n' >> mock-errors; fi
  case "${bodies[$n]}" in
    fresh) printf CURRENT_BODY > "$output_file";;
    stale) printf STALE_BODY > "$output_file";;
    partial) printf PARTIAL_BODY > "$output_file";;
    backend) printf 'pricing tier fixture' > "$output_file";;
    none) ;;
    *) printf 'unknown body fixture\n' >> mock-errors; return 91;;
  esac
  if [[ "$fixture_mode" == invalid-metadata ]]; then
    printf PRIVATE_METADATA
  else
    printf '%03d 30.000000' "${statuses[$n]}"
  fi
  return "${exits[$n]}"
}
'@
$bash = if ($IsWindows) {
    Join-Path $env:ProgramFiles 'Git/bin/bash.exe'
} else {
    (Get-Command bash -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
}
if (-not (Test-Path -LiteralPath $bash -PathType Leaf)) { throw 'Bash is required for the offline smoke transport fixtures.' }
$temporaryDirectory = Join-Path ([IO.Path]::GetTempPath()) ('smoke-transport-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temporaryDirectory
$checks = 0
try {
    foreach ($case in $cases) {
        $state.Clear()
        $state.steps = $case.steps
        $state.calls = 0
        $state.contractFailed = $false
        $state.results = [Collections.Generic.List[object]]::new()
        $state.promptTokens = if ($case.promptTokens) { $case.promptTokens } else { 4 }
        $PrimaryModel = 'fixture-model'
        $OversizedTokens = $state.promptTokens
        $TokenBurstMax = 3
        $apimGw = 'https://example.invalid'
        Invoke-TokenLimitProbe -Key 'fixture-key'
        if ($state.contractFailed -or $state.results.Count -ne 1) { throw "PowerShell fixture contract failed: $($case.name)" }
        Assert-ProbeResult $case $state.results[0].outcome $state.results[0].detail $state.calls
        Write-Output "PASS: PowerShell $($case.name)"
        $checks++
    }
    $bashCases = $cases + @(
        @{name='invalid-metadata';steps=@(@{status=429;exit=0;body='fresh'});outcome='FAIL';detail='invalid curl transfer metadata';mode='invalid-metadata'}
        @{name='temp-file-failure';steps=@();outcome='FAIL';detail='cannot create the token-burst response file';mode='temp-failure'}
        @{name='payload-failure';steps=@();outcome='FAIL';detail='cannot prepare the token-burst request';mode='payload-failure'}
        @{name='body-read-failure';steps=@(@{status=429;exit=0;body='fresh'});outcome='FAIL';detail='cannot inspect the completed 429 response';mode='body-read-failure'}
    )
    foreach ($case in $bashCases) {
        $caseDirectory = Join-Path $temporaryDirectory $case.name
        $null = New-Item -ItemType Directory -Path $caseDirectory
        $startInfo = [Diagnostics.ProcessStartInfo]::new($bash)
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.WorkingDirectory = $caseDirectory
        $promptTokens = if ($case.promptTokens) { $case.promptTokens } else { 4 }
        foreach ($argument in @('-s','--',($case.steps.status -join ','),($case.steps.exit -join ','),($case.steps.body -join ','),[string]$case.mode,[string]$promptTokens)) {
            $startInfo.ArgumentList.Add($argument)
        }
        $process = [Diagnostics.Process]::Start($startInfo)
        try {
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            $process.StandardInput.Write($bashFixture + "`n" + $bashDefinition + "`ntoken_limit_probe fixture-key`n")
            $process.StandardInput.Close()
            if (-not $process.WaitForExit(30000)) {
                $process.Kill($true)
                $process.WaitForExit()
                throw "Offline Bash fixture timed out: $($case.name)"
            }
            $output = $stdout.GetAwaiter().GetResult().Trim()
            $errors = $stderr.GetAwaiter().GetResult()
            if ($process.ExitCode -ne 0 -or $errors -or (Test-Path -LiteralPath (Join-Path $caseDirectory 'mock-errors'))) {
                throw "Bash fixture failed: $($case.name): exit=$($process.ExitCode); $errors; $output"
            }
        } finally { $process.Dispose() }
        $requests = [int](Get-Content -LiteralPath (Join-Path $caseDirectory 'requests') -Raw)
        $match = [regex]::Match($output, '\A(PASS|FAIL)\|token-limit\|([^\r\n]+)\z')
        if (-not $match.Success) { throw "Bash returned an invalid result: $($case.name): $output" }
        if ($case.mode) {
            if ($match.Groups[1].Value -cne $case.outcome -or $output -notmatch $case.detail -or
                $requests -ne $case.steps.Count -or $output -match 'PRIVATE_METADATA|fixture-key') {
                throw "Bash setup/metadata failure was not closed: $($case.name)"
            }
        } else {
            Assert-ProbeResult $case $match.Groups[1].Value $match.Groups[2].Value $requests
            if ($output -notmatch ("curl-exit=" + $case.steps[-1].exit + ';')) { throw "Missing curl exit code: $($case.name)" }
        }
        if (@(Get-ChildItem -LiteralPath $caseDirectory | Where-Object Name -CNE 'requests').Count) {
            throw "Bash left a temporary response file: $($case.name)"
        }
        Write-Output "PASS: Bash $($case.name)"
        $checks++
    }
} finally {
    Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force
}
Write-Output "PASS: $checks offline smoke transport scenarios; no Azure or model requests."
