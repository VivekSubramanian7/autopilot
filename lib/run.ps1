#Requires -Version 7.4
# `autopilot run` and `autopilot resume` (Task 14A). The scheduler calls `autopilot run`: it starts the headless run lead with
# the generated run prompt, logs its output (redacted), counts consecutive failures and pauses itself after three. The run lock
# stays with the run prompt (`autopilot lock acquire`), so this command does not take it.

# The permission flags of every headless Claude run. The Task 12 settings carry explicit allow rules, so dontAsk is enough:
# anything not allowed is denied, never asked. Never a bypass mode.
$ApClaudeHeadlessArgs = [string[]]@('--permission-mode', 'dontAsk')   # spike: M2

$script:ApRunFailureLimit = 3

# The only inherited variables a headless Claude gets (an allowlist): enough to find its tools, its home and the Keychain
# login, and the locale. Never a token (GH_TOKEN, HOMEBREW_GITHUB_API_TOKEN, NPM_TOKEN, cloud keys) and never the ssh agent.
$script:ApClaudeEnvAllow = '^(HOME|USER|LOGNAME|SHELL|TERM|LANG|LC_[A-Z_]+|TMPDIR|PATH)$'

# The environment of every headless claude (`autopilot run` and `autopilot map`, I4): Get-ApHostEnv without the ssh agent,
# the allowlisted names, then the auth env. Passed with -CleanEnvironment, so nothing else is inherited.
function Get-ApClaudeEnv {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param([hashtable]$AuthEnv = @{})
  $e = Get-ApHostEnv
  $e.Remove('SSH_AUTH_SOCK')
  $vars = [Environment]::GetEnvironmentVariables()
  foreach ($k in $vars.Keys) {
    if ([string]$k -cmatch $script:ApClaudeEnvAllow -and $vars[$k]) { $e[[string]$k] = [string]$vars[$k] }
  }
  foreach ($k in $AuthEnv.Keys) { $e[[string]$k] = [string]$AuthEnv[$k] }
  $e
}

# One line per invocation in Logs/runs.log: the time, then what happened, then the run log when there is one. Redacted.
function Add-ApRunsLogLine([DateTimeOffset]$At, [string]$Outcome, [string]$Log) {
  $logs = (Get-ApPaths).Logs
  [void][IO.Directory]::CreateDirectory($logs)
  $line = (@($At.ToString('yyyy-MM-ddTHH:mm:sszzz', [cultureinfo]::InvariantCulture), $Outcome, $Log) | Where-Object { $_ }) -join ' '
  [IO.File]::AppendAllText((Join-Path $logs 'runs.log'), (Protect-ApText $line) + "`n", [Text.UTF8Encoding]::new($false))
}

# True when Path is Root or lies under it, compared as real paths (through the deepest existing folder: /var and /tmp are links on macOS).
function Test-RunPathWithin([string]$Path, [string]$Root) {
  $a = (Resolve-EnfSandboxPath ([IO.Path]::GetFullPath($Path))).TrimEnd('/', '\')
  $b = (Resolve-EnfSandboxPath $Root).TrimEnd('/', '\')
  $sep = [string][IO.Path]::DirectorySeparatorChar
  $cmp = if ($sep -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  $a.Equals($b, $cmp) -or $a.StartsWith($b + $sep, $cmp)
}

# A fresh, empty folder for the run lead to start in: <data>/lead/<stamp>-<random>. Throws when it would lie in the workspace.
function New-ApRunLeadDir([string]$Workspace, [DateTimeOffset]$Stamp) {
  $root = Join-Path (Get-ApPaths).Home 'lead'
  $dir = Join-Path $root "$($Stamp.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture))-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
  if ($Workspace -and (Test-RunPathWithin $dir $Workspace)) {
    throw (New-ApError -Id 'ApConfigError' -Message "The run lead's folder $dir would lie inside the workspace $Workspace; move the workspace out of the data dir's parent folders.")
  }
  [void](New-Item -ItemType Directory -Path $dir -Force)
  [IO.Path]::GetFullPath($dir)
}

function Invoke-ApRun {
  [CmdletBinding()]
  [OutputType([int])]
  param([switch]$Force, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  $paths = Get-ApPaths
  $stamp = $Now
  try {
    $config = Read-ApCommandConfig
    $stamp = Get-SchLocalTime $config['schedule'] $Now
    $state = Read-ApState
  } catch {
    Write-Error -Message (Protect-ApText "autopilot run: $($_.Exception.Message)") -ErrorAction Continue
    Add-ApRunsLogLine $stamp 'skipped:setup-error' $null
    return 2
  }
  if ($state['paused']) {
    Write-Host 'autopilot run: paused after 3 failures; run `autopilot resume`.'
    Add-ApRunsLogLine $stamp 'skipped:paused' $null
    return 0
  }
  if (-not $Force) {
    $skip = if (Test-ApPaused -Schedule $config['schedule'] -Now $Now) { 'pause-date' }
    elseif (-not (Test-ApInWindow -Schedule $config['schedule'] -Now $Now)) { 'outside-window' }
    if ($skip) {
      Write-Host "autopilot run: skipped ($skip)."
      Add-ApRunsLogLine $stamp "skipped:$skip" $null
      return 0
    }
  }
  # Setup errors: not a failed run, so the counter stays (`autopilot doctor` reports them).
  $promptPath = Join-Path $paths.Generated 'run-prompt.md'
  if (-not (Test-Path -LiteralPath $promptPath -PathType Leaf)) {
    Write-Host 'autopilot run: no run prompt; run `autopilot apply` first.'
    Add-ApRunsLogLine $stamp 'skipped:no-run-prompt' $null
    return 1
  }
  try { $authEnv = Get-ApClaudeAuthEnv }
  catch {
    Write-Error -Message (Protect-ApText "autopilot run: $($_.Exception.Message)") -ErrorAction Continue
    Add-ApRunsLogLine $stamp 'skipped:no-auth' $null
    return 1
  }

  # C1: the run lead never starts in the workspace. Claude Code's sandbox lets the shell write its working directory, so the
  # lead starts in a fresh, empty per-run folder in the data dir (denyWrite for the sandbox), which holds no clone. The prompt
  # and briefs name every path absolutely.   # spike: M7 (the sandbox's default write area is the working directory)
  try { $leadDir = New-ApRunLeadDir -Workspace ([string]$config['workspace']) -Stamp $stamp }
  catch {
    Write-Error -Message (Protect-ApText "autopilot run: $($_.Exception.Message)") -ErrorAction Continue
    Add-ApRunsLogLine $stamp 'skipped:unsafe-cwd' $null
    return 1
  }

  $prompt = [IO.File]::ReadAllText($promptPath)
  $log = Join-Path $paths.Logs "$($stamp.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)).log"
  # The prompt is one argument element; nothing here goes through a shell. The wrapper makes claude lead its own process
  # group, so whatever it leaves running in the background is killed with the group as soon as claude exits (OnExited: a
  # leftover holding the pipes would otherwise keep the read going until the timeout and turn a success into 124).
  $command = [string[]](@(Get-ApProcessGroupWrapper) + @('claude', '-p', $prompt, '--model', [string]$config['models']['run_lead']) + $ApClaudeHeadlessArgs)
  $timeout = (ConvertFrom-ApDuration ([string]$config['run']['max_duration'])) + [TimeSpan]::FromMinutes(30)
  $started = @{ Id = 0; Reaped = $false }
  try {
    $result = Invoke-ApExternalStreaming -Name $command[0] -Arguments @($command | Select-Object -Skip 1) -WorkingDirectory $leadDir `
      -Environment (Get-ApClaudeEnv $authEnv) -CleanEnvironment -Timeout $timeout -LogPath $log -OnStarted { param($ProcessId) $started.Id = $ProcessId }.GetNewClosure() `
      -OnExited { if ($started.Id -gt 1) { Stop-ApProcessGroup -Id $started.Id; $started.Reaped = $true } }
    $code = [int]$result.ExitCode
    $timedOut = [bool]$result.TimedOut
  } catch {
    Write-Error -Message (Protect-ApText "autopilot run: cannot run claude: $($_.Exception.Message)") -ErrorAction Continue
    $code = 1
    $timedOut = $false
  } finally {
    if ($started.Id -gt 1 -and -not $started.Reaped) { Stop-ApProcessGroup -Id $started.Id }   # backstop: timeout, or an exception before OnExited
    Remove-Item -LiteralPath $leadDir -Recurse -Force -ErrorAction SilentlyContinue
  }

  $atText = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
  $saved = $null
  try {
    $saved = Update-ApState -Mutate {
      param($State)   # only the run fields (controller ruling 4)
      if ($code -eq 0) { $State['consecutiveFailures'] = 0 }
      else {
        $State['consecutiveFailures'] = [int]$State['consecutiveFailures'] + 1
        if ($State['consecutiveFailures'] -ge $script:ApRunFailureLimit -and -not $State['paused']) {
          $State['paused'] = $true
          $State['pausedAt'] = $atText
        }
      }
      $State['lastRun'] = @{ at = $atText; exitCode = $code; log = $log }
    }
  } catch {
    Write-Error -Message (Protect-ApText "autopilot run: saving the state failed: $($_.Exception.Message)") -ErrorAction Continue
  }
  Add-ApRunsLogLine $stamp $(if ($timedOut) { 'timeout' } else { "exit $code" }) $log
  if ($code -ne 0) {
    $why = if ($timedOut) { "timed out after $timeout" } else { "exited $code" }
    Write-Host "autopilot run: claude $why; see $log."
  }
  if ($saved -and $saved['paused'] -and $saved['pausedAt'] -eq $atText) {
    Write-Host "autopilot run: $($saved['consecutiveFailures']) failed runs in a row; scheduled runs are paused. Check $log, then run ``autopilot resume``."
  }
  $code
}

function Invoke-ApResume {
  [CmdletBinding()]
  [OutputType([int])]
  param()
  try { [void](Update-ApState -Mutate { param($State) $State['paused'] = $false; $State['consecutiveFailures'] = 0 }) }
  catch {
    Write-Error -Message (Protect-ApText "autopilot resume: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  Write-Host 'autopilot: resumed.'
  0
}
