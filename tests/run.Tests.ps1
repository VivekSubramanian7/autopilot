BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:OldHome = $env:AUTOPILOT_HOME

  # A data dir with a config (UTC schedule, 08:00-20:00) and a run prompt; the state lives in memory ($script:store).
  function script:New-RunWorld([string]$ScheduleExtra = '', [switch]$NoPrompt, [switch]$RealProcess) {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:AUTOPILOT_HOME = Join-Path $root 'home'
    $script:ws = Join-Path $root 'ws'
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, $script:ws | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nrepos:`n  - name: o/r`nschedule:`n  timezone: UTC`n$ScheduleExtra"
    $script:prompt = "Run lead prompt.`nLine two with `"quotes`" and `$(dollar) & ; | chars.`n"
    if (-not $NoPrompt) {
      New-Item -ItemType Directory -Path (Get-ApPaths).Generated | Out-Null
      [IO.File]::WriteAllText((Join-Path (Get-ApPaths).Generated 'run-prompt.md'), $script:prompt)
    }
    $script:store = Get-ApDefaultState
    $script:code = 0
    $script:timedOut = $false
    Mock Read-ApState -ModuleName Autopilot -MockWith { $c = @{}; foreach ($k in $script:store.Keys) { $c[$k] = $script:store[$k] }; $c }
    Mock Save-ApState -ModuleName Autopilot -MockWith { $script:store = $State }
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot -MockWith { @{} }
    if ($RealProcess) { return }
    Mock Get-ApProcessGroupWrapper -ModuleName Autopilot -MockWith { [string[]]@('/wrap', '--') }
    Mock Stop-ApProcessGroup -ModuleName Autopilot -MockWith { }
    Mock Invoke-ApExternalStreaming -ModuleName Autopilot -MockWith {
      if ($OnStarted) { & $OnStarted 4242 }
      if ($OnExited -and -not $script:timedOut) { & $OnExited }
      @{ ExitCode = $script:code; TimedOut = $script:timedOut }
    }
  }
  $script:InWindow = [DateTimeOffset]::new(2026, 12, 7, 10, 0, 0, [TimeSpan]::Zero)    # Monday 10:00 UTC
  $script:Outside = [DateTimeOffset]::new(2026, 12, 7, 22, 0, 0, [TimeSpan]::Zero)     # Monday 22:00 UTC
  function script:RunsLog { Get-Content -LiteralPath (Join-Path (Get-ApPaths).Logs 'runs.log') | Select-Object -Last 1 }
  function script:Run([DateTimeOffset]$Now = $script:InWindow, [switch]$Force) { Invoke-ApRun -Now $Now -Force:$Force 6>$null }
}
AfterAll { if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome } }

Describe '$ApClaudeHeadlessArgs' {
  It 'uses dontAsk (spike M2), never a bypass mode' {
    $ApClaudeHeadlessArgs | Should -Be @('--permission-mode', 'dontAsk')
  }
  It 'controller ruling 1: bypassPermissions and --dangerously-skip-permissions appear nowhere in lib or the templates' {
    $hits = Get-ChildItem "$PSScriptRoot/../lib", "$PSScriptRoot/../templates" -Recurse -File -ErrorAction SilentlyContinue |
      Select-String -Pattern 'bypassPermissions', 'dangerously-skip-permissions' -SimpleMatch
    $hits | Should -BeNullOrEmpty
  }
}

Describe 'Invoke-ApRun' {
  BeforeEach { New-RunWorld }

  It 'state.paused: no claude call, exit 0, runs.log says skipped:paused' {
    $script:store['paused'] = $true
    $out = Invoke-ApRun -Now $script:InWindow 6>&1
    $out[-1] | Should -Be 0
    ($out | Out-String) | Should -Match 'paused after 3 failures; run `autopilot resume`'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    (RunsLog) | Should -Match '^\S+ skipped:paused$'
  }
  It 'state.paused wins over -Force' {
    $script:store['paused'] = $true
    Run -Force | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'a pause date: no call, skipped:pause-date' {
    New-RunWorld "  pause: ['2026-12-07']"
    Run | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    (RunsLog) | Should -Match ' skipped:pause-date$'
  }
  It 'outside the window: no call, skipped:outside-window' {
    Run $script:Outside | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    (RunsLog) | Should -Match ' skipped:outside-window$'
  }
  It '-Force outside the window and on a pause date: one call' {
    New-RunWorld "  pause: ['2026-12-07']"
    Run $script:Outside -Force | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly
  }
  It 'a missing run prompt: exit 1, "run `autopilot apply` first", no call, no failure counted' {
    New-RunWorld -NoPrompt
    $out = Invoke-ApRun -Now $script:InWindow 6>&1
    $out[-1] | Should -Be 1
    ($out | Out-String) | Should -Match 'run `autopilot apply` first'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    $script:store['consecutiveFailures'] | Should -Be 0
    (RunsLog) | Should -Match ' skipped:no-run-prompt$'
  }
  It 'the happy path: claude under the process-group wrapper, the exact arguments, a per-run folder, 4h30m, a timestamped log' {
    Run | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $expected = [string[]](@('--', 'claude', '-p', $script:prompt, '--model', 'haiku') + $ApClaudeHeadlessArgs)
      $Name -eq '/wrap' -and
      ($Arguments -join "`0") -ceq ($expected -join "`0") -and $Arguments.Count -eq $expected.Count -and
      $WorkingDirectory -like (Join-Path (Get-ApPaths).Home 'lead/20261207-100000-*') -and
      $Timeout -eq [timespan]::FromMinutes(270) -and
      $LogPath -eq (Join-Path (Get-ApPaths).Logs '20261207-100000.log')
    }
    (RunsLog) | Should -BeExactly "2026-12-07T10:00:00+00:00 exit 0 $(Join-Path (Get-ApPaths).Logs '20261207-100000.log')"
    $script:store['lastRun'].exitCode | Should -Be 0
    $script:store['lastRun'].log | Should -Be (Join-Path (Get-ApPaths).Logs '20261207-100000.log')
  }
  It 'C1: the run lead starts in a fresh per-run folder in the data dir, never the workspace or under it' {
    $script:seenCwd = $null
    Mock Invoke-ApExternalStreaming -ModuleName Autopilot -MockWith {
      $script:seenCwd = @{ Path = $WorkingDirectory; Existed = (Test-Path -LiteralPath $WorkingDirectory -PathType Container) }
      @{ ExitCode = 0; TimedOut = $false }
    }
    Run | Should -Be 0
    $cwd = [IO.Path]::GetFullPath($script:seenCwd.Path).TrimEnd('/')
    $ws = [IO.Path]::GetFullPath($script:ws).TrimEnd('/')
    $cwd | Should -Not -Be $ws
    $cwd.StartsWith("$ws/", [StringComparison]::Ordinal) | Should -BeFalse
    $cwd.StartsWith("$([IO.Path]::GetFullPath((Get-ApPaths).Home).TrimEnd('/'))/", [StringComparison]::Ordinal) | Should -BeTrue
    $script:seenCwd.Existed | Should -BeTrue
    @(Get-ChildItem -LiteralPath $cwd -Force -ErrorAction SilentlyContinue).Count | Should -Be 0
  }
  It 'C1: refuses to start the run lead when the data dir lies inside the workspace (no failure counted)' {
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $(Split-Path -Parent $env:AUTOPILOT_HOME)`nrepos:`n  - name: o/r`nschedule:`n  timezone: UTC`n"
    Run | Should -Be 1
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    $script:store['consecutiveFailures'] | Should -Be 0
    (RunsLog) | Should -Match ' skipped:unsafe-cwd$'
  }
  It 'passes the prompt as one argument element (ruling 5)' {
    Run | Out-Null
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { @($Arguments | Where-Object { $_ -ceq $script:prompt }).Count -eq 1 }
  }
  It 'passes Get-ApClaudeAuthEnv as the environment' {
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot -MockWith { @{ AP_TEST = 'x' } }
    Run | Out-Null
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Environment.AP_TEST -eq 'x' }
  }
  It 'I4: claude gets only the allowlisted environment plus the auth env; GH_TOKEN, AWS keys and the ssh agent never reach it' {
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot -MockWith { @{ CLAUDE_CODE_OAUTH_TOKEN = 'oauth-x' } }
    $saved = @{}
    foreach ($k in 'GH_TOKEN', 'AWS_SECRET_ACCESS_KEY', 'SSH_AUTH_SOCK', 'HOMEBREW_GITHUB_API_TOKEN') { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, "leak-$k") }
    try { Run | Out-Null }
    finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $CleanEnvironment -and $Environment['CLAUDE_CODE_OAUTH_TOKEN'] -eq 'oauth-x' -and $Environment['PATH'] -and $Environment['HOME'] -and
        -not @($Environment.Keys | Where-Object { $_ -in 'GH_TOKEN', 'AWS_SECRET_ACCESS_KEY', 'SSH_AUTH_SOCK', 'HOMEBREW_GITHUB_API_TOKEN' }).Count -and
        -not @($Environment.Values | Where-Object { [string]$_ -like 'leak-*' }).Count
    }
  }
  It 'controller ruling 2: kills the process group led by the started pid when the run ends' {
    Run | Out-Null
    Should -Invoke Stop-ApProcessGroup -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Id -eq 4242 }
  }
  It 'controller ruling 2: kills the process group after a timeout too' {
    $script:code = 124; $script:timedOut = $true
    Run | Should -Be 124
    Should -Invoke Stop-ApProcessGroup -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Id -eq 4242 }
    (RunsLog) | Should -Match ' timeout \S+20261207-100000\.log$'
  }
  It 'exit 0 after two failures resets consecutiveFailures to 0' {
    $script:store['consecutiveFailures'] = 2
    Run | Should -Be 0
    $script:store['consecutiveFailures'] | Should -Be 0
    $script:store['paused'] | Should -BeFalse
  }
  It 'returns Claude''s non-zero exit code and counts it' {
    $script:code = 3
    Run | Should -Be 3
    $script:store['consecutiveFailures'] | Should -Be 1
    (RunsLog) | Should -Match ' exit 3 '
  }
  It 'Review Focus 10: three failures in a row pause; a skip in between keeps the count; a timeout counts; a fourth run makes no call' {
    $script:code = 1
    Run | Should -Be 1
    $script:store['consecutiveFailures'] | Should -Be 1
    Run $script:Outside | Should -Be 0                  # skipped: the counter stays
    $script:store['consecutiveFailures'] | Should -Be 1
    $script:code = 124; $script:timedOut = $true      # a timeout is a failure
    Run | Should -Be 124
    $script:store['consecutiveFailures'] | Should -Be 2
    $script:store['paused'] | Should -BeFalse
    $script:code = 1; $script:timedOut = $false
    $out = Invoke-ApRun -Now $script:InWindow 6>&1
    $out[-1] | Should -Be 1
    ($out | Out-String) | Should -Match '3 failed runs in a row'
    $script:store['consecutiveFailures'] | Should -Be 3
    $script:store['paused'] | Should -BeTrue
    $script:store['pausedAt'] | Should -Be '2026-12-07T10:00:00Z'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 3 -Exactly
    Run | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 3 -Exactly
    (RunsLog) | Should -Match ' skipped:paused$'
  }
  It 'controller ruling 4: the run touches only paused, pausedAt, consecutiveFailures and lastRun' {
    $script:store['logIssues'] = @{ 'o/r' = 7 }
    $script:store['useCurrentAccount'] = $true
    $before = @{}; foreach ($k in $script:store.Keys) { $before[$k] = ConvertTo-Json $script:store[$k] -Depth 10 -Compress }
    $script:code = 1
    Run | Out-Null
    $run = 'paused', 'pausedAt', 'consecutiveFailures', 'lastRun'
    @($script:store.Keys | Where-Object { $_ -notin $run }) | Sort-Object | Should -Be (@($before.Keys | Where-Object { $_ -notin $run }) | Sort-Object)
    foreach ($k in $before.Keys | Where-Object { $_ -notin $run }) { ConvertTo-Json $script:store[$k] -Depth 10 -Compress | Should -Be $before[$k] -Because $k }
    $script:store['consecutiveFailures'] | Should -Be 1
  }
  It 'a skip writes no state' {
    Run $script:Outside | Out-Null
    Should -Invoke Save-ApState -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'a missing Claude token: exit 1, no call, no failure counted' {
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot -MockWith { throw (New-ApError -Id 'ApAuthError' -Message 'no Claude token in the Keychain; run `autopilot setup` (step 5)') }
    $r = Invoke-ApRun -Now $script:InWindow 2>&1 6>$null
    $r[-1] | Should -Be 1
    ($r | Out-String) | Should -Match 'no Claude token'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    $script:store['consecutiveFailures'] | Should -Be 0
    (RunsLog) | Should -Match ' skipped:no-auth$'
  }
}

Describe 'Invoke-ApRun with a real process' -Skip:($IsWindows) {
  BeforeEach { New-RunWorld -RealProcess }

  It 'the auth value never reaches the log (pre-flight F51)' {
    $bin = Join-Path $TestDrive "bin-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $bin | Out-Null
    $fake = Join-Path $bin 'claude'
    Set-Content -LiteralPath $fake -Value "#!/bin/sh`necho `"token=`$CLAUDE_CODE_OAUTH_TOKEN`"`nexit 0`n"
    & chmod +x $fake
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot -MockWith { @{ CLAUDE_CODE_OAUTH_TOKEN = 'sk-ant-oat01-abcdefghijklmnopqrstuvwxyz' } }
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    try { $code = Invoke-ApRun -Now $script:InWindow 6>$null }
    finally { $env:PATH = $oldPath }
    $code | Should -Be 0
    $text = Get-Content -LiteralPath (Join-Path (Get-ApPaths).Logs '20261207-100000.log') -Raw
    $text | Should -Match 'token=\[REDACTED\]'
    $text | Should -Not -Match 'sk-ant-'
    Test-ApContainsSecret $text | Should -BeFalse
    (Get-Content -LiteralPath (Join-Path (Get-ApPaths).Logs 'runs.log') -Raw) | Should -Not -Match 'sk-ant-'
  }
}

Describe 'Invoke-ApResume' {
  BeforeEach { New-RunWorld }

  It 'clears paused and consecutiveFailures, prints resumed, exit 0' {
    $script:store['paused'] = $true; $script:store['consecutiveFailures'] = 3; $script:store['pausedAt'] = '2026-12-07T10:00:00Z'
    $script:store['logIssues'] = @{ 'o/r' = 7 }
    $out = Invoke-ApResume 6>&1
    $out[-1] | Should -Be 0
    ($out | Out-String) | Should -Match 'resumed'
    $script:store['paused'] | Should -BeFalse
    $script:store['consecutiveFailures'] | Should -Be 0
    $script:store['logIssues']['o/r'] | Should -Be 7
  }
  It 'lets the next run start Claude again' {
    $script:store['paused'] = $true; $script:store['consecutiveFailures'] = 3
    Invoke-ApResume 6>$null | Out-Null
    Run | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly
  }
}

Describe 'autopilot run and resume on the CLI' {
  BeforeEach { New-RunWorld; Mock Invoke-ApRun -ModuleName Autopilot -MockWith { 7 }; Mock Invoke-ApResume -ModuleName Autopilot -MockWith { 0 } }

  It 'run calls Invoke-ApRun without -Force' {
    Invoke-ApCli -Command run -Arguments @() | Should -Be 7
    Should -Invoke Invoke-ApRun -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { -not $Force }
  }
  It 'run --force calls Invoke-ApRun -Force' {
    Invoke-ApCli -Command run -Arguments @('--force') | Should -Be 7
    Should -Invoke Invoke-ApRun -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Force }
  }
  It 'run with another argument: usage, exit 1' {
    $r = Invoke-ApCli -Command run -Arguments @('--dry-run') 2>&1
    $r[-1] | Should -Be 1
    ($r | Out-String) | Should -Match 'usage: autopilot run \[--force\]'
    Should -Invoke Invoke-ApRun -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'resume calls Invoke-ApResume; an argument is a usage error' {
    Invoke-ApCli -Command resume -Arguments @() | Should -Be 0
    $r = Invoke-ApCli -Command resume -Arguments @('x') 2>&1
    $r[-1] | Should -Be 1
    Should -Invoke Invoke-ApResume -ModuleName Autopilot -Times 1 -Exactly
  }
}

Describe 'Get-ApClaudeAuthEnv' -Skip:(-not $IsMacOS) {
  It 'is empty when the setup token is not used (the Keychain login is used as is)' {
    Mock Get-ApPlatformDefaults -ModuleName Autopilot -MockWith { @{ UseSetupToken = $false } }
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { throw 'security must not run' }
    (Get-ApClaudeAuthEnv).Count | Should -Be 0
  }
  It 'reads the token from the Keychain item dev.autopilot.claude-token when the setup token is used' {
    Mock Get-ApPlatformDefaults -ModuleName Autopilot -MockWith { @{ UseSetupToken = $true } }
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 0; StdOut = "sk-ant-oat01-abcdefghijklmnopqrstuvwxyz`n"; StdErr = '' } }
    $e = Get-ApClaudeAuthEnv
    $e.CLAUDE_CODE_OAUTH_TOKEN | Should -BeExactly 'sk-ant-oat01-abcdefghijklmnopqrstuvwxyz'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'security' -and ($Arguments -join ' ') -ceq "find-generic-password -a $([Environment]::UserName) -s dev.autopilot.claude-token -w"
    }
  }
  It 'throws ApAuthError when the item is missing (security exit 44), without the output in the message' {
    Mock Get-ApPlatformDefaults -ModuleName Autopilot -MockWith { @{ UseSetupToken = $true } }
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 44; StdOut = ''; StdErr = 'security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.' } }
    { Get-ApClaudeAuthEnv } | Should -Throw -ErrorId 'ApAuthError' -ExpectedMessage ([WildcardPattern]::Escape('no Claude token in the Keychain; run `autopilot setup` (step 5)'))
  }
}

Describe 'process group adapter' -Skip:(-not $IsMacOS) {
  It 'the wrapper makes the command lead its own process group (spike M1)' {
    Get-ApProcessGroupWrapper | Should -Be @('/usr/bin/perl', '-e', 'setpgrp(0,0) or die "setpgrp: $!"; exec { $ARGV[0] } @ARGV or die "exec: $!"', '--')
  }
  It 'Stop-ApProcessGroup sends TERM to the group, then KILL if it is still there after the wait' {
    $script:alive = $true
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      if ($Arguments[0] -eq '-0') { return [pscustomobject]@{ ExitCode = $(if ($script:alive) { 0 } else { 1 }); StdOut = ''; StdErr = '' } }
      [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    }
    Stop-ApProcessGroup -Id 4242 -Grace ([timespan]::FromMilliseconds(300))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq '/bin/kill' -and ($Arguments -join ' ') -ceq '-s TERM -- -4242' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq '/bin/kill' -and ($Arguments -join ' ') -ceq '-s KILL -- -4242' }
  }
  It 'Stop-ApProcessGroup skips KILL once the group is gone, and ignores "No such process"' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'kill: -4242: No such process' } }
    { Stop-ApProcessGroup -Id 4242 -Grace ([timespan]::FromMilliseconds(300)) } | Should -Not -Throw
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq '-s KILL -- -4242' }
  }
  It 'fix round 1: a leftover holding the pipes is reaped when claude exits, so success stays exit 0 (real processes)' {
    $log = Join-Path $TestDrive "pg-$([guid]::NewGuid().ToString('N')).log"
    $script:pg = @{ Id = 0 }
    $cmd = @(Get-ApProcessGroupWrapper) + @('sh', '-c', 'sleep 30 & echo $!; echo hi')   # the sleep inherits stdout
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ApExternalStreaming -Name $cmd[0] -Arguments @($cmd | Select-Object -Skip 1) -Timeout ([timespan]::FromSeconds(20)) -LogPath $log `
      -OnStarted { param($ProcessId) $script:pg.Id = $ProcessId } -OnExited { Stop-ApProcessGroup -Id $script:pg.Id } 6>$null
    $sw.Elapsed.TotalSeconds | Should -BeLessThan 10
    $r.ExitCode | Should -Be 0
    $r.TimedOut | Should -BeFalse
    $lines = @(Get-Content -LiteralPath $log)
    $lines | Should -Contain 'hi'
    $sleepPid = [int]$lines[0]
    $gone = $false
    foreach ($i in 1..30) { & /bin/kill -0 $sleepPid 2>$null; if ($LASTEXITCODE -ne 0) { $gone = $true; break }; Start-Sleep -Milliseconds 100 }
    $gone | Should -BeTrue
  }
  It 'the wrapper fails loudly when the command does not exist' {
    $cmd = @(Get-ApProcessGroupWrapper) + @('/nonexistent/claude-xyz', 'x')
    $r = Invoke-ApExternal -Name $cmd[0] -Arguments @($cmd | Select-Object -Skip 1)
    $r.ExitCode | Should -Not -Be 0
    $r.StdErr | Should -Match 'exec: No such file or directory'
  }
  It 'reaps a background process the child left behind (real processes)' {
    $log = Join-Path $TestDrive "pg-$([guid]::NewGuid().ToString('N')).log"
    $script:started = $null
    $cmd = @(Get-ApProcessGroupWrapper) + @('sh', '-c', 'sleep 30 >/dev/null 2>&1 & echo $!')
    $r = Invoke-ApExternalStreaming -Name $cmd[0] -Arguments @($cmd | Select-Object -Skip 1) -Timeout ([timespan]::FromSeconds(10)) -LogPath $log `
      -OnStarted { param($ProcessId) $script:started = $ProcessId } 6>$null
    $r.ExitCode | Should -Be 0
    $script:started | Should -BeGreaterThan 0
    $sleepPid = [int](Get-Content -LiteralPath $log | Select-Object -First 1)
    & /bin/kill -0 $sleepPid 2>$null
    $LASTEXITCODE | Should -Be 0 -Because 'the background sleep outlives its parent until the group is killed'
    Stop-ApProcessGroup -Id $script:started
    $gone = $false
    foreach ($i in 1..30) { & /bin/kill -0 $sleepPid 2>$null; if ($LASTEXITCODE -ne 0) { $gone = $true; break }; Start-Sleep -Milliseconds 100 }
    $gone | Should -BeTrue
  }
}
