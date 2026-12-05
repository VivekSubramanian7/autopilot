#Requires -Version 7.4
# Set from the spike (pre-flight F6, F7, F43, F46). Every boolean defaults to $false until it has run.
$ApAgentShellSupported = $true    # spike: M7 (controller ruling: on by default; failIfUnavailable makes it fail closed)
$ApUseSetupToken       = $false   # M1
$ApDenyRulesHonoured   = $false   # M5
$ApModelPinning        = $false   # M3
# The login Keychain item that holds the Claude token of the setup-token fallback (spike M1).
$ApClaudeTokenService  = 'dev.autopilot.claude-token'

# I3: the user's home folder from the user database (dscl NFSHomeDirectory of the effective user, whose name .NET reads with
# getpwuid), never from HOME: a caller's HOME would move the data dir, the Claude settings and the sandbox paths. Read once.
$script:ApMacUserHome = $null
function Get-MacUserHome {
  if (-not $script:ApMacUserHome) {
    $user = [Environment]::UserName
    $line = [string](& /usr/bin/dscl . -read "/Users/$user" NFSHomeDirectory 2>$null | Select-Object -First 1)
    $h = ($line -replace '^NFSHomeDirectory:\s*', '').Trim()
    if (-not $h -or -not [IO.Path]::IsPathRooted($h)) {
      throw (New-ApError -Id 'ApConfigError' -Message "Cannot read the home folder of $user from the user database (dscl).")
    }
    $script:ApMacUserHome = $h
  }
  $script:ApMacUserHome
}

function Get-ApPlatformPaths {
  [CmdletBinding()]
  param()
  $h = Get-MacUserHome
  @{
    UserHome           = $h
    DataDir            = Join-Path $h '.autopilot'
    ToolkitDir         = '/usr/local/lib/autopilot'
    LauncherPath       = '/usr/local/bin/autopilot'
    DefaultWorkspace   = Join-Path $h 'agent/repos'
    TempDir            = [IO.Path]::GetTempPath()
    ClaudeSettingsPath = Join-Path $h '.claude/settings.json'
    # Credential stores the agent must never read (Task 12 ruling 3 item 10).
    SecretReadDenyPaths = @('~/.config/gh', '~/.claude*', '~/.ssh', '~/Library/Keychains', '~/.netrc', '~/.git-credentials', '~/.npmrc',
      '~/.pypirc', '~/.docker', '~/.aws', '~/.gnupg', '~/.config/gcloud')
    # Home paths the agent must never write (ruling 3 item 9): git and gh settings (host git and gh read them), Claude Code's
    # own settings (its permissions and sandbox), the shell start-up files and the LaunchAgents folder (code that runs later,
    # outside the sandbox).
    SandboxDenyWritePaths = @('~/.gitconfig', '~/.config/git/**', '~/.config/gh/**', '~/.claude/**', '~/.claude.json',
      '~/.zshenv', '~/.zprofile', '~/.zshrc', '~/.zlogin', '~/.bash_profile', '~/.bashrc', '~/.profile', '~/Library/LaunchAgents/**',
      # M3: the autopilot launcher and Claude's native install; an agent that rewrote either would run as the owner next time.
      '~/.local/bin/**', '~/.local/share/claude/**')
  }
}

function Get-ApPlatformDefaults {
  [CmdletBinding()]
  param()
  @{
    AgentShell             = $true
    AgentShellSupported    = $ApAgentShellSupported
    AgentShellTool         = '/usr/bin/sandbox-exec'
    UseSetupToken          = $ApUseSetupToken
    DenyRulesHonoured      = $ApDenyRulesHonoured
    ModelPinning           = $ApModelPinning
    HelpDoc                = 'README.md#troubleshooting-macos'
    DenyCommands           = @('docker', 'colima', 'limactl', 'launchctl', 'sudo')
    ExtraSandboxDenyPaths  = @('~/.colima/**')
    RequiredTools          = @('git', 'gh', 'claude', 'pwsh', 'docker', 'colima', 'rg')
    # Anthropic's native installer for Claude Code, run interactively in the user phase (pre-flight F42).
    ClaudeInstaller        = @{ Name = '/bin/zsh'; Arguments = @('-c', 'curl -fsSL https://claude.ai/install.sh | bash') }
    # Stores the setup-token fallback's token. `-w` is last and has no value, so `security` itself prompts for the token.
    ClaudeTokenStore       = @{ Name = 'security'; Arguments = @('add-generic-password', '-U', '-a', [Environment]::UserName, '-s', $ApClaudeTokenService, '-w') }
  }
}

function Get-ApDockerContext {
  [CmdletBinding()]
  param()
  $socket = Join-Path (Get-MacUserHome) '.colima/default/docker.sock'
  @{ Name = 'colima'; Socket = $socket; Env = @{ DOCKER_HOST = "unix://$socket" } }
}

# ---- launchd schedule adapter (Task 13M) ----

$ApRunLabel = 'dev.autopilot.run'
# launchd gives jobs a minimal PATH. Homebrew lives in /opt/homebrew/bin on Apple silicon; Claude Code's native installer uses ~/.local/bin.
$ApMacJobPath = '/usr/local/bin:/opt/homebrew/bin:{home}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin'

# $HOME is read-only inside pwsh, so tests steer paths through the HOME variable of the environment.
function Get-MacHomeDir {
  if ($env:HOME) { $env:HOME } else { [string]$HOME }
}

function Get-ApLaunchAgentsDir { Join-Path (Get-MacUserHome) 'Library/LaunchAgents' }

function Write-MacPlistString($W, [string]$Value) { $W.WriteElementString('string', $Value) }

# Keys and values go through XmlWriter, which escapes them. Layout is fixed so the same input gives the same text.
function ConvertTo-ApLaunchdPlist {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][string]$Label,
    [Parameter(Mandatory)][string[]]$ProgramArguments,
    [array]$Slots = @(),
    [Parameter(Mandatory)][string]$StdOut,
    [Parameter(Mandatory)][string]$StdErr,
    [Parameter(Mandatory)][hashtable]$Environment,
    [switch]$RunAtLoad,
    [switch]$KeepAlive
  )
  $stream = [IO.MemoryStream]::new()
  $settings = [Xml.XmlWriterSettings]@{
    Indent = $true; IndentChars = "`t"; NewLineChars = "`n"; NewLineHandling = [Xml.NewLineHandling]::Replace
    OmitXmlDeclaration = $true   # written by hand below: XmlWriter spells the encoding lower case
    Encoding = [Text.UTF8Encoding]::new($false)
  }
  $w = [Xml.XmlWriter]::Create($stream, $settings)
  $w.WriteDocType('plist', '-//Apple//DTD PLIST 1.0//EN', 'http://www.apple.com/DTDs/PropertyList-1.0.dtd', [NullString]::Value)
  $w.WriteStartElement('plist'); $w.WriteAttributeString('version', '1.0')
  $w.WriteStartElement('dict')
  $w.WriteElementString('key', 'Label'); Write-MacPlistString $w $Label
  $w.WriteElementString('key', 'ProgramArguments')
  $w.WriteStartElement('array'); foreach ($a in $ProgramArguments) { Write-MacPlistString $w $a }; $w.WriteEndElement()
  $w.WriteElementString('key', 'EnvironmentVariables')
  $w.WriteStartElement('dict')
  foreach ($k in ($Environment.Keys | Sort-Object { [string]$_ })) {
    $w.WriteElementString('key', [string]$k); Write-MacPlistString $w ([string]$Environment[$k])
  }
  $w.WriteEndElement()
  $slotList = @($Slots | Where-Object { $null -ne $_ })
  if ($slotList.Count -gt 0) {
    $w.WriteElementString('key', 'StartCalendarInterval')
    $w.WriteStartElement('array')
    foreach ($s in $slotList) {
      $w.WriteStartElement('dict')
      foreach ($pair in @(@('Weekday', $s.Weekday), @('Hour', $s.Hour), @('Minute', $s.Minute))) {
        if ($null -eq $pair[1]) { continue }
        $w.WriteElementString('key', $pair[0]); $w.WriteElementString('integer', ([int]$pair[1]).ToString([cultureinfo]::InvariantCulture))
      }
      $w.WriteEndElement()
    }
    $w.WriteEndElement()
  }
  $w.WriteElementString('key', 'RunAtLoad'); $w.WriteElementString($(if ($RunAtLoad) { 'true' } else { 'false' }), '')
  if ($KeepAlive) { $w.WriteElementString('key', 'KeepAlive'); $w.WriteElementString('true', '') }
  $w.WriteElementString('key', 'StandardOutPath'); Write-MacPlistString $w $StdOut
  $w.WriteElementString('key', 'StandardErrorPath'); Write-MacPlistString $w $StdErr
  $w.WriteEndElement(); $w.WriteEndElement()
  $w.Flush(); $w.Dispose()
  $body = [Text.UTF8Encoding]::new($false).GetString($stream.ToArray())
  "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`n$body`n"
}

function Get-ApRunPlistText {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  $logs = (Get-ApPaths).Logs
  $slots = Get-ApScheduleSlots $Config['schedule']   # one array object (the function returns `, @(...)`)
  ConvertTo-ApLaunchdPlist -Label $ApRunLabel -ProgramArguments @((Get-ApPlatformPaths).LauncherPath, 'run') -Slots @($slots) `
    -StdOut ([IO.Path]::GetFullPath((Join-Path $logs 'launchd.out'))) -StdErr ([IO.Path]::GetFullPath((Join-Path $logs 'launchd.err'))) `
    -Environment @{ PATH = $ApMacJobPath.Replace('{home}', (Get-MacHomeDir)) }
}

function Get-MacUid {
  $r = Invoke-ApExternal -Name 'id' -Arguments @('-u')
  if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message "id -u exited $($r.ExitCode): $($r.StdErr.Trim())") }
  $r.StdOut.Trim()
}

function Invoke-MacLaunchctl([string[]]$Arguments) {
  Invoke-ApExternal -Name 'launchctl' -Arguments $Arguments
}

# launchctl print succeeds only while the job is loaded.
function Get-MacLaunchctlPrint([string]$Label) {
  Invoke-MacLaunchctl @('print', "gui/$(Get-MacUid)/$Label")
}

# bootout is asynchronous: run it (exit code ignored), then wait until `launchctl print` fails. Throws if the job is still loaded after 10 s.
function Invoke-MacBootout([string]$Target) {
  [void](Invoke-MacLaunchctl @('bootout', $Target))
  for ($i = 0; $i -lt 20; $i++) {
    if ((Invoke-MacLaunchctl @('print', $Target)).ExitCode -ne 0) { return }
    Start-Sleep -Milliseconds 500
  }
  throw (New-ApError -Id 'ApExternalError' -Message "launchctl bootout $Target did not finish within 10 seconds.")
}

function Invoke-ApLaunchdReload {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$PlistPath)
  $uid = Get-MacUid
  $target = "gui/$uid/$Label"
  if ((Invoke-MacLaunchctl @('print', $target)).ExitCode -eq 0) { Invoke-MacBootout $target }
  $r = Invoke-MacLaunchctl @('bootstrap', "gui/$uid", $PlistPath)
  if ($r.ExitCode -eq 5) { Start-Sleep -Seconds 1; $r = Invoke-MacLaunchctl @('bootstrap', "gui/$uid", $PlistPath) }   # I/O error right after bootout
  if ($r.ExitCode -ne 0) {
    throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "launchctl bootstrap gui/$uid $PlistPath exited $($r.ExitCode): $($r.StdErr.Trim())"))
  }
}

function Get-MacRunPlistPath { Join-Path (Get-ApLaunchAgentsDir) "$ApRunLabel.plist" }

function Get-ApScheduleState {
  [CmdletBinding()]
  param()
  $path = Get-MacRunPlistPath
  $exists = Test-Path -LiteralPath $path -PathType Leaf
  @{
    Registered = $exists
    PlistPath  = $path
    PlistText  = $(if ($exists) { [IO.File]::ReadAllText($path) } else { $null })
    Loaded     = ((Get-MacLaunchctlPrint $ApRunLabel).ExitCode -eq 0)
  }
}

function Get-MacLineDiff([string]$Old, [string]$New) {
  $d = Compare-Object -ReferenceObject @($Old -split "`n") -DifferenceObject @($New -split "`n")
  (@($d | ForEach-Object { "$(if ($_.SideIndicator -eq '<=') { '-' } else { '+' }) $($_.InputObject)" })) -join "`n"
}

function Get-ApScheduleChange {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  $state = Get-ApScheduleState
  $text = Get-ApRunPlistText -Config $Config
  if ($state.Registered -and $state.PlistText -ceq $text -and $state.Loaded) { return $null }
  @{
    Area = 'schedule'; Action = $(if ($state.Registered) { 'update' } else { 'create' }); Id = $ApRunLabel
    PlistPath = $state.PlistPath; Text = $text
    Diff = $(if ($state.Registered) { Get-MacLineDiff $state.PlistText $text } else { '' })
  }
}

function Invoke-ApScheduleChange {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Change)
  $path = [IO.Path]::GetFullPath($Change.PlistPath)
  $dir = Split-Path -Parent $path
  [void](New-Item -ItemType Directory -Path $dir -Force)
  # Atomic: a temp file in the same folder, then a move over the target.
  $tmp = Join-Path $dir ".$ApRunLabel.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    [IO.File]::WriteAllBytes($tmp, [Text.UTF8Encoding]::new($false).GetBytes([string]$Change.Text))
    [IO.File]::SetUnixFileMode($tmp, [IO.UnixFileMode]'UserRead, UserWrite, GroupRead, OtherRead')   # 644
    [IO.File]::Move($tmp, $path, $true)
  }
  finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
  Invoke-ApLaunchdReload -Label $ApRunLabel -PlistPath $path
  @{ Platform = 'macos'; Id = $ApRunLabel }
}

function Remove-ApSchedule {
  [CmdletBinding()]
  param()
  $target = "gui/$(Get-MacUid)/$ApRunLabel"
  if ((Invoke-MacLaunchctl @('print', $target)).ExitCode -eq 0) { Invoke-MacBootout $target }
  $path = Get-MacRunPlistPath
  if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
}

# `launchctl print` shows "last exit code = <n>" (older macOS: "last exit status = <n>"); "(never exited)" or no line means it never ran.
# spike: M8
function Get-MacLaunchdLastExit([string]$Text) {
  $m = [regex]::Match($Text, '(?m)^\s*last exit (?:code|status)\s*=\s*(-?\d+)\s*$')
  if ($m.Success) { [int]$m.Groups[1].Value } else { $null }
}

function Get-ApSchedulerStatus {
  [CmdletBinding()]
  param([Parameter(Mandatory)]$State)
  $plist = Test-Path -LiteralPath (Get-MacRunPlistPath) -PathType Leaf
  $print = Get-MacLaunchctlPrint $ApRunLabel
  $loaded = ($print.ExitCode -eq 0)
  $paused = if ($State -is [System.Collections.IDictionary]) { $State['paused'] } else { $State.paused }
  @{
    Registered = $plist; Loaded = $loaded
    LastExitStatus = $(if ($loaded) { Get-MacLaunchdLastExit $print.StdOut } else { $null })
    Paused = [bool]$paused
  }
}

# The IANA id from the /etc/localtime link: [TimeZoneInfo]::Local.Id may be an alias (Atlantic/Jan_Mayen for Europe/Berlin).
function Get-ApLocalTimeZoneId {
  [CmdletBinding()]
  [OutputType([string])]
  param()
  $r = Invoke-ApExternal -Name 'readlink' -Arguments @('/etc/localtime')
  if ($r.ExitCode -eq 0 -and $r.StdOut -match 'zoneinfo/(.+?)\s*$') { return $Matches[1] }
  [TimeZoneInfo]::Local.Id
}

function Test-ApPlatformConfig {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  $findings = [System.Collections.Generic.List[object]]::new()
  $sched = $Config['schedule']
  $tz = if ($sched -is [System.Collections.IDictionary]) { $sched['timezone'] } else { $null }
  if (-not [string]::IsNullOrEmpty([string]$tz)) {
    $local = Get-ApLocalTimeZoneId
    $same = ([string]$tz -eq $local)
    if (-not $same) {
      $same = try { [TimeZoneInfo]::FindSystemTimeZoneById([string]$tz).HasSameRules([TimeZoneInfo]::Local) } catch { $false }
    }
    if (-not $same) {
      $findings.Add(@{ Level = 'error'; Path = 'schedule.timezone'
        Message = "launchd runs in the Mac's timezone ($local); set schedule.timezone to it or leave it empty" })
    }
  }
  $findings.ToArray()
}

# ---- headless Claude (Task 14A) ----

# The extra environment of a headless Claude process. With the setup-token fallback (spike M1) the token comes from the
# login Keychain; it is returned to the caller only, never logged or written anywhere. Without it the Keychain login is used as is.
function Get-ApClaudeAuthEnv {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  if (-not (Get-ApPlatformDefaults).UseSetupToken) { return @{} }
  # Not Invoke-ApInteractive: the token is the output, and launchd gives no terminal.
  $r = Invoke-ApExternal -Name 'security' -Arguments @('find-generic-password', '-a', [Environment]::UserName, '-s', $ApClaudeTokenService, '-w')
  $token = if ($r.ExitCode -eq 0) { ([string]$r.StdOut).Trim() } else { '' }
  if (-not $token) { throw (New-ApError -Id 'ApAuthError' -Message 'no Claude token in the Keychain; run `autopilot setup` (step 5)') }
  @{ CLAUDE_CODE_OAUTH_TOKEN = $token }
}

# The command prefix that makes the wrapped command lead a new process group (its pgid is its own pid), so
# Stop-ApProcessGroup can reap the background processes it leaves behind. perl execs the command in place: same pid, no shell.
function Get-ApProcessGroupWrapper {
  [CmdletBinding()]
  [OutputType([string[]])]
  param()
  [string[]]@('/usr/bin/perl', '-e', 'setpgrp(0,0) or die "setpgrp: $!"; exec { $ARGV[0] } @ARGV or die "exec: $!"', '--')   # spike: M1
}

# Sends TERM to process group Id, waits up to Grace for it to go, then sends KILL. A group that is already gone is fine.
function Stop-ApProcessGroup {
  [CmdletBinding()]
  param([Parameter(Mandatory)][ValidateRange(2, [int]::MaxValue)][int]$Id, [TimeSpan]$Grace = [TimeSpan]::FromSeconds(5))
  $group = "-$Id"
  $send = {
    param([string]$Signal)
    $r = Invoke-ApExternal -Name '/bin/kill' -Arguments @('-s', $Signal, '--', $group)
    if ($r.ExitCode -ne 0 -and $r.StdErr -notmatch 'No such process') {
      Write-Warning (Protect-ApText "kill -s $Signal -- ${group}: $($r.StdErr.Trim())")
    }
  }
  & $send 'TERM'
  $until = [DateTime]::UtcNow + $Grace
  do {
    if ((Invoke-ApExternal -Name '/bin/kill' -Arguments @('-0', '--', $group)).ExitCode -ne 0) { return }
    Start-Sleep -Milliseconds 100
  } while ([DateTime]::UtcNow -lt $until)
  & $send 'KILL'
}

# ---- host adapter (Task 15A): agent user, Colima, always-on, editor ----

$ApColimaLabel = 'dev.autopilot.colima'

function Test-ApAgentUser {
  [CmdletBinding()]
  param([string]$Name = 'agent')
  $exists = (Invoke-ApExternal -Name 'dscl' -Arguments @('.', '-read', "/Users/$Name")).ExitCode -eq 0
  $admin = (Invoke-ApExternal -Name 'dseditgroup' -Arguments @('-o', 'checkmember', '-m', $Name, 'admin')).ExitCode -eq 0
  $who = Invoke-ApExternal -Name 'id' -Arguments @('-un')
  @{ Exists = $exists; IsAdmin = $admin; IsCurrent = ($who.ExitCode -eq 0 -and $who.StdOut.Trim() -ceq $Name) }
}

# True when the current user has a GUI login session (setup and doctor run as the agent user).
function Test-ApLoginSession {
  [CmdletBinding()]
  [OutputType([bool])]
  param()
  (Invoke-MacLaunchctl @('print', "gui/$(Get-MacUid)")).ExitCode -eq 0
}

function Get-ApColimaPlistText {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][string]$Workspace, [string]$ColimaPath)
  if (-not $ColimaPath) {
    $r = try { Invoke-ApExternal -Name 'brew' -Arguments @('--prefix') } catch { $null }
    if (-not $r -or $r.ExitCode -ne 0 -or -not $r.StdOut.Trim()) {
      throw (New-ApError -Id 'ApExternalError' -Message 'Homebrew is not installed (brew --prefix failed); install it from https://brew.sh first.')
    }
    $ColimaPath = Join-Path $r.StdOut.Trim() 'bin/colima'
  }
  $logs = (Get-ApPaths).Logs
  # `colima start -f` stays in the foreground, so launchd keeps the job (and the VM) alive. virtiofs needs --vm-type vz.
  ConvertTo-ApLaunchdPlist -Label $ApColimaLabel `
    -ProgramArguments @($ColimaPath, 'start', '-f', '--vm-type', 'vz', '--cpu', '4', '--memory', '8', '--mount-type', 'virtiofs', '--mount', "${Workspace}:w") `
    -StdOut ([IO.Path]::GetFullPath((Join-Path $logs 'colima.out'))) -StdErr ([IO.Path]::GetFullPath((Join-Path $logs 'colima.err'))) `
    -Environment @{ PATH = $ApMacJobPath.Replace('{home}', (Get-MacHomeDir)) } -RunAtLoad -KeepAlive
}

function Test-ApDockerHost {
  [CmdletBinding()]
  param()
  # Never throws: a tool that cannot be launched (not installed) is reported in Detail.
  $autoStart = try { (Get-MacLaunchctlPrint $ApColimaLabel).ExitCode -eq 0 } catch { $false }
  $c = try { Invoke-ApExternal -Name 'colima' -Arguments @('status') } catch {
    return @{ Ok = $false; AutoStart = $autoStart; Detail = (Protect-ApText "colima not found: $($_.Exception.Message)") }
  }
  if ($c.ExitCode -ne 0) {
    return @{ Ok = $false; AutoStart = $autoStart; Detail = (Protect-ApText "colima status exited $($c.ExitCode): $("$($c.StdErr)$($c.StdOut)".Trim())") }
  }
  $d = try { Invoke-ApExternal -Name 'docker' -Arguments @('info', '--format', '{{.ServerVersion}}') -Environment (Get-ApDockerContext).Env } catch {
    return @{ Ok = $false; AutoStart = $autoStart; Detail = (Protect-ApText "docker not found: $($_.Exception.Message)") }
  }
  if ($d.ExitCode -ne 0) {
    return @{ Ok = $false; AutoStart = $autoStart; Detail = (Protect-ApText "docker info exited $($d.ExitCode): $($d.StdErr.Trim())") }
  }
  @{ Ok = $true; AutoStart = $autoStart; Detail = '' }
}

function Start-ApDockerHost {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Workspace)
  [void](New-Item -ItemType Directory -Path $Workspace -Force)   # Colima cannot mount a folder that does not exist
  $path = Join-Path (Get-ApLaunchAgentsDir) "$ApColimaLabel.plist"
  $text = Get-ApColimaPlistText -Workspace $Workspace
  $current = if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) } else { $null }
  if ($current -cne $text) { Write-ApFileAtomic -Path $path -Text $text }
  Invoke-ApLaunchdReload -Label $ApColimaLabel -PlistPath $path
  for ($i = 0; $i -lt 60; $i++) {
    if ((Test-ApDockerHost).Ok) { return }
    if ($i -lt 59) { Start-Sleep -Seconds 5 }
  }
  $status = try { $s = Invoke-ApExternal -Name 'colima' -Arguments @('status'); "$($s.StdErr)$($s.StdOut)".Trim() } catch { "colima not found: $($_.Exception.Message)" }
  throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "The Docker host did not come up within 5 minutes. colima status: $status"))
}

function Get-ApAlwaysOnStatus {
  [CmdletBinding()]
  param()
  $pm = Invoke-ApExternal -Name 'pmset' -Arguments @('-g')
  $sleepNever = ($pm.ExitCode -eq 0 -and $pm.StdOut -match '(?m)^\s*sleep\s+0\b')
  $autoRestart = ($pm.ExitCode -eq 0 -and $pm.StdOut -match '(?m)^\s*autorestart\s+1\b')
  $fus = Invoke-ApExternal -Name 'defaults' -Arguments @('read', '/Library/Preferences/.GlobalPreferences', 'MultipleSessionEnabled')
  @{
    SleepNever = $sleepNever; AutoRestart = $autoRestart
    FastUserSwitching = ($fus.ExitCode -eq 0 -and $fus.StdOut.Trim() -eq '1')
    AdminCommand = 'sudo pmset -a sleep 0 disksleep 0 autorestart 1 && sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool true'
    GuideText = @(
      'To keep the agent logged in: use fast user switching. Switch back to your own account from the menu bar (or the login window) without logging the agent user out.'
      'To come back after a restart: System Settings > Users & Groups > Automatic login, choose the agent user. This is not possible while FileVault is on.'
    ) -join "`n"
  }
}

function Invoke-ApEditFile {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path)
  if ($env:EDITOR) {
    $parts = @($env:EDITOR -split '\s+' | Where-Object { $_ })
    [void](Invoke-ApInteractive -Name $parts[0] -Arguments (@($parts | Select-Object -Skip 1) + $Path))
    return
  }
  Write-Host 'Save, then quit TextEdit (⌘Q) to continue.'
  [void](Invoke-ApExternal -Name 'open' -Arguments @('-W', '-n', '-e', $Path))
}

# ---- doctor rows (Task 18) ----

# The owner's short name of a file or folder (`stat -f %Su`).
function Get-MacFileOwner([string]$Path) {
  $r = Invoke-ApExternal -Name 'stat' -Arguments @('-f', '%Su', $Path)
  if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "stat -f %Su $Path exited $($r.ExitCode): $($r.StdErr.Trim())")) }
  ([string]$r.StdOut).Trim()
}

# The macOS rows of `autopilot doctor`, in the core row shape. Each probe is wrapped on its own, so one failing tool
# (pmset missing, say) gives one not-OK row and the others still run.
function Get-ApPlatformDoctorRows {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory)][System.Collections.IDictionary]$State
  )
  $hints = @{ $ApRunLabel = 'Run `autopilot apply`.'; $ApColimaLabel = 'Run `autopilot setup` (step 6).' }
  foreach ($label in $ApRunLabel, $ApColimaLabel) {
    Invoke-ApDoctorProbe "LaunchAgent $label is loaded" {
      New-ApDoctorRow "LaunchAgent $label is loaded" ((Get-MacLaunchctlPrint $label).ExitCode -eq 0) $hints[$label]
    }
  }
  Invoke-ApDoctorProbe 'The Mac stays on' {
    $s = Get-ApAlwaysOnStatus
    $fix = "Run as an admin: $($s.AdminCommand)"
    New-ApDoctorRow 'The Mac never sleeps' ($s.SleepNever -eq $true) $fix
    New-ApDoctorRow 'The Mac restarts after a power failure' ($s.AutoRestart -eq $true) $fix
    New-ApDoctorRow 'Fast user switching is on' ($s.FastUserSwitching -eq $true) $fix
  }
  Invoke-ApDoctorProbe 'The agent user is logged in' {
    New-ApDoctorRow 'The agent user is logged in' (Test-ApLoginSession) 'Keep `agent` logged in with fast user switching.'
  }
  $where = [ordered]@{ 'The toolkit folder' = { (Get-ApPaths).Toolkit }; 'The launcher' = { (Get-ApPlatformPaths).LauncherPath } }
  foreach ($what in $where.Keys) {
    Invoke-ApDoctorProbe "$what is owned by root" {   # the path is resolved inside the probe, so a failure costs one row
      $path = [string](& $where[$what])
      $owner = Get-MacFileOwner $path
      New-ApDoctorRow "$path is owned by root" ($owner -ceq 'root') "It is owned by '$owner'. Run install.sh again as an admin."
    }
  }
  # Review Focus 11: the agent's shell must not reach Colima's Docker socket under ~/.colima.
  Invoke-ApDoctorProbe "The agent's shell cannot reach the Docker socket" {
    $block = Get-ApAgentShellSandboxSettings -Config $Config
    $colima = Resolve-EnfSandboxPath '~/.colima/**'
    $ok = $null -ne $block -and @($block.filesystem.denyRead) -ccontains $colima -and @($block.filesystem.denyWrite) -ccontains $colima
    New-ApDoctorRow "The agent's shell cannot reach the Docker socket" $ok $(if (-not $ok) {
        "The agent's shell can reach the Docker socket. Set sandbox.agent_shell to auto or true, then run ``autopilot apply``."
      })
  }
}
