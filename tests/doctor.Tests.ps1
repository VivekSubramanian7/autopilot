BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:Now = [DateTimeOffset]::Parse('2026-12-04T12:00:00Z')

  # Plan comment helpers (as in lanes.Tests.ps1): $Stories is @{ id; touch; deps }.
  function script:Plan-Comment($Stories) {
    $y = "stories:`n"
    foreach ($s in $Stories) {
      $y += "  - id: $($s.id)`n    title: t $($s.id)`n    priority: p1`n    size: s`n    touch:`n"
      foreach ($t in $s.touch) { $y += "      - $t`n" }
      if ($s.deps) { $y += "    depends_on: [$($s.deps -join ', ')]`n" }
    }
    @{ Body = "<!-- autopilot:plan -->`n``````yaml`n$y``````"; Author = 'bot'; CreatedAt = '2026-12-01T00:05:00Z'; NoteAttrs = @{} }
  }
  function script:Snap($Issues = @(), $StoryPrs = @(), [string]$Registry = "features: []`n") {
    @{
      Repo = 'o/r'; RegistryText = $Registry; Issues = @($Issues); StoryPrs = @($StoryPrs); PullRequests = @(); MergedSince = @()
      RepoFiles = [string[]]@('src/a.ts', 'src/b.ts', 'docs/features/billing.md')
    }
  }

  # Everything doctor reads is mocked to "healthy"; each test breaks one thing. No real gh, docker, colima, launchctl or pmset.
  function script:New-DoctorWorld {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $h = Join-Path $root 'home'
    $script:ws = Join-Path $root 'ws'
    $script:toolkit = Join-Path $root 'toolkit'
    $script:agents = Join-Path $root 'agents'
    New-Item -ItemType Directory -Path $h, (Join-Path $h 'generated'), (Join-Path $h 'logs'), $script:ws, (Join-Path $script:ws 'o__r'), $script:toolkit, $script:agents | Out-Null
    $script:paths = @{
      Home = $h; Config = (Join-Path $h 'config.yaml'); State = (Join-Path $h 'state.json'); Generated = (Join-Path $h 'generated')
      Runs = (Join-Path $h 'runs'); Logs = (Join-Path $h 'logs'); Lock = (Join-Path $h 'run.lock'); Toolkit = $script:toolkit; Temp = $root
    }
    Set-Content -LiteralPath $script:paths.Config 'version: 1'
    Set-Content -LiteralPath (Join-Path $script:paths.Generated 'run-prompt.md') 'prompt'
    [IO.File]::WriteAllText((Join-Path $script:agents 'planner.md'), "planner`n")
    $script:tool = Join-Path $root 'sandbox-exec'
    Set-Content -LiteralPath $script:tool 'x'
    # The toolkit is root's in real life: read-only for the agent. Here: mode 555.
    [IO.File]::SetUnixFileMode($script:toolkit, [IO.UnixFileMode]'UserRead, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')

    $script:cfg = Get-ApDefaultConfig
    $script:cfg.workspace = $script:ws
    $script:cfg.repos = @([ordered]@{ name = 'o/r' })
    $script:state = Get-ApDefaultState
    $script:state.agentUser = 'agent'
    $script:snap = Snap
    $script:defaults = @{
      AgentShell = $true; AgentShellSupported = $true; AgentShellTool = $script:tool; DenyRulesHonoured = $true; ModelPinning = $true
      ExtraSandboxDenyPaths = @('~/.colima/**'); HelpDoc = 'README.md'
    }

    Mock Get-ApPaths -ModuleName Autopilot -MockWith { $script:paths }
    Mock Get-ApSetupSteps -ModuleName Autopilot -MockWith {
      @(
        @{ Id = 'github'; Number = 4; Title = 'GitHub'; Check = { $true }; Do = { throw 'Do must never run' } }
        @{ Id = 'apply'; Number = 9; Title = 'Apply'; Check = { $false }; Do = { throw 'Do must never run' } }
        @{ Id = 'test-offer'; Number = 10; Title = 'Test (offer)'; Check = { $false }; Do = { throw 'Do must never run' } }
      )
    }
    Mock Read-ApState -ModuleName Autopilot -MockWith { $script:state }
    Mock Read-ApConfig -ModuleName Autopilot -MockWith { $script:cfg }
    Mock Test-ApConfig -ModuleName Autopilot -MockWith { @() }
    Mock Test-ApConfigOnline -ModuleName Autopilot -MockWith { @() }
    Mock Test-ApPlatformConfig -ModuleName Autopilot -MockWith { @() }
    Mock Test-ApAgentUser -ModuleName Autopilot -MockWith { @{ Exists = $true; IsAdmin = $false; IsCurrent = $true } }
    Mock Get-ApApplyPlan -ModuleName Autopilot -MockWith { @{ Findings = @(); Changes = @(); PromptDiffs = @(); AdoptAgents = @() } }
    Mock Get-ApSchedulerStatus -ModuleName Autopilot -MockWith { @{ Registered = $true; Loaded = $true; LastExitStatus = 0; Paused = $false } }
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { $null }
    Mock Get-ApPlatformDefaults -ModuleName Autopilot -MockWith { $script:defaults }
    Mock New-ApPrompts -ModuleName Autopilot -MockWith { @{ Agents = [ordered]@{ planner = "planner`n" } } }
    Mock Get-ApplyAgentsDir -ModuleName Autopilot -MockWith { $script:agents }
    Mock Get-ApplySettingsJson -ModuleName Autopilot -MockWith { '{}' }
    Mock Resolve-EnfSandboxPath -ModuleName Autopilot -MockWith { $Path }
    Mock Get-ApAgentShellSandboxSettings -ModuleName Autopilot -MockWith {
      if ($Config['sandbox']['agent_shell'] -eq $false) { return $null }
      [ordered]@{ enabled = $true; filesystem = [ordered]@{ denyRead = @('~/.ssh', '~/.colima/**'); denyWrite = @('~/.colima/**') } }
    }
    Mock Get-ApSandboxSettingsChange -ModuleName Autopilot -MockWith { $null }
    Mock Test-ApDockerHost -ModuleName Autopilot -MockWith { @{ Ok = $true; AutoStart = $true; Detail = '' } }
    Mock Invoke-ApSandboxBuild -ModuleName Autopilot -MockWith { 'autopilot/o__r:0123456789ab' }
    Mock Invoke-GhJson -ModuleName Autopilot -MockWith { }
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith { $script:snap }
    Mock Get-WtWorktrees -ModuleName Autopilot -MockWith { }
    # macOS adapter
    Mock Get-MacLaunchctlPrint -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
    Mock Get-ApAlwaysOnStatus -ModuleName Autopilot -MockWith { @{ SleepNever = $true; AutoRestart = $true; FastUserSwitching = $true; AdminCommand = 'sudo pmset -a sleep 0' } }
    Mock Test-ApLoginSession -ModuleName Autopilot -MockWith { $true }
    Mock Get-MacFileOwner -ModuleName Autopilot -MockWith { 'root' }
    # Safety net: anything that reaches a real program fails loudly (it shows as a not-OK row).
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { throw "unexpected external call: $Name $($Arguments -join ' ')" }
    Mock Invoke-ApExternalStreaming -ModuleName Autopilot -MockWith { throw "unexpected external call: $Name" }
    # Writers doctor must never call.
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'Invoke-ApChange called' }
    Mock Invoke-ApScheduleChange -ModuleName Autopilot -MockWith { throw 'Invoke-ApScheduleChange called' }
    Mock Update-ApState -ModuleName Autopilot -MockWith { throw 'Update-ApState called' }
    Mock Save-ApState -ModuleName Autopilot -MockWith { throw 'Save-ApState called' }
    Mock Invoke-ApApply -ModuleName Autopilot -MockWith { throw 'Invoke-ApApply called' }
  }
  function script:Rows { Get-ApDoctorRows -Now $script:Now }
  function script:Row([string]$Like) { Rows | Where-Object { $_.Check -like $Like } | Select-Object -First 1 }
  function script:Bad { @(Rows | Where-Object { -not $_.Ok }) }
  function script:Doctor { $script:out = @(Invoke-ApDoctor -Now $script:Now 6>&1); $script:text = ($script:out | Select-Object -SkipLast 1 | Out-String); $script:out[-1] }
}

Describe 'autopilot doctor' {
  BeforeEach { New-DoctorWorld }
  AfterEach { [IO.File]::SetUnixFileMode($script:toolkit, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }

  It 'all OK: exit 0, every row OK, no warning' {
    $bad = Bad
    ($bad | ForEach-Object { "$($_.Check): $($_.Hint)" }) -join "`n" | Should -BeNullOrEmpty
    Doctor | Should -Be 0
    $script:text | Should -Match '✓ Setup step 4: GitHub'
    $script:text | Should -Match 'No problems found'
  }

  It 'one failed check: exit 1, the ✗ line and its indented hint are shown' {
    Mock Test-ApDockerHost -ModuleName Autopilot -MockWith { @{ Ok = $false; AutoStart = $false; Detail = 'colima status exited 1: not running.' } }
    Doctor | Should -Be 1
    $script:text | Should -Match '(?m)^✗ The Docker host runs\s*\r?\n    colima status exited 1: not running\. Run `autopilot setup` \(step 6\)\.'
  }

  It 'checks setup steps with Check only, never Do, and leaves out apply and the test offer' {
    @(Row 'Setup step*').Count | Should -Be 1
    (Row 'Setup step 4: GitHub').Ok | Should -BeTrue
  }

  It 'a failing setup step is not OK with the setup hint' {
    Mock Get-ApSetupSteps -ModuleName Autopilot -MockWith { @(@{ Id = 'claude'; Number = 5; Title = 'Claude sign-in'; Check = { Write-Host 'noise'; $false }; Do = { throw 'no' } }) }
    $r = (Row 'Setup step 5*')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'autopilot setup.*step 5'
  }

  It 'a skipped step appears' {
    $script:state.skippedSteps = @('always-on')
    $r = (Row "*'always-on' was skipped*")
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'autopilot setup'
  }

  It 'a missing registry: not OK with the map hint' {
    $script:snap = Snap -Registry $null
    $script:snap.RegistryText = $null
    $r = (Row 'o/r: knowledge map*')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Be 'Run `autopilot map o/r`.'
  }

  It 'a registry path or card that does not exist: not OK with the map hint' {
    $script:snap = Snap -Registry "features:`n  - id: billing`n    paths: [src/billing/**]`n    card: docs/features/billing.md`n"
    $r = (Row 'o/r: every knowledge map path*')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'billing path src/billing/\*\*.*autopilot map o/r'
  }

  It 'the lanes table lists a story waiting on another story' {
    $issue = @{ Number = 7; Labels = @('agent', 'agent:planned'); CreatedAt = '2026-12-01T09:00:00Z'
      Comments = @((Plan-Comment @(@{ id = 's1'; touch = @('src/a.ts') }, @{ id = 's2'; touch = @('src/b.ts'); deps = @('s1') }))) }
    $script:snap = Snap @($issue)
    $text = Get-ApDoctorText -Now $script:Now
    $text | Should -Match '(?m)^Lanes:'
    $text | Should -Match 'waiting\s+o/r #7/s2 \(deps, blocked by #7/s1\)'
    $text | Should -Match '(?m)^Models:\s*\r?\n\s+run_lead\s+haiku'
  }

  It 'is read-only: never calls Invoke-ApChange, Invoke-ApScheduleChange, Update-ApState, Save-ApState or Invoke-ApApply' {
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Area = 'schedule'; Action = 'update' } }
    Mock Get-ApApplyPlan -ModuleName Autopilot -MockWith { @{ Findings = @(); Changes = @(@{ Area = 'label' }); PromptDiffs = @(); AdoptAgents = @() } }
    Doctor | Should -Be 1
    foreach ($f in 'Invoke-ApChange', 'Invoke-ApScheduleChange', 'Update-ApState', 'Save-ApState', 'Invoke-ApApply') {
      Should -Invoke $f -ModuleName Autopilot -Times 0 -Exactly
    }
    (Row 'Everything is applied').Hint | Should -Match 'autopilot apply'
    (Row 'The schedule matches the config').Ok | Should -BeFalse
  }

  It 'state.paused: not OK, with the resume hint and the last run log' {
    $script:state.paused = $true
    $script:state.lastRun = @{ at = '2026-12-04T10:00:00Z'; exitCode = 1; log = '/logs/20261204-100000.log' }
    $r = (Row 'Scheduled runs are not paused')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'autopilot resume'
    $r.Hint | Should -Match '/logs/20261204-100000\.log'
    (Row 'The last run succeeded').Ok | Should -BeFalse
  }

  It 'the last exit status falls back to the scheduler when the state has no last run' {
    Mock Get-ApSchedulerStatus -ModuleName Autopilot -MockWith { @{ Registered = $true; Loaded = $true; LastExitStatus = 78; Paused = $false } }
    $r = (Row 'The last run succeeded')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'exited 78'
  }

  It 'a missing run prompt: not OK with the apply hint' {
    Remove-Item -LiteralPath (Join-Path $script:paths.Generated 'run-prompt.md')
    $r = (Row 'The run prompt exists')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Be 'Run `autopilot apply`.'
  }

  It 'macOS with agent_shell: false: the Docker-socket row is not OK' {
    $script:cfg.sandbox.agent_shell = $false
    $r = (Row "The agent's shell cannot reach the Docker socket")
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match "the agent's shell can reach the Docker socket"
  }

  It 'a writable toolkit folder in TestDrive: not OK, and the probe file is gone afterwards' {
    [IO.File]::SetUnixFileMode($script:toolkit, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
    $r = (Row 'The agent cannot change the toolkit')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'could change its own sandbox wrapper'
    Test-Path -LiteralPath (Join-Path $script:toolkit '.doctor-probe') | Should -BeFalse
    @(Get-ChildItem -LiteralPath $script:toolkit -Force).Count | Should -Be 0
  }

  It 'useCurrentAccount true, every other row OK: the warning row is shown and the exit code is 0' {
    $script:state.useCurrentAccount = $true
    Doctor | Should -Be 0
    $script:text | Should -Match '(?m)^! The agent runs in your own account \(useCurrentAccount\)\s*\r?\n    It can reach everything you can'
    Should -Invoke Test-ApAgentUser -ModuleName Autopilot -Times 0 -Exactly
  }

  It 'a public repo with allow_public: true, every other row OK: the warning row is shown and the exit code is 0' {
    Mock Test-ApConfigOnline -ModuleName Autopilot -MockWith { @(@{ Level = 'warning'; Path = 'repos[0]'; Message = "Repo 'o/r' is public. allow_public is on, so autopilot will work on it." }) }
    Doctor | Should -Be 0
    $script:text | Should -Match "(?m)^! repos\[0\]: Repo 'o/r' is public"
  }

  It 'agent_shell on, AgentShellTool present and no srt on PATH: the tool row is OK' {
    $old = $env:PATH
    try {
      $env:PATH = '/nonexistent'
      $script:cfg.sandbox.agent_shell = $true
      (Row 'The agent shell sandbox tool exists*').Ok | Should -BeTrue
    } finally { $env:PATH = $old }
  }

  It 'agent_shell on and the sandbox settings differ: not OK with the apply hint' {
    Mock Get-ApSandboxSettingsChange -ModuleName Autopilot -MockWith { @{ Area = 'claude-sandbox' } }
    (Row "Claude Code's sandbox settings are current").Hint | Should -Be 'Run `autopilot apply`.'
  }

  It 'a Test-ApPlatformConfig error: the config row is not OK' {
    Mock Test-ApPlatformConfig -ModuleName Autopilot -MockWith { @(@{ Level = 'error'; Path = 'schedule.timezone'; Message = 'launchd runs in the Mac''s timezone' }) }
    $r = (Row 'The config suits this computer')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'schedule.timezone'
  }

  It 'Test-ApAgentUser with IsAdmin true: not OK' {
    Mock Test-ApAgentUser -ModuleName Autopilot -MockWith { @{ Exists = $true; IsAdmin = $true; IsCurrent = $true } }
    (Row "The agent user 'agent' is not an admin").Ok | Should -BeFalse
    Doctor | Should -Be 1
  }

  It 'deny rules not honoured and no model pinning (spike pending): two ! warning rows, exit 0' {
    $script:defaults.DenyRulesHonoured = $false
    $script:defaults.ModelPinning = $false
    (Row 'Deny rules*').Level | Should -Be 'warning'
    (Row 'Deny rules*').Hint | Should -Match 'prompt-only'
    (Row 'Model pinning*').Level | Should -Be 'warning'
    (Row 'Model pinning*').Hint | Should -Match "run lead's model"
    Doctor | Should -Be 0
    $script:text | Should -Match '(?m)^! Deny rules are honoured by headless Claude'
    $script:text | Should -Match '(?m)^! Model pinning works for agents'
  }

  It 'I4: the setup-token fallback gives a ! warning row (the token is visible to the agent''s shell), exit 0' {
    $script:defaults.UseSetupToken = $true
    $r = Row 'The Claude token*'
    $r.Ok | Should -BeFalse
    $r.Level | Should -Be 'warning'
    $r.Hint | Should -Match "the Claude token is visible to the agent's shell; prefer the Keychain login"
    Doctor | Should -Be 0
  }
  It 'I4: with the Keychain login the Claude token row is OK' {
    $script:defaults.UseSetupToken = $false
    (Row 'The Claude token*').Ok | Should -BeTrue
  }
  It 'platform defaults that throw: one not-OK row, the spike rows show not OK, the rest still runs' {
    Mock Get-ApPlatformDefaults -ModuleName Autopilot -MockWith { throw 'defaults broke' }
    $rows = Rows
    @($rows | Where-Object { $_.Check -eq 'The platform defaults can be read' -and -not $_.Ok }).Count | Should -Be 1
    @($rows | Where-Object { $_.Check -like 'Deny rules*' -and -not $_.Ok }).Count | Should -Be 1
    @($rows | Where-Object { $_.Check -eq 'The Docker host runs' }).Count | Should -Be 1
  }

  It 'an invalid stale_after: the config row is not OK, the other rows are still produced, exit 1' {
    $script:cfg.stale_after = '2x'
    $r = Row 'o/r: the config can be used'
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'Invalid duration'
    @(Row 'The Docker host runs').Count | Should -Be 1
    @(Row 'The agent user is logged in').Count | Should -Be 1
    @(Row 'The config is valid').Count | Should -Be 1
    Doctor | Should -Be 1
  }

  It 'a broken models section does not stop the report' {
    $script:cfg.models = 'oops'
    (Row 'The config has a models section').Ok | Should -BeFalse
    @(Row 'The Docker host runs').Count | Should -Be 1
  }

  It 'a missing config: the config row is not OK, and the Docker, toolkit and platform rows are still there' {
    Remove-Item -LiteralPath $script:paths.Config
    (Row 'The config exists').Ok | Should -BeFalse
    (Row 'The Docker host runs').Ok | Should -BeTrue
    (Row 'The agent cannot change the toolkit').Ok | Should -BeTrue
    (Row 'Deny rules*').Ok | Should -BeTrue
    (Row 'LaunchAgent dev.autopilot.run is loaded').Ok | Should -BeTrue
    (Row 'The agent user is logged in').Ok | Should -BeTrue
    Doctor | Should -Be 1
  }

  It '-Quick (Ask Claude): no sandbox build and no gh label lists' {
    $text = Get-ApDoctorText -Now $script:Now -Quick
    $text | Should -Match 'The Docker host runs'
    Should -Invoke Invoke-ApSandboxBuild -ModuleName Autopilot -Times 0 -Exactly
    Should -Invoke Invoke-GhJson -ModuleName Autopilot -Times 0 -Exactly
    $text | Should -Not -Match 'agent:failed'
  }

  It 'a leftover .doctor-probe in the toolkit: not OK with the remove hint, and the file is kept' {
    [IO.File]::SetUnixFileMode($script:toolkit, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
    $left = Join-Path $script:toolkit '.doctor-probe'
    Set-Content -LiteralPath $left 'old'
    $r = Row 'The agent cannot change the toolkit'
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match ([regex]::Escape("Remove $left; it shows the folder was writable"))
    Get-Content -LiteralPath $left | Should -Be 'old'
  }

  It 'macOS rows: a throwing launcher path costs only the launcher row' {
    Mock Get-ApPlatformPaths -ModuleName Autopilot -MockWith { throw 'no platform paths' }
    $rows = @(Get-ApPlatformDoctorRows -Config $script:cfg -State $script:state)
    $l = @($rows | Where-Object { $_.Check -eq 'The launcher is owned by root' })[0]
    $l.Ok | Should -BeFalse
    $l.Hint | Should -Match 'no platform paths'
    @($rows | Where-Object { $_.Check -eq "$script:toolkit is owned by root" -and $_.Ok }).Count | Should -Be 1
    @($rows | Where-Object { $_.Check -eq "The agent's shell cannot reach the Docker socket" }).Count | Should -Be 1
  }

  It 'an out-of-date agent definition: not OK with the apply hint' {
    [IO.File]::WriteAllText((Join-Path $script:agents 'planner.md'), "old`n")
    (Row 'The agent definitions are current').Hint | Should -Match 'planner.*autopilot apply'
  }

  It 'no sandbox source: image none is shown as information, not a problem' {
    Mock Invoke-ApSandboxBuild -ModuleName Autopilot -MockWith { throw (New-ApError -Id 'ApNoSandbox' -Message 'no .autopilot/Dockerfile and no .devcontainer/devcontainer.json') }
    $r = (Row 'o/r: the sandbox builds')
    $r.Ok | Should -BeTrue
    $r.Hint | Should -Match 'image: none'
  }

  It 'a failing sandbox build: not OK' {
    Mock Invoke-ApSandboxBuild -ModuleName Autopilot -MockWith { throw (New-ApError -Id 'ApExternalError' -Message 'docker build exited 1') }
    (Row 'o/r: the sandbox builds').Ok | Should -BeFalse
  }

  It 'counts agent:failed and stale agent:working per repo (stale_after from the config)' {
    Mock Invoke-GhJson -ModuleName Autopilot -MockWith {
      $label = $Arguments[[array]::IndexOf($Arguments, '--label') + 1]
      if ($label -eq 'agent:failed' -and $Arguments[0] -eq 'issue') { return , @([pscustomobject]@{ number = 3; updatedAt = '2026-12-04T11:00:00Z' }) }
      if ($label -eq 'agent:working' -and $Arguments[0] -eq 'pr') {
        return , @([pscustomobject]@{ number = 8; updatedAt = '2026-12-04T09:00:00Z' }, [pscustomobject]@{ number = 9; updatedAt = '2026-12-04T11:30:00Z' })
      }
      , @()
    }
    $f = (Row 'o/r: no agent:failed*')
    $f.Ok | Should -BeFalse
    $f.Hint | Should -Match 'https://github.com/o/r/issues/3'
    $w = (Row 'o/r: no stale agent:working*')
    $w.Check | Should -Match '\(1\)'
    $w.Hint | Should -Match 'https://github.com/o/r/pull/8'
    $w.Hint | Should -Not -Match 'pull/9'
  }

  It 'no network or no gh auth: the per-repo rows are not OK with the reason, never a crash' {
    Mock Invoke-GhJson -ModuleName Autopilot -MockWith { throw (New-ApError -Id 'ApExternalError' -Message 'gh issue list exited 4: To get started with GitHub CLI, please run: gh auth login') }
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith { throw (New-ApError -Id 'ApExternalError' -Message 'gh repo view exited 1: error connecting to api.github.com') }
    (Row 'o/r: agent labels').Hint | Should -Match 'gh auth login'
    (Row 'o/r: GitHub can be read').Hint | Should -Match 'error connecting'
    Doctor | Should -Be 1
  }

  It 'a worktree left over from a merged PR: not OK with the sweep hint' {
    $script:snap.MergedSince = @(@{ Number = 12; HeadRef = 'agent/issue-7-s1'; MergedAt = '2026-12-03T00:00:00Z' })
    Mock Get-WtWorktrees -ModuleName Autopilot -MockWith { @{ Path = '/ws/o__r/.wt/agent-issue-7-s1'; Folder = 'agent-issue-7-s1'; Branch = 'agent/issue-7-s1' } }
    $r = (Row 'o/r: finished worktrees*')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'agent-issue-7-s1.*autopilot sweep'
  }

  It 'a story stopped after two failures: not OK with a link' {
    $note = { param($at) @{ Body = '<!-- autopilot:note -->'; Author = 'bot'; CreatedAt = $at; NoteAttrs = @{ story = 's1'; result = 'failed' } } }
    $issue = @{ Number = 7; Labels = @('agent', 'agent:planned'); CreatedAt = '2026-12-01T09:00:00Z'
      Comments = @((Plan-Comment @(@{ id = 's1'; touch = @('src/a.ts') })), (& $note '2026-12-02T00:00:00Z'), (& $note '2026-12-03T00:00:00Z')) }
    $script:snap = Snap @($issue)
    $r = (Row 'No story stopped after two failures')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'https://github.com/o/r/issues/7 \(story s1\)'
  }

  It 'an issue stopped after two invalid plans: not OK with a link' {
    $plan = Plan-Comment @(@{ id = 's1'; touch = @('nowhere/missing.ts') })
    $flag = @{ Body = '<!-- autopilot:note plan=invalid -->'; Author = 'bot'; CreatedAt = '2026-12-02T00:00:00Z'; IsAgentNote = $true; NoteAttrs = @{ plan = 'invalid' } }
    $script:snap = Snap @(@{ Number = 5; Labels = @('agent'); CreatedAt = '2026-12-01T09:00:00Z'; Comments = @($plan, $flag) })
    $r = (Row 'o/r: no issue stopped after two invalid plans')
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'https://github.com/o/r/issues/5'
  }

  It 'macOS rows: LaunchAgents, always-on fields, login session and root ownership' {
    Mock Get-MacLaunchctlPrint -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = $(if ($Label -eq 'dev.autopilot.colima') { 113 } else { 0 }); StdOut = ''; StdErr = '' } }
    Mock Get-ApAlwaysOnStatus -ModuleName Autopilot -MockWith { @{ SleepNever = $true; AutoRestart = $false; FastUserSwitching = $true; AdminCommand = 'sudo pmset -a autorestart 1' } }
    Mock Test-ApLoginSession -ModuleName Autopilot -MockWith { $false }
    Mock Get-MacFileOwner -ModuleName Autopilot -MockWith { if ($Path -eq $script:toolkit) { 'vsb' } else { 'root' } }
    (Row 'LaunchAgent dev.autopilot.run is loaded').Ok | Should -BeTrue
    (Row 'LaunchAgent dev.autopilot.colima is loaded').Ok | Should -BeFalse
    (Row 'The Mac restarts after a power failure').Hint | Should -Match 'sudo pmset -a autorestart 1'
    (Row 'The Mac never sleeps').Ok | Should -BeTrue
    (Row 'The agent user is logged in').Hint | Should -Match 'fast user switching'
    (Row "$script:toolkit is owned by root").Ok | Should -BeFalse
    (Row '/usr/local/bin/autopilot is owned by root').Ok | Should -BeTrue
  }

  It 'never crashes when one probe throws: pmset missing gives one not-OK row, the other rows are still produced, exit 1' {
    Mock Get-ApAlwaysOnStatus -ModuleName Autopilot -MockWith { throw [System.ComponentModel.Win32Exception]::new("An error occurred trying to start process 'pmset': No such file or directory ghp_abcdefghijklmnopqrstuvwxyz") }
    $rows = Rows
    $r = @($rows | Where-Object { $_.Check -eq 'The Mac stays on' })[0]
    $r.Ok | Should -BeFalse
    $r.Hint | Should -Match 'pmset'
    $r.Hint | Should -Not -Match 'ghp_abcdefghijklmnopqrstuvwxyz'
    @($rows | Where-Object { $_.Check -eq 'The agent user is logged in' }).Count | Should -Be 1
    @($rows | Where-Object { $_.Check -eq 'The Docker host runs' }).Count | Should -Be 1
    Doctor | Should -Be 1
  }

  It 'the last runs.log line skipped:no-auth: Claude sign-in missing, with the setup step 5 hint' {
    Set-Content -LiteralPath (Join-Path $script:paths.Logs 'runs.log') "2026-12-04T09:00:00+00:00 exit 0 /l.log`n2026-12-04T10:00:00+00:00 skipped:no-auth"
    $r = (Row 'Claude sign-in missing for scheduled runs')
    $r.Ok | Should -BeFalse
    $r.Level | Should -Be 'error'
    $r.Hint | Should -Match 'autopilot setup.*step 5'
  }

  It 'the last runs.log line skipped:no-run-prompt: not OK with the apply hint' {
    Set-Content -LiteralPath (Join-Path $script:paths.Logs 'runs.log') '2026-12-04T10:00:00+00:00 skipped:no-run-prompt'
    $r = @(Bad | Where-Object { $_.Hint -eq 'Run `autopilot apply`.' -and $_.Check -like '*run prompt*' -and $_.Check -ne 'The run prompt exists' })
    $r.Count | Should -Be 1
  }

  It 'skipped:pause-date and skipped:outside-window are fine' {
    foreach ($o in 'skipped:pause-date', 'skipped:outside-window') {
      Set-Content -LiteralPath (Join-Path $script:paths.Logs 'runs.log') "2026-12-04T10:00:00+00:00 $o"
      Bad | Should -BeNullOrEmpty
    }
  }

  It 'Get-ApDoctorText renders the rows as plain text' {
    Mock Test-ApLoginSession -ModuleName Autopilot -MockWith { $false }
    $text = Get-ApDoctorText -Now $script:Now
    $text | Should -BeOfType [string]
    $text | Should -Match '(?m)^✗ The agent user is logged in\r?\n    Keep `agent` logged in'
    $text | Should -Match '(?m)^✓ The Docker host runs$'
  }

  It 'is wired as `autopilot doctor`' {
    Invoke-ApCli -Command doctor -Arguments @() 6>$null | Should -Be 0
    Invoke-ApCli -Command doctor -Arguments @('--x') 2>$null 6>$null | Should -Be 1
  }
}
