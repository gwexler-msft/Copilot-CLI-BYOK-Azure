#requires -Version 5.1
[CmdletBinding()]
param(
  [string] $LauncherPath = (Join-Path $PSScriptRoot '..\copilot-cli-byok.ps1'),
  [string] $ShellScriptDirectory = (Join-Path $PSScriptRoot '..')
)

$ErrorActionPreference = 'Stop'
$parseErrors = $null
$launcherAst = [System.Management.Automation.Language.Parser]::ParseFile(
  (Resolve-Path -LiteralPath $LauncherPath).ProviderPath, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'Launcher syntax errors prevent prerequisite tests.' }
$functions = @{}
foreach ($name in @('Get-PwshPath', 'Get-NodeMajorVersion', 'Resolve-NodeCommand', 'Update-SessionPath', 'Initialize-OktaRuntime', 'Resolve-CopilotCommand')) {
  $definition = $launcherAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
  }, $true)
  if (-not $definition) { throw ('Missing prerequisite function: ' + $name) }
  $functions[$name] = $definition.Body.GetScriptBlock()
}

$previousPath = $env:PATH
$previousLocalAppData = $env:LOCALAPPDATA
$previousProgramFiles = $env:ProgramFiles
$previousProgramFilesX86 = ${env:ProgramFiles(x86)}
$previousOs = $env:OS
$previousExitCode = $global:LASTEXITCODE
$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('byok-prerequisites-' + [guid]::NewGuid().ToString('N'))
$script:passed = 0

function Assert-PortableShellScript {
  param([string] $Path)
  $bytes = [IO.File]::ReadAllBytes($Path)
  if ($bytes -contains 13) {
    throw ('Shell script must use LF line endings, not CRLF or bare CR: ' + $Path)
  }
  if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
    throw ('Shell script must use UTF-8 without a BOM: ' + $Path)
  }
  try { $null = ([Text.UTF8Encoding]::new($false, $true)).GetString($bytes) }
  catch [Text.DecoderFallbackException] { throw ('Shell script must use valid UTF-8: ' + $Path) }
}

function Invoke-PrerequisiteCase {
  param([string] $Name, [scriptblock] $Test)
  & $Test
  $script:passed++
  Write-Output ('PASS: ' + $Name)
}

try {
  $shellScripts = @('copilot-cli-byok.sh', 'get-byok-token.sh', 'get-okta-token.sh', 'resolve-copilot-tools.sh') |
    ForEach-Object { Join-Path $ShellScriptDirectory $_ }
  $shellScripts += @(
    (Join-Path $PSScriptRoot 'copilot-prerequisites.Tests.sh'),
    (Join-Path $PSScriptRoot 'copilot-macos-dependencies.Tests.sh'),
    (Join-Path $PSScriptRoot 'copilot-credential.Tests.sh')
  )
  foreach ($path in $shellScripts) {
    Invoke-PrerequisiteCase ('portable shell encoding: ' + (Split-Path -Leaf $path)) {
      Assert-PortableShellScript -Path $path
    }
  }
  Invoke-PrerequisiteCase 'dependency installation defaults off and requires explicit approval' {
    $parameters = @($launcherAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'InstallDeps' })
    if ($parameters.Count -ne 1) { throw 'The launcher must expose one dependency-installation switch.' }
    $binding = [scriptblock]::Create('param(' + $parameters[0].Extent.Text + ') $InstallDeps.IsPresent')
    $default = & $binding
    $enabled = & $binding -InstallDeps
    $disabled = & $binding -InstallDeps:$false
    if ($default -ne $false -or $enabled -ne $true -or $disabled -ne $false) {
      throw 'Dependency installation must default off while retaining explicit opt-in and opt-out.'
    }
  }
  Invoke-PrerequisiteCase 'automatic CLI updates are disabled in process and managed user settings' {
    $managedAssignments = @($launcherAst.EndBlock.Statements | Where-Object {
      $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
      $_.Left.Extent.Text -ceq '$environmentValues'
    })
    $processAssignments = @($launcherAst.EndBlock.Statements | Where-Object {
      $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
      $_.Left.Extent.Text -ceq '$env:COPILOT_AUTO_UPDATE'
    })
    if ($managedAssignments.Count -ne 1 -or $processAssignments.Count -ne 1) {
      throw 'The launcher must configure automatic updates in both managed settings and the current process.'
    }
    $values = & ([scriptblock]::Create($managedAssignments[0].Right.Extent.Text))
    $processValue = & ([scriptblock]::Create($processAssignments[0].Right.Extent.Text))
    if ($values.COPILOT_AUTO_UPDATE -cne 'false' -or
        $processValue -cne 'false') {
      throw 'Automatic CLI updates must be explicitly disabled with the string false.'
    }
  }
  $null = New-Item -ItemType Directory -Path $temporaryRoot
  $validShell = [Text.Encoding]::UTF8.GetBytes("#!/usr/bin/env bash`nprintf fixture`n")
  $encodingCases = @(
    @{ Name = 'LF'; Bytes = $validShell; Reject = $false },
    @{ Name = 'CRLF'; Bytes = [Text.Encoding]::UTF8.GetBytes("#!/usr/bin/env bash`r`nprintf fixture`r`n"); Reject = $true },
    @{ Name = 'BOM'; Bytes = [byte[]](@(239, 187, 191) + $validShell); Reject = $true },
    @{ Name = 'invalid-UTF8'; Bytes = [byte[]]@(255, 10); Reject = $true },
    @{ Name = 'no-final-newline'; Bytes = [Text.Encoding]::UTF8.GetBytes('#!/usr/bin/env bash'); Reject = $false }
  )
  foreach ($case in $encodingCases) {
    Invoke-PrerequisiteCase ('shell encoding guard: ' + $case.Name) {
      $path = Join-Path $temporaryRoot ('encoding-' + $case.Name + '.sh')
      [IO.File]::WriteAllBytes($path, $case.Bytes)
      $message = $null
      try { Assert-PortableShellScript -Path $path }
      catch { $message = $_.Exception.Message }
      if ([bool]$message -ne $case.Reject -or ($message -and $message -notlike '*Shell script*')) {
        throw ('Unexpected shell encoding result: ' + $case.Name)
      }
    }
  }
  $env:LOCALAPPDATA = $temporaryRoot
  $env:ProgramFiles = Join-Path $temporaryRoot 'ProgramFiles'
  ${env:ProgramFiles(x86)} = Join-Path $temporaryRoot 'ProgramFilesX86'
  $env:OS = 'Windows_NT'
  $fixtures = @{}
  $versionCases = @(
    @{ Name = 'supported-22'; Body = '$global:LASTEXITCODE = 0; ''v22.19.0'''; Major = 22 },
    @{ Name = 'supported-24'; Body = '$global:LASTEXITCODE = 0; ''v24.22.0'''; Major = 24 },
    @{ Name = 'older-20'; Body = '$global:LASTEXITCODE = 0; ''v20.19.0'''; Major = 20 },
    @{ Name = 'prerelease'; Body = '$global:LASTEXITCODE = 0; ''v24.0.0-rc.1'''; Major = 24 },
    @{ Name = 'empty-output'; Body = '$global:LASTEXITCODE = 0'; Reject = $true },
    @{ Name = 'malformed-output'; Body = '$global:LASTEXITCODE = 0; ''private-fixture-details'''; Reject = $true },
    @{ Name = 'multiple-versions'; Body = '$global:LASTEXITCODE = 0; ''v22.19.0''; ''v24.22.0'''; Reject = $true },
    @{ Name = 'failed-command'; Body = '$global:LASTEXITCODE = 17; ''v24.22.0'''; Reject = $true },
    @{ Name = 'stderr'; Body = '$global:LASTEXITCODE = 0; Write-Error ''private-fixture-details'' -ErrorAction Continue'; Reject = $true }
  )
  foreach ($case in $versionCases) {
    $path = Join-Path $temporaryRoot ('node-' + $case.Name + '.ps1')
    $contents = 'if ($args.Count -ne 1 -or $args[0] -cne ''--version'') { throw ''Unexpected Node probe arguments.'' }' +
      [Environment]::NewLine + $case.Body
    Set-Content -LiteralPath $path -Value $contents -Encoding UTF8
    $fixtures[$case.Name] = $path
  }
  $oktaDirectory = Join-Path $temporaryRoot 'okta'
  $null = New-Item -ItemType Directory -Path $oktaDirectory
  Set-Content -LiteralPath (Join-Path $oktaDirectory 'package.json') -Value '{"dependencies":{}}' -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $oktaDirectory 'token.mjs') -Value 'export {};' -Encoding UTF8

  & {
    Set-Item Function:Get-NodeMajorVersion $functions['Get-NodeMajorVersion']
    Invoke-PrerequisiteCase 'an absent Node command remains distinct from a failed probe' {
      if ((Get-NodeMajorVersion -Command $null) -ne 0) { throw 'Absent Node was not reported as absent.' }
    }
    foreach ($case in $versionCases) {
      Invoke-PrerequisiteCase ('Node version probe: ' + $case.Name) {
        $result = @()
        $message = $null
        try { $result = @(Get-NodeMajorVersion -Command ([pscustomobject]@{ Source = $fixtures[$case.Name] })) }
        catch { $message = $_.Exception.Message }
        if ($case.Reject) {
          if (-not $message -or $message -notlike '*Node.js*version*' -or $message -notlike '*existing*' -or
              $message.Contains('private-fixture-details') -or $result.Count) {
            throw ('Unverifiable Node was not rejected explicitly and safely: ' + $case.Name)
          }
        } elseif ($message -or $result.Count -ne 1 -or $result[0] -ne $case.Major) {
          throw ('Unexpected Node major version: ' + $case.Name)
        }
      }
    }
  }

  & {
    foreach ($name in @('Get-NodeMajorVersion', 'Resolve-NodeCommand', 'Initialize-OktaRuntime')) {
      Set-Item ('Function:' + $name) $functions[$name]
    }
    $state = @{}
    function Update-SessionPath {
      param([string] $PreferredDirectory)
      $state.refreshes++
      if ($state.failRefresh) { throw 'Synthetic registered PATH refresh failure.' }
      $state.refreshed = $true
      if ($PreferredDirectory) { $state.preferredDirectory = $PreferredDirectory }
    }
    function Get-Command {
      [CmdletBinding()]
      param([string] $Name, [object] $CommandType, [switch] $All)
      if ($Name -ne 'node') { throw ('Unexpected command discovery: ' + $Name) }
      if ($state.refreshed -and $state.command) {
        foreach ($path in @($state.command)) { [pscustomobject]@{ Source = $path } }
      }
    }
    function Install-NodeJs {
      $state.installations++
      $state.command = $fixtures['supported-24']
    }
    function Read-Host { throw 'Prerequisite tests must not prompt.' }
    foreach ($case in @(
      @{ Name = 'registered Node is reused with a stale process PATH'; Fixture = 'supported-22'; Installations = 0 },
      @{ Name = 'a compatible installed Node is reused behind an older PATH entry'; Fixture = @('older-20', 'supported-24'); Installations = 0 },
      @{ Name = 'approved missing Node may be installed'; Installations = 1 },
      @{ Name = 'approved verified older Node may be upgraded'; Fixture = 'older-20'; Installations = 1 },
      @{ Name = 'missing Node still requires consent'; NoApproval = $true; Reject = $true; Installations = 0 },
      @{ Name = 'older Node still requires consent'; Fixture = 'older-20'; NoApproval = $true; Reject = $true; Installations = 0 },
      @{ Name = 'empty installed-Node probe never triggers installation'; Fixture = 'empty-output'; Reject = $true; Installations = 0 },
      @{ Name = 'failed installed-Node probe never triggers installation'; Fixture = 'failed-command'; Reject = $true; Installations = 0 },
      @{ Name = 'registered PATH failure never triggers installation'; Fixture = 'supported-22'; FailRefresh = $true; Reject = $true; Installations = 0 }
    )) {
      Invoke-PrerequisiteCase $case.Name {
        $state.Clear()
        $state.command = if ($case.Fixture) { @($case.Fixture | ForEach-Object { $fixtures[$_] }) } else { $null }
        $state.refreshed = $false
        $state.refreshes = 0
        $state.installations = 0
        $state.failRefresh = [bool]$case.FailRefresh
        $message = $null
        try { Initialize-OktaRuntime -Directory $oktaDirectory -AllowInstall:(-not $case.NoApproval) }
        catch { $message = $_.Exception.Message }
        if ([bool]$message -ne [bool]$case.Reject -or $state.installations -ne $case.Installations -or
            $state.refreshes -lt 1) {
          throw ('Prerequisite detection or installation consent failed: ' + $case.Name)
        }
      }
    }
  }

  & {
    Set-Item Function:Resolve-NodeCommand $functions['Resolve-NodeCommand']
    $expectedNode = Join-Path $env:ProgramFiles 'nodejs\node.exe'
    $state = @{ denySystem = $false; preferredDirectory = $null }
    function Update-SessionPath {
      param([string] $PreferredDirectory)
      $state.preferredDirectory = $PreferredDirectory
    }
    function Get-Command {
      [CmdletBinding()]
      param([string] $Name, [object] $CommandType, [switch] $All)
      if ($Name -ne 'node') { throw 'Unexpected system Node discovery command.' }
    }
    function Test-Path {
      [CmdletBinding()]
      param([string] $LiteralPath, [object] $PathType)
      if ($state.denySystem) { throw [UnauthorizedAccessException]::new('Synthetic system Node access denial.') }
      return $LiteralPath -ceq $expectedNode
    }
    function Get-NodeMajorVersion {
      param([object] $Command)
      if ($Command.Source -cne $expectedNode) { throw 'Unexpected Node version candidate.' }
      return 24
    }
    function Get-ChildItem { throw 'Portable tools were searched before the system installation.' }
    Invoke-PrerequisiteCase 'system Node is discovered before private portable copies' {
      $command = Resolve-NodeCommand
      if ($command.Source -cne $expectedNode -or $state.preferredDirectory -cne (Split-Path -Parent $expectedNode)) {
        throw 'System Node was not selected for subsequent helper calls.'
      }
    }
    Invoke-PrerequisiteCase 'system Node access denial stops discovery instead of falling back to installation' {
      $state.denySystem = $true
      $message = $null
      try { $null = Resolve-NodeCommand } catch { $message = $_.Exception.Message }
      if ($message -cne 'Synthetic system Node access denial.') { throw 'System tool access denial was hidden.' }
    }
  }

  & {
    Set-Item Function:Get-PwshPath $functions['Get-PwshPath']
    $state = @{ refreshed = $false }
    function Update-SessionPath { $state.refreshed = $true }
    function Get-Command {
      [CmdletBinding()]
      param([string] $Name)
      if ($Name -ne 'pwsh') { throw 'Unexpected PowerShell discovery command.' }
      if ($state.refreshed) { [pscustomobject]@{ Source = $fixtures['supported-22'] } }
    }
    function Test-Path { throw 'PowerShell discovery reached directory fallback before refreshing PATH.' }
    Invoke-PrerequisiteCase 'registered PowerShell is discovered before directory fallback' {
      if ((Get-PwshPath) -cne $fixtures['supported-22']) { throw 'Registered PowerShell was not reused.' }
    }
  }

  & {
    Set-Item Function:Resolve-CopilotCommand $functions['Resolve-CopilotCommand']
    $state = @{}
    function Update-SessionPath { $state.refreshed = $true }
    function Resolve-NodeCommand {
      $state.nodeChecks++
      if (-not $state.refreshed -or $state.failNode) { throw 'Native Copilot must not require a Node probe.' }
    }
    function Get-Command {
      [CmdletBinding()]
      param([string] $Name)
      if ($Name -ne 'copilot' -or -not $state.refreshed) { throw 'Copilot discovery preceded PATH refresh.' }
      [pscustomobject]@{
        Path = if ($state.sourceOnly) { $null } else { $state.path }
        Source = $state.path
        Name = 'copilot'
      }
    }
    foreach ($case in @(
      @{ Name = 'native Copilot does not require a working Node'; Leaf = 'copilot.exe'; NodeChecks = 0; FailNode = $true },
      @{ Name = 'native Copilot Source works without a Path property'; Leaf = 'copilot.exe'; NodeChecks = 0; FailNode = $true; SourceOnly = $true },
      @{ Name = 'npm cmd shim still resolves Node before use'; Leaf = 'copilot.cmd'; NodeChecks = 1 },
      @{ Name = 'npm PowerShell shim still resolves Node before use'; Leaf = 'copilot.ps1'; NodeChecks = 1 }
    )) {
      Invoke-PrerequisiteCase $case.Name {
        $state.Clear()
        $state.path = Join-Path $temporaryRoot $case.Leaf
        $state.sourceOnly = $case.SourceOnly
        $state.nodeChecks = 0
        $state.failNode = $case.FailNode
        if ((Resolve-CopilotCommand) -cne $state.path -or $state.nodeChecks -ne $case.NodeChecks) {
          throw ('Unexpected Copilot Node prerequisite: ' + $case.Name)
        }
      }
    }
    $nativeShimDirectory = Join-Path $temporaryRoot 'node_modules\.bin'
    $nativePackageDirectory = Join-Path $temporaryRoot 'node_modules\@github\copilot-win32-x64'
    $null = New-Item -ItemType Directory -Path $nativeShimDirectory,$nativePackageDirectory -Force
    $state.path = Join-Path $nativeShimDirectory 'copilot.ps1'
    $nativeCopilot = Join-Path $nativePackageDirectory 'copilot.exe'
    New-Item -ItemType File -Path $state.path,$nativeCopilot -Force | Out-Null
    $state.Clear()
    $state.refreshed = $false
    $state.path = Join-Path $nativeShimDirectory 'copilot.ps1'
    $state.nodeChecks = 0
    if ((Resolve-CopilotCommand) -cne (Resolve-Path $nativeCopilot).Path -or $state.nodeChecks -ne 0) {
      throw 'npm Copilot shim did not resolve its sibling native executable.'
    }
  }

  & {
    Set-Item Function:Update-SessionPath $functions['Update-SessionPath']
    Invoke-PrerequisiteCase 'PATH refresh preserves process overrides and deduplicates registered entries' {
      $separator = [string][IO.Path]::PathSeparator
      $env:PATH = 'byok-fixture-path' + $separator + 'BYOK-FIXTURE-PATH'
      $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
      $user = [Environment]::GetEnvironmentVariable('Path', 'User')
      $merged = ($env:PATH, $user, $machine | Where-Object { $_ }) -join $separator
      $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $expected = (($merged -split [regex]::Escape($separator)) | Where-Object { $_ -and $seen.Add($_) }) -join $separator
      Update-SessionPath
      if ($env:PATH -cne $expected) { throw 'PATH refresh changed precedence or retained duplicate entries.' }
      Update-SessionPath -PreferredDirectory $temporaryRoot
      $entries = $env:PATH -split [regex]::Escape($separator)
      if ($entries[0] -cne $temporaryRoot -or @($entries | Where-Object { $_ -ceq $temporaryRoot }).Count -ne 1) {
        throw 'The selected Node directory did not take precedence for subsequent helper calls.'
      }
    }
  }
  & {
    $startupStatements = @($launcherAst.EndBlock.Statements | Where-Object {
      $_ -is [System.Management.Automation.Language.IfStatementAst] -and
      $_.Clauses[0].Item1.Extent.Text -ceq '$StartCopilot'
    })
    $printOnlyStatements = @($launcherAst.EndBlock.Statements | Where-Object {
      $_ -is [System.Management.Automation.Language.IfStatementAst] -and
      $_.Clauses[0].Item1.Extent.Text -ceq '$PrintOnly'
    })
    if ($startupStatements.Count -ne 1 -or $printOnlyStatements.Count -ne 1) {
      throw 'Expected one automatic-startup block and one print-only guard.'
    }
    $startup = [scriptblock]::Create($printOnlyStatements[0].Extent.Text + "`n" + $startupStatements[0].Extent.Text)
    $state = @{}
    function Set-Location {
      [CmdletBinding()]
      param([string] $LiteralPath)
      if ($state.failLocation) { throw 'Synthetic home-directory change failure.' }
      Microsoft.PowerShell.Management\Set-Location -LiteralPath $LiteralPath -ErrorAction Stop
    }
    function Invoke-CopilotFixture {
      $state.calls++
      $state.directory = (Get-Location).ProviderPath
      $state.mode = 'direct'
      $global:LASTEXITCODE = 0
    }
    function Invoke-PwshFixture {
      param([switch] $NoLogo, [switch] $NoProfile, [string] $EncodedCommand)
      if (-not $NoLogo -or -not $NoProfile -or -not $EncodedCommand) {
        throw 'Unexpected PowerShell handoff arguments.'
      }
      $state.calls++
      $state.directory = (Get-Location).ProviderPath
      $state.mode = 'handoff'
      $global:LASTEXITCODE = 0
    }
    $cases = @(
      @{ Name = 'PowerShell handoff launches from home'; Handoff = $true; Mode = 'handoff' },
      @{ Name = 'setup-only preserves the working directory'; NoStart = $true },
      @{ Name = 'print-only preserves the working directory'; PrintOnly = $true },
      @{ Name = 'home-directory failure prevents startup'; Handoff = $true; FailLocation = $true }
    )
    if ($PSVersionTable.PSVersion.Major -ge 7) {
      $cases = @(@{ Name = 'direct Copilot launches from home'; Mode = 'direct' }) + $cases
    }
    foreach ($case in $cases) {
      Invoke-PrerequisiteCase $case.Name {
        $state.Clear()
        $state.calls = 0
        $state.failLocation = $case.FailLocation
        $PrintOnly = [bool]$case.PrintOnly
        $StartCopilot = -not $case.NoStart
        $copilotPath = 'Invoke-CopilotFixture'
        $script:PwshForFinalLaunch = if ($case.Handoff) { 'Invoke-PwshFixture' } else { $null }
        $message = $null
        Push-Location -LiteralPath $temporaryRoot
        try {
          try { & $startup } catch { $message = $_.Exception.Message }
          if ($case.FailLocation) {
            if ($message -cne 'Synthetic home-directory change failure.') {
              throw 'A failed home-directory change must stop startup with the original error.'
            }
          } elseif ($message) {
            throw $message
          }
          $shouldLaunch = -not ($case.NoStart -or $case.PrintOnly -or $case.FailLocation)
          $expectedDirectory = if ($shouldLaunch) { $HOME } else { $temporaryRoot }
          if ($state.calls -ne [int]$shouldLaunch -or (Get-Location).ProviderPath -ne $expectedDirectory) {
            throw ('Unexpected startup or directory change: ' + $case.Name)
          }
          if ($shouldLaunch -and ($state.directory -ne $HOME -or $state.mode -cne $case.Mode)) {
            throw ('Copilot did not inherit the home working directory: ' + $case.Name)
          }
        } finally {
          Pop-Location
        }
      }
    }
  }
  Write-Output ('All ' + $script:passed + ' prerequisite cases passed without native tools, downloads, authentication or persistent environment changes.')
} finally {
  $env:PATH = $previousPath
  $env:LOCALAPPDATA = $previousLocalAppData
  $env:ProgramFiles = $previousProgramFiles
  ${env:ProgramFiles(x86)} = $previousProgramFilesX86
  $env:OS = $previousOs
  $global:LASTEXITCODE = $previousExitCode
  if (Test-Path -LiteralPath $temporaryRoot) { Remove-Item -LiteralPath $temporaryRoot -Recurse -Force }
}
