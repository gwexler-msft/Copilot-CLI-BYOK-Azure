#requires -Version 5.1
<#
.SYNOPSIS
  Configure and start `copilot` (GitHub Copilot CLI) against the private APIM,
  or run a one-shot smoke test of the gateway.
.DESCRIPTION
  Configures the provider environment with COPILOT_OFFLINE=true and COPILOT_AUTO_UPDATE=false,
  persists managed settings in Windows User scope by default, then starts Copilot.
  Use -StartCopilot:$false for setup
  only, -PersistEnvironment:$false for process-only settings, or -Test for a curl smoke test.

  Credential choices, each requiring matching gateway admission:
    - subscriptionKey (DEFAULT): you present a long-lived per-developer APIM subscription key.
      No token mint, no expiry, no Entra round-trip. This matches the default deployment.
    - jwt: the script mints a short-lived (~1h) Entra JWT for the BYOK API app. Opt in with
      `-AuthMode jwt`. Add `-RefreshToken` for per-request acquisition through the CLI's
      credential command; otherwise re-run to refresh the static token.
    - okta: after dependency setup, an empty subject enrolls the signed-in user automatically.
      Enrolled users reuse an OS-protected renewable grant or sign in when needed.
      Use `-Login` to force the pinned account to sign in, or `-Enroll` to change the pin.

  Notes:
    - The credential rides in the Azure provider's `api-key` header. APIM strips it before
      the backend. Custom credential headers are rejected to keep one credential source.
    - Windows User environment variables are not encrypted. Static subscription keys/JWTs
      are persisted unless -PersistEnvironment:$false is used. Renewable modes persist the
      helper command, not an access or refresh token.
    - COPILOT_OFFLINE disables GitHub authentication, telemetry, web tools, the GitHub MCP
      server and auto-update. Gateway and identity-provider HTTPS access is still required.
    - jwt mode: with v2 access tokens the JWT 'aud' is the app (client) ID GUID, NOT the api://
      URI. We mint with `--scope "<AppId>/.default"`, which also dodges az's per-resource token
      cache handing back a stale-audience token. Works in AzureCloud and AzureUSGovernment.
.PARAMETER ApimBaseUrl
  Full HTTPS base URL of the APIM gateway (e.g. https://apim-...azure-api.us). The /openai
  suffix is appended automatically if you omit it, so https://apim-...azure-api.us and
  https://apim-...azure-api.us/openai are equivalent.
.PARAMETER Model
  Model/deployment name to use (matches what was deployed), e.g. gpt-5.6-sol.
.PARAMETER WireApi
  Copilot CLI wire API: 'responses' (default) or 'completions'. Responses is required for
  GPT-5.6 agent tool calls and avoids newer CLI payload fields rejected by Chat Completions.
.PARAMETER AuthMode
  'subscriptionKey' (default), 'jwt' (Entra), or 'okta'. Okta always uses the renewable
  credential command and requires the opt-in shared gateway configuration.
.PARAMETER SubscriptionKey
  (subscriptionKey mode) The per-developer APIM subscription key. If omitted, falls back to
  the APIM_SUBSCRIPTION_KEY environment variable. Avoid passing secrets on the command line;
  prefer the env var.
.PARAMETER AppId
  (jwt mode) The app (client) ID GUID of the BYOK gateway app (output of setup-entra). Used as
  the token scope and equals the JWT audience validated by APIM. Required only for -AuthMode jwt.
.PARAMETER Cloud
  (jwt mode) AzureCloud or AzureUSGovernment. Inferred from an exact .azure-api.net or
  .azure-api.us HTTPS hostname. Custom gateway domains require this value or an interactive
  choice. A conflicting override is rejected.
.PARAMETER TenantId
  (jwt mode) Gateway directory tenant GUID, not AppId. Prompted for first sign-in when missing;
  a matching existing delegated account can supply it on later runs.
.PARAMETER Login
  (jwt or okta mode) Explicitly start sign-in, including when a usable credential is cached.
  Without this switch, Okta starts sign-in automatically when its cache is unusable; Entra
  requires interactive approval or an explicit -Login. The Azure CLI subscription selector
  is suppressed because Entra gateway tokens are tenant-scoped.
.PARAMETER Enroll
  (okta mode) Explicitly enroll or rebind this local configuration to the verified signed-in
  user's immutable Okta ID. An empty subject enrolls automatically without this switch.
  Normal login/refresh never replace an existing pin. Cannot be combined with -Login.
.PARAMETER UseDeviceCode
  (jwt mode) Use device-code sign-in instead of the Azure CLI browser/broker default when
  login is needed. Complete the sign-in directly in a browser; do not share the code in chat.
.PARAMETER OktaConfigFile
  Nonsecret pinned Okta client settings. The launcher reuses a usable OS-protected cache and
  starts PKCE sign-in automatically when needed. -Login forces sign-in even with a usable cache.
  A shared starter package must leave subject empty; first run fills it after verified sign-in.
  Never put tokens or a client secret in this file.
.PARAMETER RefreshToken
  (jwt mode) Configure COPILOT_PROVIDER_API_KEY_COMMAND to acquire a usable token before each
  provider request. Requires CLI credential-command support. The launcher can guide first-run
  sign-in; the per-request helper pins cloud, tenant, account and cache and never logs in or
  switches clouds.
  Does not apply to -Test or provide automatic renewal for VS Code Custom Endpoint.
.PARAMETER ApimPrivateIp
  Optional. APIM Internal-VNet private IP. When set, curl uses --resolve so you do not need a
  hosts entry or private DNS zone. Only used by -Test.
.PARAMETER MaxPromptTokens
  Optional. Sets COPILOT_PROVIDER_MAX_PROMPT_TOKENS. Needed when -Model is a value the CLI does
  not have in its built-in catalog (e.g. the gateway 'auto' router): without it the CLI warns and
  falls back to small defaults. Defaults to 272000 for GPT-5.1, GPT-5.6 and non-catalog models.
.PARAMETER MaxOutputTokens
  Optional. Sets COPILOT_PROVIDER_MAX_OUTPUT_TOKENS. Same rationale as -MaxPromptTokens. Defaults
  to 32768 (a rate-limit-friendly shared output ceiling) for any non-catalog model.
.PARAMETER Test
  Send a request using the selected wire API, printing the HTTP status and body.
.PARAMETER PrintOnly
  Configure, persist (when enabled) and print settings without starting Copilot or a child shell.
.PARAMETER StartCopilot
  Start Copilot from $HOME after successful setup (default: true). Use -StartCopilot:$false to
  configure without starting it or changing directory. Ignored with -PrintOnly or -Test.
  Under Windows PowerShell 5.1, automatic startup uses the discovered PowerShell 7 executable
  and inherits the configured environment and working directory.
.PARAMETER PersistEnvironment
  Persist all managed environment variables in Windows User scope (default: true on Windows).
  Includes static credentials, renewable helper commands, model/budget settings, COPILOT_OFFLINE,
  COPILOT_AUTO_UPDATE, JWT-mode AZURE_CONFIG_DIR and launcher-managed portable tool directories on the user PATH.
  Static keys/JWTs are stored unencrypted. Use -PersistEnvironment:$false for process-only settings.
  Machine environment variables are never changed. -Test does not persist provider settings.
.PARAMETER InstallDeps
  Disabled by default. Use -InstallDeps to install missing prerequisites without elevation.
  On 64-bit Windows, PowerShell 7+, Node.js 22+, Copilot CLI and (in JWT mode) Azure CLI
  are installed for the current user under LOCALAPPDATA;
  no MSI or WinGet is used. Successful setup persists portable tool directories on the user
  PATH unless -PersistEnvironment:$false is used. Locked Okta npm packages remain under
  scripts/okta/node_modules. Interactive users can approve installation when prompted;
  noninteractive runs require this switch. Entra sign-in still requires approval or -Login;
  Okta enrolls an empty subject or starts pinned sign-in when no usable cache exists.
  Registered Windows tool paths are refreshed before discovery, so existing compatible tools
  are reused. If an existing Node executable cannot report its version, setup stops instead
  of treating it as missing and installing another copy. Downloads require approved outbound HTTPS.
.PARAMETER VSCodeChat
  Install the approved ACP VSIX and CLI companion, open the current workspace in VS Code, and
  launch the configured interactive CLI with shared-session bridge auto-start. Requires renewable
  JWT/Okta mode. The VS Code process does not inherit provider or identity credentials.
.PARAMETER VSCodeSdkPath
  Path to the pinned @github/copilot-sdk package used by the interactive CLI companion. The
  launcher passes its dist directory with --extension-sdk-path so the companion can initialize.
.EXAMPLE
  # DEFAULT (subscription key) - configure the shell for the real Copilot CLI:
  $env:APIM_SUBSCRIPTION_KEY = '<your per-developer key>'
  ./copilot-cli-byok.ps1 -ApimBaseUrl 'https://<apim-name>.azure-api.us/openai' `
                         -Model gpt-5.6-sol -StartCopilot:$false
  copilot "what does this repo do?"
.EXAMPLE
  # DEFAULT (subscription key) - smoke test from the in-VNet VM (no hosts edit needed):
  ./copilot-cli-byok.ps1 -ApimBaseUrl 'https://<apim-name>.azure-api.us/openai' `
                         -Model gpt-5.6-sol `
                         -SubscriptionKey '<your per-developer key>' `
                         -ApimPrivateIp 10.0.1.4 `
                         -Test
.EXAMPLE
  # OPT-IN (Entra JWT) - mint a ~1h token instead of using a subscription key:
  ./copilot-cli-byok.ps1 -AuthMode jwt `
                         -AppId <entra-app-client-id> `
                         -ApimBaseUrl 'https://<apim-name>.azure-api.us/openai' `
                         -Model gpt-5.6-sol
#>
[CmdletBinding()]
param(
  # Leave these empty to be prompted (and to reuse the saved config from a previous run). If you
  # prefer a turn-key script, you MAY hardcode your own defaults here, e.g.
  #   [string] $ApimBaseUrl = 'https://<apim>.azure-api.us/openai',
  #   [string] $SubscriptionKey = '<your per-developer key>',
  # A hardcoded value here always wins over the saved config and the interactive prompt. (Note: a
  # baked-in subscription key lives in the file in plaintext - prefer $env:APIM_SUBSCRIPTION_KEY.)
  [string] $ApimBaseUrl = '',
  [string] $Model = '',
  [ValidateSet('responses', 'completions')] [string] $WireApi = 'responses',
  [ValidateSet('subscriptionKey', 'jwt', 'okta')] [string] $AuthMode = 'subscriptionKey',
  [string] $SubscriptionKey = '',
  [string] $AppId,
  [ValidateSet('AzureCloud', 'AzureUSGovernment')] [string] $Cloud,
  [string] $TenantId,
  [switch] $Login,
  [switch] $Enroll,
  [switch] $UseDeviceCode,
  [string] $OktaConfigFile,
  [switch] $RefreshToken,
  [string] $ApimPrivateIp,
  [int] $MaxPromptTokens,
  [int] $MaxOutputTokens,
  [switch] $Test,
  [switch] $PrintOnly,
  [switch] $InstallDeps = $false,
  [switch] $VSCodeChat,
  [string] $VSCodeVsixPath = '',
  [string] $VSCodePath = '',
  [string] $VSCodeSdkPath = '',
  [switch] $StartCopilot = $true,
  [switch] $PersistEnvironment = ($env:OS -eq 'Windows_NT')
)

$ErrorActionPreference = 'Stop'
if ($VSCodeChat -and ($Test -or $PrintOnly -or -not $StartCopilot)) {
  throw '-VSCodeChat launches the interactive CLI and cannot be combined with -Test, -PrintOnly or -StartCopilot:$false.'
}
if (-not $VSCodeChat -and ($VSCodeVsixPath -or $VSCodePath -or $VSCodeSdkPath)) {
  throw '-VSCodeVsixPath, -VSCodePath and -VSCodeSdkPath require -VSCodeChat.'
}
if ($AuthMode -ne 'jwt' -and ($Cloud -or $TenantId -or $UseDeviceCode)) { throw '-Cloud, -TenantId and -UseDeviceCode require -AuthMode jwt.' }
if ($Login -and $AuthMode -notin @('jwt','okta')) { throw '-Login requires -AuthMode jwt or okta.' }
if ($Enroll -and $AuthMode -ne 'okta') { throw '-Enroll requires -AuthMode okta.' }
if ($Enroll -and $Login) { throw 'Choose -Enroll to change the Okta user or -Login to keep the existing pin, not both.' }
if ($AuthMode -eq 'okta') { $RefreshToken = $true }
if ($RefreshToken -and ($AuthMode -notin @('jwt','okta') -or $Test)) { throw '-RefreshToken requires -AuthMode jwt or okta and cannot be combined with -Test.' }
if ($VSCodeChat -and -not $RefreshToken) {
  throw '-VSCodeChat requires renewable -AuthMode jwt -RefreshToken or -AuthMode okta.'
}
if (@(($env:COPILOT_PROVIDER_HEADERS -split '\\n|\r?\n') | Where-Object { $_ -match '^\s*(Authorization|api-key|x-api-key|Ocp-Apim-Subscription-Key)\s*:' }).Count) {
  throw 'Remove credential headers from COPILOT_PROVIDER_HEADERS before configuring BYOK; use one credential source.'
}

$script:IsInteractive = $Host.Name -ne 'Default Host' -and -not [Console]::IsInputRedirected -and
  -not ([Environment]::GetCommandLineArgs() -match '^-(noni|noninteractive)$')
$script:AzureCliPortableVersion = '2.90.0'

function Install-PowerShell7 {
  if ($env:OS -ne 'Windows_NT' -or -not $env:LOCALAPPDATA) {
    throw 'Automatic PowerShell installation requires Windows and LOCALAPPDATA.'
  }
  $destination = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerShell\7'
  Write-Host "Installing PowerShell 7 for the current user under $destination ..."
  $installer = Invoke-RestMethod -Uri 'https://aka.ms/install-powershell.ps1' -UseBasicParsing -TimeoutSec 60
  & ([scriptblock]::Create($installer)) -Destination $destination -DoNotOverwrite
  if (-not (Test-Path -LiteralPath (Join-Path $destination 'pwsh.exe') -PathType Leaf)) {
    throw 'The per-user PowerShell installation did not produce pwsh.exe.'
  }
}

function Get-PwshPath {
  Update-SessionPath
  $cmd = Get-Command pwsh -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($root in @($env:LOCALAPPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
    if (-not $root) { continue }
    $candidate = Join-Path $root 'Microsoft\PowerShell\7\pwsh.exe'
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf) -and $root -ne $env:LOCALAPPDATA) {
      $candidate = Join-Path $root 'PowerShell\7\pwsh.exe'
    }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
  }
  return $null
}

function Get-NodeMajorVersion {
  param([object] $Command)
  if (-not $Command) { return 0 }
  $source = if ($Command -is [string]) { $Command } else { $Command.Source }
  if (-not $source) { throw 'Cannot verify the Node.js version: the command has no executable path.' }
  $previousErrorPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    $versionOutput = @(& $source --version 2>&1)
    $versionExitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorPreference
  }
  if ($versionExitCode -eq 0 -and $versionOutput.Count -eq 1 -and $versionOutput[0] -is [string] -and
      $versionOutput[0].Trim() -match '^v(\d+)\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$') {
    return [int]$Matches[1]
  }
  throw "Node.js was found at '$source', but its version could not be verified (exit $versionExitCode). Check the existing installation and execution permissions; refusing to treat this as a missing Node.js installation."
}

function Resolve-NodeCommand {
  Update-SessionPath
  $commands = @(Get-Command node -CommandType Application -All -ErrorAction SilentlyContinue)
  $current = $commands | Select-Object -First 1
  foreach ($command in $commands) {
    if ((Get-NodeMajorVersion -Command $command) -ge 22) {
      Update-SessionPath -PreferredDirectory (Split-Path -Parent $command.Source)
      return $command
    }
  }
  if ($env:OS -eq 'Windows_NT') {
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
      if (-not $root) { continue }
      $nodePath = Join-Path $root 'nodejs\node.exe'
      if (Test-Path -LiteralPath $nodePath -PathType Leaf -ErrorAction Stop) {
        $command = [pscustomobject]@{ Source = $nodePath }
        if ((Get-NodeMajorVersion -Command $command) -ge 22) {
          Update-SessionPath -PreferredDirectory (Split-Path -Parent $nodePath)
          return $command
        }
      }
    }
  }
  if ($env:OS -eq 'Windows_NT' -and $env:LOCALAPPDATA) {
    $root = Join-Path $env:LOCALAPPDATA 'Microsoft\NodeJS-BYOK'
    $candidates = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      if ($_.Name -match '^v(\d+\.\d+\.\d+)$') {
        [pscustomobject]@{ Version = [version]$Matches[1]; Directory = $_.FullName }
      }
    } | Sort-Object Version -Descending)
    foreach ($candidate in $candidates) {
      $nodePath = Join-Path $candidate.Directory 'node.exe'
      $command = [pscustomobject]@{ Source = $nodePath }
      if ((Test-Path -LiteralPath $nodePath -PathType Leaf) -and (Get-NodeMajorVersion -Command $command) -ge 22) {
        Update-SessionPath -PreferredDirectory $candidate.Directory
        return $command
      }
    }
  }
  return $current
}

function Install-NodeJs {
  if ($env:OS -ne 'Windows_NT' -or -not [Environment]::Is64BitOperatingSystem -or -not $env:LOCALAPPDATA) {
    throw 'Automatic Node.js installation requires 64-bit Windows and LOCALAPPDATA.'
  }
  $index = Invoke-RestMethod -Uri 'https://nodejs.org/dist/index.json' -UseBasicParsing -TimeoutSec 60
  $latest = $index | Where-Object {
    $major = 0
    if ($_.version -match '^v(\d+)\.') { $major = [int]$Matches[1] }
    $hasArchive = @($_.files) -contains 'win-x64-zip'
    $major -ge 22 -and [bool]$_.lts -and $hasArchive
  } | Select-Object -First 1
  if (-not $latest) { throw 'Could not resolve a supported Node.js 22+ LTS Windows ZIP from nodejs.org.' }

  $root = Join-Path $env:LOCALAPPDATA 'Microsoft\NodeJS-BYOK'
  $destination = Join-Path $root $latest.version
  if (Test-Path -LiteralPath $destination) {
    throw 'The per-user Node.js installation directory already exists but is not usable. Repair it explicitly; this launcher will not overwrite it.'
  }
  $staging = Join-Path $root ('.install-' + [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Path $staging -Force -ErrorAction Stop
  try {
    $archiveName = "node-$($latest.version)-win-x64.zip"
    $archive = Join-Path $staging $archiveName
    $checksum = Join-Path $staging 'SHASUMS256.txt'
    $baseUri = "https://nodejs.org/dist/$($latest.version)"
    Write-Host "Installing Node.js $($latest.version) for the current user under $destination ..."
    Invoke-WebRequest -Uri "$baseUri/$archiveName" -OutFile $archive -UseBasicParsing -TimeoutSec 300
    Invoke-WebRequest -Uri "$baseUri/SHASUMS256.txt" -OutFile $checksum -UseBasicParsing -TimeoutSec 60
    $checksumPattern = '(?im)^([0-9a-f]{64})\s+\*?' + [regex]::Escape($archiveName) + '\s*$'
    $checksumMatch = [regex]::Match((Get-Content -LiteralPath $checksum -Raw), $checksumPattern)
    if (-not $checksumMatch.Success) { throw 'The Node.js checksum manifest does not contain the downloaded archive.' }
    $actualHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
    if ($actualHash -ine $checksumMatch.Groups[1].Value) { throw 'The Node.js archive checksum is invalid.' }

    $expanded = Join-Path $staging 'expanded'
    Expand-Archive -LiteralPath $archive -DestinationPath $expanded
    $package = Join-Path $expanded "node-$($latest.version)-win-x64"
    if (-not (Test-Path -LiteralPath (Join-Path $package 'node.exe') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $package 'npm.cmd') -PathType Leaf)) {
      throw 'The Node.js archive does not contain the expected node.exe and npm.cmd entry points.'
    }
    [IO.Directory]::Move($package, $destination)
    $env:PATH = $destination + [IO.Path]::PathSeparator + $env:PATH
  } finally {
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
  }
}

function Update-SessionPath {
  param([string] $PreferredDirectory)
  $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
  $user    = [Environment]::GetEnvironmentVariable('Path', 'User')
  $separator = [string][IO.Path]::PathSeparator
  $merged  = ($PreferredDirectory, $env:PATH, $user, $machine | Where-Object { $_ }) -join $separator
  $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $env:PATH = (($merged -split [regex]::Escape($separator)) | Where-Object { $_ -and $seen.Add($_) }) -join $separator
}

function Get-ByokUserPath {
  param([string] $ProcessPath, [string] $PwshPath)
  $userEntries = @([Environment]::GetEnvironmentVariable('Path', 'User') -split ';' | Where-Object { $_ })
  if (-not $env:LOCALAPPDATA) { return ($userEntries -join ';') }
  $roots = @('Microsoft\PowerShell\7', 'Microsoft\NodeJS-BYOK', 'Microsoft\CopilotCLI-BYOK', 'Microsoft\AzureCLI-BYOK') |
    ForEach-Object { Join-Path $env:LOCALAPPDATA $_ }
  $candidates = @($ProcessPath -split ';')
  if ($PwshPath) { $candidates += Split-Path -Parent $PwshPath }
  $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($entry in $userEntries) { $null = $seen.Add($entry.TrimEnd('\')) }
  $newEntries = @(foreach ($candidate in $candidates) {
    if (-not $candidate) { continue }
    $directory = $candidate.Trim().Trim('"').TrimEnd('\')
    foreach ($root in $roots) {
      if ($directory -ieq $root -or $directory.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
        if ($seen.Add($directory)) { $directory }
        break
      }
    }
  })
  return (($newEntries + $userEntries) -join ';')
}

function Set-ByokEnvironment {
  param([System.Collections.IDictionary] $Values, [switch] $Persist, [string] $UserPath)
  if ($Persist -and $env:OS -ne 'Windows_NT') {
    throw 'User environment persistence requires Windows. Use -PersistEnvironment:$false for process-only settings.'
  }
  $targets = @('Process')
  if ($Persist) { $targets = @('User', 'Process') }
  $changes = [System.Collections.Generic.List[object]]::new()
  try {
    foreach ($target in $targets) {
      foreach ($name in $Values.Keys) {
        $value = $Values[$name]
        if ($target -eq 'User' -and $name -eq 'Path') { $value = $UserPath }
        $previous = [Environment]::GetEnvironmentVariable($name, $target)
        if ([string]$previous -ceq [string]$value) { continue }
        [Environment]::SetEnvironmentVariable($name, $value, $target)
        $changes.Add([pscustomobject]@{ Name = $name; Value = $previous; Target = $target })
      }
    }
  } catch {
    for ($index = $changes.Count - 1; $index -ge 0; $index--) {
      $change = $changes[$index]
      [Environment]::SetEnvironmentVariable($change.Name, $change.Value, $change.Target)
    }
    throw
  }
}

function Initialize-OktaRuntime {
  param([string] $Directory, [switch] $AllowInstall, [switch] $Interactive)

  $manifestPath = Join-Path $Directory 'package.json'
  $tokenPath = Join-Path $Directory 'token.mjs'
  if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
      -not (Test-Path -LiteralPath $tokenPath -PathType Leaf)) {
    throw 'The Okta credential package is incomplete; token.mjs and package.json must accompany the launcher.'
  }

  $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
  $dependencies = @($manifest.dependencies.PSObject.Properties.Name | Where-Object { $_ })
  $missingDependencies = @($dependencies | Where-Object {
    -not (Test-Path -LiteralPath (Join-Path $Directory ('node_modules\' + $_.Replace('/', '\') + '\package.json')) -PathType Leaf)
  })
  $node = Resolve-NodeCommand
  $nodeMajor = Get-NodeMajorVersion -Command $node

  if ($nodeMajor -ge 22 -and $missingDependencies.Count -eq 0) { return }

  $approved = [bool]$AllowInstall
  if (-not $approved -and $Interactive) {
    $answer = Read-Host 'Okta runtime prerequisites are missing. Install Node.js 22+ and locked npm dependencies now? [y/N]'
    $approved = $answer -match '^(y|yes)$'
  }
  if (-not $approved) {
    throw 'Okta runtime prerequisites are missing. Re-run with -InstallDeps or provide Node.js 22+ and run npm ci in the okta directory.'
  }

  if ($nodeMajor -lt 22) {
    Install-NodeJs
    Update-SessionPath
    $node = Resolve-NodeCommand
    if ((Get-NodeMajorVersion -Command $node) -lt 22) {
      throw 'Node.js 22+ is still unavailable after installation.'
    }
  }

  if ($missingDependencies.Count) {
    if (-not (Test-Path -LiteralPath (Join-Path $Directory 'package-lock.json') -PathType Leaf)) {
      throw 'The Okta credential package is incomplete; package-lock.json is required to install dependencies.'
    }
    if (-not (Get-Command npm -ErrorAction SilentlyContinue)) {
      throw 'npm is unavailable after the Node.js installation.'
    }
    Write-Host 'Installing locked Okta credential dependencies...'
    Push-Location $Directory
    $previousErrorPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $npmExitCode = 0
    try {
      & npm ci --ignore-scripts --no-fund --no-audit
      $npmExitCode = $LASTEXITCODE
    }
    finally {
      $ErrorActionPreference = $previousErrorPreference
      Pop-Location
    }
    if ($npmExitCode -ne 0) { throw "Okta dependency installation failed (exit $npmExitCode)." }
    $stillMissing = @($dependencies | Where-Object {
      -not (Test-Path -LiteralPath (Join-Path $Directory ('node_modules\' + $_.Replace('/', '\') + '\package.json')) -PathType Leaf)
    })
    if ($stillMissing.Count) { throw 'Okta dependency installation completed without all locked packages.' }
  }
}

function Resolve-AzureCliCommand {
  $command = Get-Command az -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($command) { return $command }
  if ($env:OS -ne 'Windows_NT') { return $null }
  $candidates = @()
  foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
    if ($root) { $candidates += Join-Path $root 'Microsoft SDKs/Azure/CLI2/wbin' }
  }
  if ($env:LOCALAPPDATA) {
    $candidates += Join-Path $env:LOCALAPPDATA "Microsoft/AzureCLI-BYOK/$script:AzureCliPortableVersion/bin"
  }
  foreach ($directory in $candidates) {
    if (Test-Path -LiteralPath (Join-Path $directory 'az.cmd') -PathType Leaf) {
      $env:PATH = $directory + [IO.Path]::PathSeparator + $env:PATH
      $command = Get-Command az -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($command) { return $command }
    }
  }
  return $null
}

function Install-AzureCli {
  if ($env:OS -ne 'Windows_NT' -or -not [Environment]::Is64BitOperatingSystem -or -not $env:LOCALAPPDATA) {
    throw 'Automatic Azure CLI installation requires 64-bit Windows and LOCALAPPDATA. Install Azure CLI for your platform: https://learn.microsoft.com/cli/azure/install-azure-cli'
  }
  $root = Join-Path $env:LOCALAPPDATA 'Microsoft/AzureCLI-BYOK'
  $destination = Join-Path $root $script:AzureCliPortableVersion
  if (Test-Path -LiteralPath $destination) {
    throw 'The per-user Azure CLI installation directory already exists but is not usable. Repair it explicitly; this launcher will not overwrite it.'
  }
  $staging = Join-Path $root ('.install-' + [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Path $staging -ErrorAction Stop
  try {
    $archive = Join-Path $staging 'azure-cli.zip'
    $package = Join-Path $staging 'package'
    $uri = "https://azcliprod.blob.core.windows.net/zip/azure-cli-$script:AzureCliPortableVersion-x64.zip"
    Write-Host "Installing Azure CLI $script:AzureCliPortableVersion for the current user (Microsoft ZIP preview)..."
    Invoke-WebRequest -Uri $uri -OutFile $archive -UseBasicParsing -TimeoutSec 300
    Expand-Archive -LiteralPath $archive -DestinationPath $package
    if (-not (Test-Path -LiteralPath (Join-Path $package 'bin/az.cmd') -PathType Leaf)) {
      throw 'The Azure CLI archive does not contain the expected bin/az.cmd entry point.'
    }
    [IO.Directory]::Move($package, $destination)
  } finally {
    Remove-Item -LiteralPath $staging -Recurse -Force
  }
}

function Initialize-AzureCli {
  param([switch] $AllowInstall, [switch] $Interactive)
  if (-not (Resolve-AzureCliCommand)) {
    $approved = [bool]$AllowInstall
    if (-not $approved -and $Interactive) {
      $answer = Read-Host 'Azure CLI is missing. Install the Microsoft per-user x64 ZIP (preview) now? [y/N]'
      $approved = $answer -match '^(y|yes)$'
    }
    if (-not $approved) {
      throw 'JWT mode requires Azure CLI (az). Rerun with -InstallDeps to install the Microsoft per-user Windows ZIP (preview), or install Azure CLI separately. No sign-in or cloud change was performed.'
    }
    Install-AzureCli
    if (-not (Resolve-AzureCliCommand)) { throw 'Azure CLI installation completed but az is not discoverable in this shell. No sign-in was attempted.' }
  }
  $version = $null
  try {
    $versionJson = az version --output json --only-show-errors 2>$null
    if ($LASTEXITCODE -eq 0) { $version = [version](($versionJson | ConvertFrom-Json).'azure-cli') }
  } catch { $version = $null }
  if (-not $version -or $version -lt [version]'2.54.0') {
    throw 'Azure CLI could not be verified as version 2.54.0 or newer. Repair or upgrade the existing installation explicitly, then rerun this launcher.'
  }
}

function Resolve-ByokAzureCloud {
  param([string] $GatewayUrl, [string] $Cloud, [switch] $Interactive)
  $gatewayUri = $null
  if (-not [uri]::TryCreate($GatewayUrl, [UriKind]::Absolute, [ref]$gatewayUri) -or
      $gatewayUri.Scheme -ne 'https' -or $gatewayUri.UserInfo -or $gatewayUri.Query -or $gatewayUri.Fragment) {
    throw 'JWT mode requires an absolute HTTPS gateway URL without user information, query parameters or fragments.'
  }
  $hostname = $gatewayUri.DnsSafeHost.TrimEnd('.').ToLowerInvariant()
  $inferredCloud = if ($hostname.EndsWith('.azure-api.us')) { 'AzureUSGovernment' }
    elseif ($hostname.EndsWith('.azure-api.net')) { 'AzureCloud' } else { '' }
  if ($Cloud -and $inferredCloud -and $Cloud -cne $inferredCloud) {
    throw 'The requested cloud conflicts with the APIM hostname. Use the matching cloud in a dedicated terminal.'
  }
  if (-not $Cloud) { $Cloud = $inferredCloud }
  if (-not $Cloud -and $Interactive) {
    $Cloud = Read-Host 'Custom gateway domain: enter AzureCloud or AzureUSGovernment'
  }
  if ($Cloud -cnotin @('AzureCloud', 'AzureUSGovernment')) {
    throw 'Cannot infer the cloud from this gateway hostname. Supply -Cloud AzureCloud or -Cloud AzureUSGovernment.'
  }
  return $Cloud
}

function Read-ByokAzureAccount {
  try {
    $accountJson = az account show --output json --only-show-errors 2>$null
    if ($LASTEXITCODE -eq 0 -and $accountJson) { return ($accountJson | ConvertFrom-Json) }
  } catch { }
  return $null
}

function Write-ByokJwtAccessGuidance {
  param([string] $Token)
  $missingRoles = $false
  try {
    if ($Token.Length -le 65536 -and $Token -cmatch '\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z') {
      $payload = $Token.Split('.')[1].Replace('-', '+').Replace('_', '/')
      $payload = $payload.PadRight($payload.Length + (4 - $payload.Length % 4) % 4, '=')
      $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json
      if ($claims -is [pscustomobject]) {
        $missingRoles = $null -eq $claims.roles -or ($claims.roles -is [array] -and $claims.roles.Count -eq 0)
      }
    }
  } catch { } finally { $claims = $null; $payload = $null; $Token = $null }
  if ($missingRoles) {
    Write-Warning 'The acquired gateway token has no app roles. If group-based JWT tiers are enabled, APIM will deny inference with 403. After a group change, allow propagation and rerun this launcher with -Login (add -UseDeviceCode on a VM). If access is still denied, ask your administrator to verify exactly one mapped gateway tier. This is a local metadata hint, not an authorization check.' -WarningAction Continue
  }
}

function Invoke-ByokOktaHelper {
  param([string] $HelperPath, [string] $ConfigFile, [switch] $Login, [switch] $Enroll, [switch] $EnrollmentStatus, [switch] $Quiet)
  $helperParameters = @{ ConfigFile = $ConfigFile; NoExit = $true }
  if ($Login) { $helperParameters.Login = $true }
  if ($Enroll) { $helperParameters.Enroll = $true }
  if ($EnrollmentStatus) { $helperParameters.EnrollmentStatus = $true }
  $exitCode = 1
  $output = @()
  $previousErrorPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    if ($EnrollmentStatus) { $output = @(. $HelperPath @helperParameters) }
    elseif ($Quiet) { . $HelperPath @helperParameters 2>$null 3>$null 6>$null | Out-Null }
    else { . $HelperPath @helperParameters | Out-Null }
    $exitCode = $LASTEXITCODE
  } catch { $exitCode = 1 }
  finally { $ErrorActionPreference = $previousErrorPreference }
  if ($EnrollmentStatus) {
    if ($exitCode -ne 0 -or $output.Count -ne 1 -or $output[0] -cnotin @('required', 'enrolled')) {
      throw 'Could not read Okta enrollment status. Check the client settings and deploy the updated helper files together with the starter.'
    }
    return [string]$output[0]
  }
  return $exitCode
}

function Initialize-ByokOktaSession {
  param(
    [string] $HelperPath, [string] $ConfigFile,
    [switch] $Login, [switch] $Enroll
  )
  $enrollmentStatus = Invoke-ByokOktaHelper -HelperPath $HelperPath -ConfigFile $ConfigFile -EnrollmentStatus
  if ($Enroll -or $enrollmentStatus -ceq 'required') {
    Write-Host 'Starting Okta user enrollment...'
    if ((Invoke-ByokOktaHelper -HelperPath $HelperPath -ConfigFile $ConfigFile -Enroll) -ne 0) {
      throw 'Okta enrollment did not complete. Check the client settings, browser account, OS keystore and local file permissions.'
    }
    if ((Invoke-ByokOktaHelper -HelperPath $HelperPath -ConfigFile $ConfigFile -Quiet) -ne 0) {
      throw 'Okta enrollment completed but no usable renewable credential was cached.'
    }
    return
  }
  $cacheUsable = -not $Login -and (Invoke-ByokOktaHelper -HelperPath $HelperPath -ConfigFile $ConfigFile -Quiet) -eq 0
  if ($cacheUsable) { return }

  Write-Host 'Starting Okta browser sign-in...'
  if ((Invoke-ByokOktaHelper -HelperPath $HelperPath -ConfigFile $ConfigFile -Login) -ne 0) {
    throw 'Okta sign-in did not complete. Verify the helper dependencies, client settings, browser access and OS keystore.'
  }
  if ((Invoke-ByokOktaHelper -HelperPath $HelperPath -ConfigFile $ConfigFile -Quiet) -ne 0) {
    throw 'Okta sign-in completed but no usable renewable credential was cached.'
  }
}

function Initialize-ByokAzureAccount {
  param(
    [string] $Cloud, [string] $TenantId, [string] $AppId,
    [switch] $Login, [switch] $UseDeviceCode, [switch] $Interactive,
    [switch] $AllowInstall, [ref] $Account
  )
  $tenantPattern = '\A[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z'
  if ($TenantId -and $TenantId -notmatch $tenantPattern) { throw '-TenantId must be the gateway directory tenant GUID, not AppId or a login authority URL.' }
  $previousConfig = $env:AZURE_CONFIG_DIR
  $cache = if ($previousConfig) { [IO.Path]::GetFullPath($previousConfig) } else {
    $cacheName = if ($Cloud -eq 'AzureUSGovernment') { '.azure-byok-government' } else { '.azure-byok-commercial' }
    Join-Path $env:USERPROFILE $cacheName
  }
  $newCache = -not (Test-Path -LiteralPath $cache)
  if (-not $newCache -and -not (Test-Path -LiteralPath $cache -PathType Container)) { throw 'AZURE_CONFIG_DIR must identify a directory.' }
  $completed = $false
  $readCloud = {
    try {
      $current = az cloud show --query name --output tsv --only-show-errors 2>$null
      if ($LASTEXITCODE -eq 0) { return ([string]$current).Trim() }
    } catch { }
    return ''
  }
  $context = $null
  try {
    if (-not $newCache) {
      $env:AZURE_CONFIG_DIR = $cache
      Initialize-AzureCli -AllowInstall:$AllowInstall -Interactive:$Interactive
      if ((& $readCloud) -cne $Cloud) { throw 'The selected Azure CLI cache is not pinned to the gateway cloud. Use a different dedicated terminal/cache; this cache will not be switched.' }
      $context = Read-ByokAzureAccount
    }
    if ($context) {
      if (@($context).Count -ne 1 -or $context.environmentName -cne $Cloud -or
          $context.user.type -cne 'user' -or [string]::IsNullOrWhiteSpace($context.user.name) -or
          $context.tenantId -notmatch $tenantPattern) { throw 'The cached account must be one delegated user in the gateway cloud. Use a dedicated user cache.' }
      if ($TenantId -and $context.tenantId -ine $TenantId) { throw 'The cached account belongs to a different tenant. Select the intended dedicated cache; the launcher will not replace this account.' }
      if (-not $TenantId) { $TenantId = $context.tenantId }
    }
    if (-not $context -or $Login) {
      $approved = [bool]$Login
      Write-Host "Gateway authentication cloud: $Cloud."
      if (-not $approved -and $Interactive) {
        $answer = Read-Host "Sign in to $Cloud for this gateway now? [y/N]"
        $approved = $answer -match '^(y|yes)$'
      }
      if (-not $approved) { throw 'No usable Azure CLI account in the selected cache. Rerun interactively or use -Login -TenantId <TENANT_ID>; use -UseDeviceCode for a remote VM. AZURE_CONFIG_DIR must be dedicated to the gateway cloud.' }
      if (-not $TenantId -and $Interactive) { $TenantId = Read-Host 'Gateway directory Tenant ID (GUID, not the application AppId)' }
      if (-not $TenantId -or $TenantId -notmatch $tenantPattern -or $TenantId -ieq $AppId) { throw 'Sign-in requires the gateway directory Tenant ID. Supply -TenantId <TENANT_ID>; it cannot be inferred from the APIM URL or AppId.' }
      if ($newCache) {
        $stagingCache = Join-Path (Split-Path -Path $cache -Parent) ('.byok-cache-setup-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $stagingCache -ErrorAction Stop
        try {
          $env:AZURE_CONFIG_DIR = $stagingCache
          Initialize-AzureCli -AllowInstall:$AllowInstall -Interactive:$Interactive
          $cloudExit = -1
          try { $null = az cloud set --name $Cloud --output none --only-show-errors 2>$null; $cloudExit = $LASTEXITCODE } catch { }
          if ($cloudExit -ne 0 -or (& $readCloud) -cne $Cloud) { throw 'Could not initialize the new cloud-specific Azure CLI cache. No login was attempted.' }
          [IO.Directory]::Move($stagingCache, $cache)
          $env:AZURE_CONFIG_DIR = $cache
        } finally {
          if (Test-Path -LiteralPath $stagingCache) { Remove-Item -LiteralPath $stagingCache -Recurse -Force }
        }
      }
      $loginArguments = @('login', '--tenant', $TenantId, '--scope', "$AppId/.default", '--allow-no-subscriptions', '--output', 'none')
      if ($UseDeviceCode) { $loginArguments += '--use-device-code' }
      $loginExit = -1
      $previousErrorPreference = $ErrorActionPreference
      $previousLoginExperience = $env:AZURE_CORE_LOGIN_EXPERIENCE_V2
      try {
        $ErrorActionPreference = 'Continue'
        $PSNativeCommandUseErrorActionPreference = $false
        # The gateway token is tenant-scoped; an arbitrary Azure subscription must not block sign-in.
        $env:AZURE_CORE_LOGIN_EXPERIENCE_V2 = 'off'
        az @loginArguments
        $loginExit = $LASTEXITCODE
      } finally {
        $env:AZURE_CORE_LOGIN_EXPERIENCE_V2 = $previousLoginExperience
        $ErrorActionPreference = $previousErrorPreference
      }
      if ($loginExit -ne 0) { throw 'Azure sign-in did not complete. Provider credentials were not changed. Check identity connectivity and retry explicitly; use -UseDeviceCode when a local browser is unavailable.' }
      $signedIn = Read-ByokAzureAccount
      if ((& $readCloud) -cne $Cloud -or @($signedIn).Count -ne 1 -or -not $signedIn -or
          $signedIn.environmentName -cne $Cloud -or $signedIn.tenantId -ine $TenantId -or
          $signedIn.user.type -cne 'user' -or [string]::IsNullOrWhiteSpace($signedIn.user.name) -or
          ($context -and $signedIn.user.name -ine $context.user.name)) {
        throw 'The resulting sign-in does not match the expected cloud, tenant and delegated user. Provider credentials were not changed.'
      }
      $context = $signedIn
    }
    $Account.Value = $context
    $completed = $true
  } finally {
    if (-not $completed) { $env:AZURE_CONFIG_DIR = $previousConfig }
  }
}

function Resolve-CopilotCommand {
  Update-SessionPath
  $cmd = Get-Command copilot -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmd) {
    $path = if ($cmd.Path) { $cmd.Path } elseif ($cmd.Source) { $cmd.Source } else { $cmd.Name }
    if ([IO.Path]::GetExtension($path) -ieq '.exe') { return $path }
    $parent = Split-Path -Parent $path -ErrorAction SilentlyContinue
    if ($parent) {
      $nativeSibling = Join-Path $parent '..\@github\copilot-win32-x64\copilot.exe'
      if (Test-Path -LiteralPath $nativeSibling -PathType Leaf) {
        return (Resolve-Path -LiteralPath $nativeSibling).Path
      }
    }
  }
  $null = Resolve-NodeCommand
  $cmd = Get-Command copilot -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmd) {
    if ($cmd.Path) { return $cmd.Path }
    if ($cmd.Source) { return $cmd.Source }
    return $cmd.Name
  }

  $candidates = @()
  if ($env:LOCALAPPDATA) {
    $portableRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\CopilotCLI-BYOK'
    $portable = @(Get-ChildItem -LiteralPath $portableRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      $version = $null
      try { $version = [version]$_.Name } catch { }
      if ($version) { [pscustomobject]@{ Version = $version; Directory = $_.FullName } }
    } | Sort-Object Version -Descending)
    $candidates += @($portable | ForEach-Object { $_.Directory })
  }

  $npm = Get-Command npm.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $npm) { $npm = Get-Command npm -ErrorAction SilentlyContinue | Select-Object -First 1 }
  if ($npm) {
    try {
      $npmPath = if ($npm.Path) { $npm.Path } else { $npm.Source }
      $prefix = (& $npmPath prefix -g 2>$null | Select-Object -First 1)
      if ($prefix) { $candidates += $prefix }
    } catch { }
  }
  if ($env:APPDATA)      { $candidates += (Join-Path $env:APPDATA 'npm') }
  if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'nodejs') }

  foreach ($directory in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
    foreach ($leaf in @('copilot.cmd', 'copilot.exe', 'copilot')) {
      $path = Join-Path $directory $leaf
      if (Test-Path -LiteralPath $path -PathType Leaf) {
        $pathEntries = @($env:PATH -split [regex]::Escape([string][IO.Path]::PathSeparator))
        if ($pathEntries -notcontains $directory) {
          $env:PATH = $directory + [IO.Path]::PathSeparator + $env:PATH
        }
        return $path
      }
    }
  }
  return $null
}

function Install-CopilotCli {
  if ($env:OS -ne 'Windows_NT' -or -not $env:LOCALAPPDATA) {
    throw 'Automatic Copilot CLI installation requires Windows and LOCALAPPDATA.'
  }
  $npm = Get-Command npm.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $npm) { $npm = Get-Command npm -ErrorAction SilentlyContinue | Select-Object -First 1 }
  if (-not $npm) { throw 'npm is required to install the Copilot CLI.' }
  $npmPath = if ($npm.Path) { $npm.Path } else { $npm.Source }

  $root = Join-Path $env:LOCALAPPDATA 'Microsoft\CopilotCLI-BYOK'
  $staging = Join-Path $root ('.install-' + [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Path $staging -Force -ErrorAction Stop
  try {
    Write-Host "Installing GitHub Copilot CLI for the current user under $root ..."
    $previousErrorPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $npmExitCode = 0
    try {
      & $npmPath install --global --prefix $staging --no-fund --no-audit '@github/copilot@latest'
      $npmExitCode = $LASTEXITCODE
    } finally {
      $ErrorActionPreference = $previousErrorPreference
    }
    if ($npmExitCode -ne 0) { throw "Copilot CLI installation failed (exit $npmExitCode)." }

    $manifestPath = Join-Path $staging 'node_modules\@github\copilot\package.json'
    $entryPoint = Join-Path $staging 'copilot.cmd'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $entryPoint -PathType Leaf)) {
      throw 'The Copilot CLI package does not contain the expected package manifest and copilot.cmd entry point.'
    }
    $version = [string]((Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json).version)
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'The Copilot CLI package has an invalid version.' }
    $destination = Join-Path $root $version
    if (Test-Path -LiteralPath $destination) {
      if (-not (Test-Path -LiteralPath (Join-Path $destination 'copilot.cmd') -PathType Leaf)) {
        throw 'The per-user Copilot CLI installation directory already exists but is not usable.'
      }
    } else {
      [IO.Directory]::Move($staging, $destination)
    }
    $env:PATH = $destination + [IO.Path]::PathSeparator + $env:PATH
  } finally {
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
  }
}

# PowerShell 7+ is RECOMMENDED (the Copilot CLI wants PS 6+ for its Windows shell integration).
# The wrapper's own steps - prompting, installing, minting the JWT, exporting the env vars - all
# work in Windows PowerShell 5.1, so we do EVERYTHING in THIS process. That matters: the
# COPILOT_PROVIDER_* env vars must be set in the real session, and a relaunched child process
# would lose them on exit. If we're on 5.1 we just make sure PS7 is available; at the very end we
# start Copilot in PS7, or open an interactive PS7 shell when automatic startup is disabled.
# Child processes inherit those env vars, so `copilot` gets the configured provider.
$script:PwshForFinalLaunch = $null
if ($PSVersionTable.PSVersion.Major -lt 7) {
  $existingPwsh = Get-PwshPath
  if ($existingPwsh) {
    # PS7 already present - remember it; we'll launch into it at the end (after env vars are set).
    $script:PwshForFinalLaunch = $existingPwsh
  }
  else {
    Write-Warning "Running Windows PowerShell $($PSVersionTable.PSVersion). PowerShell 7+ is recommended: this wrapper works here, but the 'copilot' CLI itself wants PS 6+ and may misbehave under 5.1."

    $doInstall = $false
    if ($InstallDeps) {
      $doInstall = $true
    }
    elseif ($script:IsInteractive) {
      $ans = Read-Host 'Install PowerShell 7 now? [Y/n]'
      $doInstall = ($ans -notmatch '^(n|no)$')
    }
    else {
      Write-Warning 'To install PowerShell 7 non-interactively, re-run with -InstallDeps.'
    }

    if ($doInstall) {
      try {
        Install-PowerShell7
        # PATH won't refresh in this 5.1 session; locate pwsh.exe directly so we can launch it later.
        $script:PwshForFinalLaunch = Get-PwshPath
        if (-not $script:PwshForFinalLaunch) {
          Write-Warning "PowerShell 7 installed but pwsh.exe could not be located. Open a NEW shell and re-run in pwsh after this completes."
        }
      }
      catch {
        Write-Warning "Automatic per-user PowerShell 7 install failed: $($_.Exception.Message)`nInstall PowerShell 7 separately, then re-run in pwsh."
      }
    }

    Write-Host 'Continuing under Windows PowerShell 5.1...'
  }
}

# Required params are NOT declared [Parameter(Mandatory)] on purpose: a mandatory prompt fires
# during param binding, BEFORE the PS-version check above can run, so a 5.1 user would be asked
# for ApimBaseUrl before being told to install PS7. Instead we load saved defaults, prompt for
# any missing value interactively, then persist the (non-secret) answers for next time.
$configDir  = Join-Path $env:USERPROFILE '.copilot-byok'
$configPath = Join-Path $configDir 'config.json'
$savedConfig = $null
if (Test-Path $configPath) {
  try { $savedConfig = Get-Content $configPath -Raw | ConvertFrom-Json } catch { $savedConfig = $null }
}

function Resolve-Setting {
  param([string] $Value, [string] $Saved, [string] $Prompt, [string] $Default)
  if ($Value)  { return $Value }   # explicit -param wins
  $fallback = if ($Saved) { $Saved } else { $Default }   # saved value beats the built-in default
  if ($script:IsInteractive) {
    $hint    = if ($fallback) { " [$fallback]" } else { '' }
    $entered = Read-Host ($Prompt + $hint)
    if (-not $entered -and $fallback) { return $fallback }   # Enter accepts the shown default
    return $entered
  }
  return $fallback   # non-interactive: fall back to saved, else built-in default
}

$ApimBaseUrl = Resolve-Setting -Value $ApimBaseUrl -Saved $savedConfig.ApimBaseUrl -Prompt 'APIM base URL (the /openai suffix is added automatically if omitted)'
$Model       = Resolve-Setting -Value $Model       -Saved $savedConfig.Model       -Prompt 'Model / deployment name' -Default 'auto'

if (-not $ApimBaseUrl) { throw '-ApimBaseUrl is required (the APIM gateway base URL, e.g. https://<apim>.azure-api.us).' }
if (-not $Model)       { throw '-Model is required (the deployed model/deployment name, e.g. gpt-5.6-sol, or "auto" to let the gateway route).' }
if ($AuthMode -eq 'okta' -and ([uri]$ApimBaseUrl).Scheme -ne 'https') { throw 'Okta credentials require an HTTPS gateway URL.' }

# Normalize: the inference routes live under /openai (the default route, and the only path the CLI's
# azure provider actually keeps), so append /openai only if the dev passed a bare host (and tolerate
# a trailing slash). This way a forgotten suffix can't silently break things later.
$ApimBaseUrl = $ApimBaseUrl.TrimEnd('/')
if ($ApimBaseUrl -notmatch '(?i)/openai$') { $ApimBaseUrl = "$ApimBaseUrl/openai" }


# Persist non-secret defaults (NEVER the subscription key or JWT) for the next run.
try {
  if (-not (Test-Path $configDir)) { New-Item -ItemType Directory -Path $configDir -Force | Out-Null }
  [pscustomobject]@{ ApimBaseUrl = $ApimBaseUrl; Model = $Model } |
    ConvertTo-Json | Set-Content -Path $configPath -Encoding utf8
}
catch { Write-Verbose "Could not save config to ${configPath}: $($_.Exception.Message)" }

# Resolve the credential that will ride in the api-key header, per auth mode.
if ($AuthMode -eq 'subscriptionKey') {
  if (-not $SubscriptionKey) { $SubscriptionKey = $env:APIM_SUBSCRIPTION_KEY }
  if (-not $SubscriptionKey -and $script:IsInteractive) {
    $storageHint = if ($PersistEnvironment) { 'saved in your Windows user environment' } else { 'not saved' }
    $secure = Read-Host "APIM subscription key (input hidden; $storageHint)" -AsSecureString
    if ($secure -and $secure.Length -gt 0) {
      $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
      try { $SubscriptionKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
      finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
  }
  if (-not $SubscriptionKey) {
    throw 'subscriptionKey mode: provide -SubscriptionKey or set $env:APIM_SUBSCRIPTION_KEY (your per-developer APIM subscription key).'
  }
  $credential = $SubscriptionKey
  $credKind   = 'APIM subscription key'
}
elseif ($AuthMode -eq 'okta') {
  if (-not $OktaConfigFile) { throw 'okta mode: -OktaConfigFile is required.' }
  $oktaDirectory = Join-Path $PSScriptRoot 'okta'
  Initialize-OktaRuntime -Directory $oktaDirectory -AllowInstall:$InstallDeps -Interactive:$script:IsInteractive
  $tokenHelper = Join-Path $PSScriptRoot 'get-okta-token.ps1'
  $oktaPath = (Resolve-Path -LiteralPath $OktaConfigFile -ErrorAction Stop).ProviderPath
  Initialize-ByokOktaSession -HelperPath $tokenHelper -ConfigFile $oktaPath -Login:$Login -Enroll:$Enroll
  $invocation = "& '" + $tokenHelper.Replace("'", "''") + "' -ConfigFile '" + $oktaPath.Replace("'", "''") + "'"
  $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($invocation))
  $tokenShell = Get-PwshPath
  if (-not $tokenShell) { $tokenShell = Join-Path $PSHOME 'powershell.exe' }
  $credentialCommand = '"' + $tokenShell + '" -NoLogo -NoProfile -NonInteractive -EncodedCommand ' + $encodedCommand
  $credKind = 'Okta JWT (OS-protected renewable user grant)'
}
else {
  if (-not $AppId) { throw 'jwt mode: -AppId (the BYOK gateway app/client ID GUID) is required.' }
  $targetCloud = Resolve-ByokAzureCloud -GatewayUrl $ApimBaseUrl -Cloud $Cloud -Interactive:$script:IsInteractive
  $ctx = $null
  Initialize-ByokAzureAccount -Cloud $targetCloud -TenantId $TenantId -AppId $AppId -Login:$Login -UseDeviceCode:$UseDeviceCode -Interactive:$script:IsInteractive -AllowInstall:$InstallDeps -Account ([ref]$ctx)

  if ($RefreshToken) {
    $tokenHelper = Join-Path $PSScriptRoot 'get-byok-token.ps1'
    $azureConfigDirectory = if ($env:AZURE_CONFIG_DIR) { [IO.Path]::GetFullPath($env:AZURE_CONFIG_DIR) } else { Join-Path $env:USERPROFILE '.azure' }
    $tokenParameters = [ordered]@{
      AppId = $AppId
      Cloud = $ctx.environmentName
      TenantId = $ctx.tenantId
      AccountName = $ctx.user.name
      AzureConfigDirectory = $azureConfigDirectory
    }
    $preflightToken = $null
    try {
      $preflightToken = & $tokenHelper @tokenParameters
      if ($LASTEXITCODE -ne 0) { throw 'Gateway token acquisition failed. Rerun this launcher with -Login (add -UseDeviceCode on a VM), using the intended cloud, account and cache.' }
      Write-ByokJwtAccessGuidance -Token $preflightToken
    } finally { $preflightToken = $null }
    $invokeParts = @("& '" + $tokenHelper.Replace("'", "''") + "'")
    foreach ($name in $tokenParameters.Keys) { $invokeParts += '-' + $name + " '" + ([string]$tokenParameters[$name]).Replace("'", "''") + "'" }
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(($invokeParts -join ' ')))
    $tokenShell = Get-PwshPath
    if (-not $tokenShell) { $tokenShell = Join-Path $PSHOME 'powershell.exe' }
    $credentialCommand = '"' + $tokenShell + '" -NoLogo -NoProfile -NonInteractive -EncodedCommand ' + $encodedCommand
    $credKind = 'Entra JWT (per-request Azure CLI cache)'
  }
  else {
    $credential = az account get-access-token --scope "$AppId/.default" --query accessToken -o tsv 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $credential) {
      throw 'Could not acquire the gateway token. Sign in in the pinned cloud and verify the delegated gateway permission.'
    }
    Write-ByokJwtAccessGuidance -Token $credential
    $credKind = 'Entra JWT (~1h)'
  }
}

$baseUrl = $ApimBaseUrl.TrimEnd('/')

if ($Test) {
  if ($WireApi -eq 'responses') {
    $uri  = "$baseUrl/v1/responses"
    $body = '{"model":"' + $Model + '","input":"say hi in three words"}'
  }
  else {
    $uri  = "$baseUrl/v1/chat/completions"
    $body = '{"model":"' + $Model + '","messages":[{"role":"user","content":"say hi in three words"}]}'
  }

  $curlArgs = @('-sk', '-w', "`nhttp=%{http_code}`n", '--max-time', '40')
  if ($ApimPrivateIp) {
    $apimHost = ([Uri]$baseUrl).Host
    $curlArgs += @('--resolve', "${apimHost}:443:$ApimPrivateIp")
  }
  $curlArgs += @('-X', 'POST', $uri,
                 '-H', "api-key: $credential",
                 '-H', 'Content-Type: application/json',
                 '-d', $body)

  Write-Host "POST $uri  (wireApi=$WireApi, authMode=$AuthMode, model=$Model, credential=$credKind, length=$($credential.Length))"
  & curl.exe @curlArgs
  return
}

# Configuring env vars is pointless without the CLI. Detect a missing CLI and either install it
# per-user (with -InstallDeps, or after an interactive prompt) or stop with manual guidance.
$copilotPath = Resolve-CopilotCommand
if (-not $copilotPath) {
  $doInstallCli = $false
  if ($InstallDeps) {
    $doInstallCli = $true
  }
  elseif ($script:IsInteractive) {
    $ans = Read-Host 'GitHub Copilot CLI is not installed. Install it for the current user now? [Y/n]'
    $doInstallCli = ($ans -notmatch '^(n|no)$')
  }

  if ($doInstallCli) {
    $node = Resolve-NodeCommand
    if ((Get-NodeMajorVersion -Command $node) -lt 22) {
      Install-NodeJs
      Update-SessionPath
      $node = Resolve-NodeCommand
    }
    if ((Get-NodeMajorVersion -Command $node) -lt 22) {
      throw 'Node.js 22+ is still unavailable after the per-user installation.'
    }
    Install-CopilotCli
    $copilotPath = Resolve-CopilotCommand
    if (-not $copilotPath) {
      throw 'The per-user installation completed but `copilot` could not be located.'
    }
    Write-Host "Copilot CLI installed: $copilotPath"
  }
  else {
    throw @"
GitHub Copilot CLI (``copilot``) was not found on PATH.

Re-run this script with -InstallDeps for a non-elevated per-user installation under LOCALAPPDATA,
or install Node.js 22+ and the Copilot CLI separately, then verify with: copilot --version
"@
  }
}

$env:COPILOT_OFFLINE = 'true'
$env:COPILOT_AUTO_UPDATE = 'false'
if ($RefreshToken) {
  $providerHelp = (& $copilotPath help providers 2>$null) -join "`n"
  if ($LASTEXITCODE -ne 0 -or $providerHelp -notmatch '\bCOPILOT_PROVIDER_API_KEY_COMMAND\b') {
    throw 'This Copilot CLI does not advertise credential-command support. Update it before enabling -RefreshToken.'
  }
}

$environmentValues = [ordered]@{
  COPILOT_PROVIDER_BASE_URL = $baseUrl
  COPILOT_PROVIDER_TYPE = 'azure'
  COPILOT_PROVIDER_WIRE_API = $WireApi
  COPILOT_PROVIDER_BEARER_TOKEN = $null
  COPILOT_PROVIDER_API_KEY = $null
  COPILOT_PROVIDER_API_KEY_COMMAND = $null
  COPILOT_MODEL = $Model
  COPILOT_OFFLINE = 'true'
  COPILOT_AUTO_UPDATE = 'false'
  COPILOT_PROVIDER_MAX_PROMPT_TOKENS = $env:COPILOT_PROVIDER_MAX_PROMPT_TOKENS
  COPILOT_PROVIDER_MAX_OUTPUT_TOKENS = $env:COPILOT_PROVIDER_MAX_OUTPUT_TOKENS
}
if ($RefreshToken) {
  $environmentValues.COPILOT_PROVIDER_API_KEY_COMMAND = $credentialCommand
  $credential = $null
} else {
  $environmentValues.COPILOT_PROVIDER_API_KEY = $credential
}
if ($AuthMode -eq 'jwt') { $environmentValues.AZURE_CONFIG_DIR = $env:AZURE_CONFIG_DIR }

# The CLI looks up token limits from a built-in model catalog. A gateway-routed name like 'auto'
# isn't in that catalog, so the CLI warns and falls back to tiny defaults. Set the limits
# explicitly: honor -MaxPromptTokens/-MaxOutputTokens if given. Named GPT-5.1/GPT-5.6 models and
# non-catalog models share a 272000 input budget; non-catalog output defaults to 32768.
$catalogModels = @('gpt-4.1', 'gpt-4.1-mini', 'gpt-4o', 'gpt-4o-mini', 'gpt-5.1', 'gpt-5', 'gpt-5.6-sol', 'gpt-5.6-terra', 'gpt-5.6-luna', 'o3', 'o4-mini')
$isCatalogModel = $catalogModels -contains $Model
if ($MaxPromptTokens -gt 0) {
  $environmentValues.COPILOT_PROVIDER_MAX_PROMPT_TOKENS = "$MaxPromptTokens"
}
elseif (-not $isCatalogModel -or $Model -match '^gpt-5\.(1|6)(-|$)') {
  $environmentValues.COPILOT_PROVIDER_MAX_PROMPT_TOKENS = '272000'
}
if ($MaxOutputTokens -gt 0) {
  $environmentValues.COPILOT_PROVIDER_MAX_OUTPUT_TOKENS = "$MaxOutputTokens"
}
elseif (-not $isCatalogModel) {
  $environmentValues.COPILOT_PROVIDER_MAX_OUTPUT_TOKENS = '32768'
}
$userPath = $null
if ($PersistEnvironment) {
  $userPath = Get-ByokUserPath -ProcessPath $env:PATH -PwshPath (Get-PwshPath)
  $environmentValues.Path = $env:PATH
}
Set-ByokEnvironment -Values $environmentValues -Persist:$PersistEnvironment -UserPath $userPath

Write-Host "Configured Copilot CLI for BYOK ($AuthMode):"
Write-Host "  COPILOT_PROVIDER_BASE_URL = $env:COPILOT_PROVIDER_BASE_URL"
Write-Host "  COPILOT_PROVIDER_TYPE     = $env:COPILOT_PROVIDER_TYPE"
Write-Host "  COPILOT_PROVIDER_WIRE_API = $env:COPILOT_PROVIDER_WIRE_API"
Write-Host "  COPILOT_OFFLINE           = $env:COPILOT_OFFLINE"
Write-Host "  COPILOT_AUTO_UPDATE       = $env:COPILOT_AUTO_UPDATE"
if ($PersistEnvironment) {
  Write-Host '  Settings persisted in Windows User scope; restart existing terminal hosts to pick them up.'
  if (-not $RefreshToken) { Write-Warning 'The static credential is stored unencrypted in your Windows user environment. Use -PersistEnvironment:$false for process-only settings.' }
}
if ($RefreshToken) {
  Write-Host '  COPILOT_PROVIDER_API_KEY_COMMAND = <pinned token helper>'
} else {
  Write-Host "  COPILOT_PROVIDER_API_KEY  = <hidden $credKind, length=$($credential.Length)>"
}
Write-Host "  COPILOT_MODEL             = $env:COPILOT_MODEL"
if ($env:COPILOT_PROVIDER_MAX_PROMPT_TOKENS) {
  Write-Host "  COPILOT_PROVIDER_MAX_PROMPT_TOKENS = $env:COPILOT_PROVIDER_MAX_PROMPT_TOKENS"
}
if ($env:COPILOT_PROVIDER_MAX_OUTPUT_TOKENS) {
  Write-Host "  COPILOT_PROVIDER_MAX_OUTPUT_TOKENS = $env:COPILOT_PROVIDER_MAX_OUTPUT_TOKENS"
}
if ($AuthMode -eq 'jwt') {
  Write-Host '  Entra token acquired; APIM authorization has not been checked by this launcher.'
  Write-Host '  A cached token can retain old tier roles. After group changes, use -Login (and -UseDeviceCode on a VM); -RefreshToken alone may reuse the cache.'
}
Write-Host ""
if ($PrintOnly) { return }
if ($VSCodeChat) {
  $launchParameters = @{ CopilotPath = $copilotPath }
  if ($VSCodeVsixPath) { $launchParameters.VsixPath = $VSCodeVsixPath }
  if ($VSCodePath) { $launchParameters.CodePath = $VSCodePath }
  if ($VSCodeSdkPath) { $launchParameters.CopilotSdkPath = $VSCodeSdkPath }
  if ($env:COPILOT_HOME) { $launchParameters.CopilotHome = $env:COPILOT_HOME }
  $launcher = Join-Path $PSScriptRoot 'start-vscode-acp.ps1'
  if ($PSVersionTable.PSVersion.Major -lt 7) {
    if (-not $script:PwshForFinalLaunch) { throw '-VSCodeChat requires PowerShell 7 or later.' }
    $launchArguments = @('-NoLogo', '-NoProfile', '-File', $launcher)
    foreach ($name in $launchParameters.Keys) {
      $launchArguments += "-$name", [string]$launchParameters[$name]
    }
    & $script:PwshForFinalLaunch @launchArguments
  } else {
    & $launcher @launchParameters
  }
  exit $LASTEXITCODE
}
if ($StartCopilot) {
  if ($PSVersionTable.PSVersion.Major -lt 7 -and -not $script:PwshForFinalLaunch) {
    throw 'PowerShell 7 is required for automatic Copilot startup. Install it or use -StartCopilot:$false to configure without starting Copilot.'
  }
  Set-Location -LiteralPath $HOME -ErrorAction Stop
  Write-Host 'Starting Copilot CLI...'
  if ($script:PwshForFinalLaunch) {
    $copilotInvocation = "`$ErrorActionPreference = 'Stop'; & '" + $copilotPath.Replace("'", "''") + "'; exit `$LASTEXITCODE"
    $encodedCopilot = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($copilotInvocation))
    & $script:PwshForFinalLaunch -NoLogo -NoProfile -EncodedCommand $encodedCopilot
  } else {
    & $copilotPath
  }
  if ($LASTEXITCODE -ne 0) { throw "Copilot CLI exited with code $LASTEXITCODE." }
  return
}
if ($RefreshToken) {
  Write-Host "Copilot will acquire the gateway token per request using the pinned credential helper. Run 'copilot' now."
}
elseif ($AuthMode -eq 'jwt') {
  Write-Host "Token expires in ~1 hour. Re-run to refresh, then run 'copilot'."
}
else {
  Write-Host "Subscription key does not expire. Run 'copilot' now."
}

# If we did all this under Windows PowerShell 5.1 but PS7 is available, drop the user into an
# interactive PS7 shell now. It inherits the COPILOT_PROVIDER_* env vars we just set (and the PATH
# entry for the npm-global copilot), so `copilot` runs on the supported PowerShell with BYOK config.
if ($script:PwshForFinalLaunch -and $script:IsInteractive) {
  Write-Host ""
  Write-Host "Opening PowerShell 7 with your BYOK configuration loaded. Type 'copilot' to start; 'exit' to return."
  & $script:PwshForFinalLaunch -NoLogo -NoExit
}
