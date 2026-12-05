BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Ok($Out = '', $Err = '') { [pscustomobject]@{ ExitCode = 0; StdOut = $Out; StdErr = $Err } }
  function script:Bad($Err, [int]$Code = 1) { [pscustomobject]@{ ExitCode = $Code; StdOut = ''; StdErr = $Err } }

  # A fake world: TestDrive data dir, workspace and Claude settings; gh, git and launchd mocked.
  function script:New-World([string]$ExtraConfig = '') {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:AUTOPILOT_HOME = Join-Path $root 'home'
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    $script:ws = Join-Path $root 'ws'
    $script:claudeDir = Join-Path $root 'claude'
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nrepos:`n  - name: o/r`n$ExtraConfig"
    $plat = (Get-ApPlatformPaths).Clone()
    $plat.ClaudeSettingsPath = Join-Path $script:claudeDir 'settings.json'
    Mock Get-ApPlatformPaths -ModuleName Autopilot -MockWith { $plat.Clone() }.GetNewClosure()
    Mock Test-ApConfigOnline -ModuleName Autopilot -MockWith { @() }
    Mock Test-ApPlatformConfig -ModuleName Autopilot -MockWith { @() }
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { $null }
    Mock Invoke-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Platform = 'macos'; Id = 'dev.autopilot.run' } }
    Mock Test-ApStdinInteractive -ModuleName Autopilot -MockWith { $true }
    Mock Read-ApConfirm -ModuleName Autopilot -MockWith { throw 'Read-ApConfirm must not be called' }
    Mock Read-Host -ModuleName Autopilot -MockWith { throw 'Read-Host must not be called' }
    $script:labels = '[]'
    $script:rulesets = '[[]]'
    $script:ruleset = '{}'
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      $a = @($Arguments)
      if ($Name -eq 'git' -and $a[0] -eq 'clone') { New-Item -ItemType Directory -Path (Join-Path $a[-1] '.git/info') -Force | Out-Null; return (Ok) }
      if ($Name -eq 'git' -and $a[0] -eq 'diff') { return [pscustomobject]@{ ExitCode = 1; StdOut = 'DIFF'; StdErr = '' } }
      if ($Name -eq 'gh' -and $a[0] -eq 'label' -and $a[1] -eq 'list') { return (Ok $script:labels) }
      if ($Name -eq 'gh' -and $a[0] -eq 'issue' -and $a[1] -eq 'create') { return (Ok "https://github.com/o/r/issues/42`n") }
      if ($Name -eq 'gh' -and $a[0] -eq 'api' -and $a[-1] -match '/rulesets$') { return (Ok $script:rulesets) }
      if ($Name -eq 'gh' -and $a[0] -eq 'api' -and $a[-1] -match '/rulesets/\d+$') { return (Ok $script:ruleset) }
      Ok
    }
  }
  # Makes gh report the labels apply wants, as if a first apply had created them.
  function script:Set-LabelsExist {
    $cfg = Read-ApConfig -Path (Get-ApPaths).Config
    $script:labels = ConvertTo-Json -Compress -InputObject @(Get-ApRequiredLabels -RepoConfig (Get-ApRepoConfig -Config $cfg -Repo 'o/r') |
        ForEach-Object { @{ name = $_.Name; color = $_.Color; description = $_.Description } })
  }
  function script:Plan { Get-ApApplyPlan -Config (Read-ApConfig -Path (Get-ApPaths).Config) -State (Read-ApState) }
  function script:Areas { $script:areas.ToArray() }
}

AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

Describe 'Invoke-ApApply' {
  BeforeEach { New-World }

  It 'Review Focus 5: an unchanged world prints "Nothing to change", makes no change and asks nothing' {
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    Set-LabelsExist
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'no change expected' }
    $out = @(Invoke-ApApply 6>&1)
    $out[-1] | Should -Be 0
    ($out -join "`n") | Should -Match 'Nothing to change'
    Should -Invoke Invoke-ApChange -ModuleName Autopilot -Times 0 -Exactly
    Should -Invoke Read-ApConfirm -ModuleName Autopilot -Times 0 -Exactly
    Should -Invoke Read-Host -ModuleName Autopilot -Times 0 -Exactly
  }

  It 'a label differing only in case is updated, never created again' {
    Set-LabelsExist
    $script:labels = $script:labels.Replace('"name":"agent"', '"name":"Agent"')
    $changes = @((Plan).Changes | Where-Object Area -eq 'label')
    $changes.Count | Should -Be 1
    $changes[0].Action | Should -Be 'update'
    $changes[0].From.Name | Should -Be 'Agent'
  }

  It 'a validation error exits 1 and changes nothing' {
    Set-Content (Get-ApPaths).Config "version: 2`nworkspace: $script:ws`nrepos:`n  - name: o/r`n"
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'no change expected' }
    @(Invoke-ApApply -Yes 6>$null 2>$null)[-1] | Should -Be 1
    Should -Invoke Invoke-ApChange -ModuleName Autopilot -Times 0 -Exactly
  }

  It 'an online validation error exits 1 and changes nothing' {
    Mock Test-ApConfigOnline -ModuleName Autopilot -MockWith { @(@{ Level = 'error'; Path = 'github'; Message = 'gh is signed out' }) }
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'no change expected' }
    $err = @(Invoke-ApApply -Yes 6>$null 2>&1)
    $err[-1] | Should -Be 1
    ($err -join "`n") | Should -Match 'gh is signed out'
    Should -Invoke Invoke-ApChange -ModuleName Autopilot -Times 0 -Exactly
  }

  It 'a Test-ApPlatformConfig error exits 1 and changes nothing' {
    Mock Test-ApPlatformConfig -ModuleName Autopilot -MockWith { @(@{ Level = 'error'; Path = 'schedule.timezone'; Message = 'wrong zone' }) }
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'no change expected' }
    $err = @(Invoke-ApApply -Yes 6>$null 2>&1)
    $err[-1] | Should -Be 1
    ($err -join "`n") | Should -Match 'schedule.timezone: wrong zone'
    Should -Invoke Invoke-ApChange -ModuleName Autopilot -Times 0 -Exactly
    Test-Path (Join-Path (Get-ApPaths).Generated 'run-prompt.md') | Should -BeFalse
  }

  It 'the owner answering n changes nothing' {
    Mock Read-ApConfirm -ModuleName Autopilot -MockWith { $false }
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'no change expected' }
    @(Invoke-ApApply 6>$null)[-1] | Should -Be 1
    Should -Invoke Read-ApConfirm -ModuleName Autopilot -Times 1 -Exactly
    Should -Invoke Invoke-ApChange -ModuleName Autopilot -Times 0 -Exactly
    Test-Path (Get-ApPaths).State | Should -BeFalse
  }

  It 'the owner answering yes applies' {
    Mock Read-ApConfirm -ModuleName Autopilot -MockWith { $true }
    @(Invoke-ApApply 6>$null)[-1] | Should -Be 0
    Should -Invoke Read-ApConfirm -ModuleName Autopilot -Times 1 -Exactly
    Test-Path (Get-ApPaths).State | Should -BeTrue
  }

  It 'stdin that is not a terminal and no -Yes: exit 1, "re-run with --yes", no question and no change' {
    Mock Test-ApStdinInteractive -ModuleName Autopilot -MockWith { $false }
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'no change expected' }
    $out = @(Invoke-ApApply 6>$null 2>&1)
    $out[-1] | Should -Be 1
    ($out -join "`n") | Should -Match 're-run with --yes'
    Should -Invoke Read-ApConfirm -ModuleName Autopilot -Times 0 -Exactly
    Should -Invoke Invoke-ApChange -ModuleName Autopilot -Times 0 -Exactly
  }

  It '-Yes executes every change in order: clone, bodies, labels, log issue, agents, deny, allow, sandbox, ruleset, schedule' {
    New-World "enforcement:`n  protect_main_on_github: true`n"
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Area = 'schedule'; Action = 'create'; Id = 'dev.autopilot.run'; PlistPath = '/p'; Text = 'x'; Diff = '' } }
    $script:areas = [System.Collections.Generic.List[string]]::new()
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { $script:areas.Add($Change.Area); @{ Result = $null; Finding = $null } }
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    $order = @(Areas | Select-Object -Unique)
    $order | Should -Be @('clone', 'bodies', 'label', 'log-issue', 'agent-def', 'claude-deny', 'claude-allow', 'claude-sandbox', 'ruleset', 'schedule')
    @(Areas | Where-Object { $_ -eq 'agent-def' }).Count | Should -Be 6
    Should -Invoke Read-ApConfirm -ModuleName Autopilot -Times 0 -Exactly
  }

  It 'writes the generated prompts, the agent definitions and the state' {
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    $p = New-ApPrompts -Config (Read-ApConfig -Path (Get-ApPaths).Config)
    foreach ($pair in @(@('Run', 'run-prompt.md'), @('Planner', 'planner-prompt.md'), @('Worker', 'worker-prompt.md'), @('Mapper', 'mapper-prompt.md'))) {
      [IO.File]::ReadAllText((Join-Path (Get-ApPaths).Generated $pair[1])) | Should -BeExactly $p[$pair[0]]
    }
    [IO.File]::ReadAllText((Join-Path $script:claudeDir 'agents/planner.md')) | Should -BeExactly $p.Agents['planner']
    @(Get-ChildItem (Get-ApPaths).Generated -Filter '*.tmp' -Force).Count | Should -Be 0
    $s = Read-ApState
    $s.logIssues['o/r'] | Should -Be 42
    @($s.managedAgentFiles) | Should -Be @('explorer', 'implementer', 'implementer-escalation', 'knowledge', 'planner', 'reviewer')
    @($s.managedDenyRules).Count | Should -BeGreaterThan 0
    @($s.managedAllowRules) | Should -Contain 'Bash(autopilot state audited *)'
    $settings = Get-Content (Join-Path $script:claudeDir 'settings.json') -Raw | ConvertFrom-Json
    @($settings.permissions.allow) | Should -Contain 'Bash(autopilot state audited *)'
    @($settings.permissions.deny) | Should -Contain 'Bash(docker *)'
  }

  It 'saves no secret in the state, even when a failing gh prints one' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'gh' -and $Arguments[0] -eq 'label' -and $Arguments[1] -eq 'create' } -MockWith {
      Bad 'HTTP 401 for ghp_abcdefghijklmnopqrstuvwxyz0123'
    }
    $out = @(Invoke-ApApply -Yes 6>$null 2>&1)
    $out[-1] | Should -Be 2
    ($out -join "`n") | Should -Not -Match 'ghp_abcdefghijklmnopqrstuvwxyz0123'
    $json = [IO.File]::ReadAllText((Get-ApPaths).State)
    Test-ApContainsSecret $json | Should -BeFalse
    (Read-ApState).logIssues['o/r'] | Should -Be 42
  }

  It 'stores a log issue''s Result in state.logIssues[repo]' {
    Mock Invoke-ApChange -ModuleName Autopilot -MockWith { if ($Change.Area -eq 'log-issue') { @{ Result = 42; Finding = $null } } else { @{ Result = $null; Finding = $null } } }
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    (Read-ApState).logIssues['o/r'] | Should -Be 42
  }

  It 'runs the schedule change last through Invoke-ApScheduleChange and stores its result in state.schedule' {
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Area = 'schedule'; Action = 'create'; Id = 'dev.autopilot.run'; PlistPath = '/p'; Text = 'x'; Diff = '' } }
    $script:areas = [System.Collections.Generic.List[string]]::new()
    Mock Invoke-ApScheduleChange -ModuleName Autopilot -MockWith { $script:areas.Add('schedule!'); @{ Platform = 'macos'; Id = 'dev.autopilot.run' } }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'gh' } -MockWith {
      $script:areas.Add('gh')
      if ($Arguments[0] -eq 'issue' -and $Arguments[1] -eq 'create') { return (Ok "https://github.com/o/r/issues/42`n") }
      if ($Arguments[0] -eq 'label' -and $Arguments[1] -eq 'list') { return (Ok '[]') }
      Ok
    }
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    Should -Invoke Invoke-ApScheduleChange -ModuleName Autopilot -Times 1 -Exactly
    @(Areas)[-1] | Should -Be 'schedule!'
    $s = Read-ApState
    $s.schedule.Platform | Should -Be 'macos'
    $s.schedule.Id | Should -Be 'dev.autopilot.run'
  }

  It 'a held, fresh run.lock skips the schedule change with a warning' {
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Area = 'schedule'; Action = 'update'; Id = 'dev.autopilot.run'; PlistPath = '/p'; Text = 'x'; Diff = '' } }
    Set-Content (Get-ApPaths).Lock (@{ runId = 'r1'; startedAt = [DateTimeOffset]::UtcNow.ToString('o'); pid = 1 } | ConvertTo-Json -Compress)
    $out = @(Invoke-ApApply -Yes 6>&1)
    $out[-1] | Should -Be 0
    ($out -join "`n") | Should -Match 'a run is in progress; re-run `autopilot apply` after it'
    Should -Invoke Invoke-ApScheduleChange -ModuleName Autopilot -Times 0 -Exactly
    (Read-ApState).schedule | Should -BeNullOrEmpty
  }

  It 'checks the lock again just before the schedule change' {
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Area = 'schedule'; Action = 'update'; Id = 'dev.autopilot.run'; PlistPath = '/p'; Text = 'x'; Diff = '' } }
    Mock Read-ApConfirm -ModuleName Autopilot -MockWith {
      # A run starts while the owner reads the plan.
      Set-Content (Get-ApPaths).Lock (@{ runId = 'r1'; startedAt = [DateTimeOffset]::UtcNow.ToString('o'); pid = 1 } | ConvertTo-Json -Compress)
      $true
    }
    $out = @(Invoke-ApApply 6>&1)
    $out[-1] | Should -Be 0
    ($out -join "`n") | Should -Match 'a run is in progress'
    Should -Invoke Invoke-ApScheduleChange -ModuleName Autopilot -Times 0 -Exactly
  }

  It 'a stale run.lock does not block the schedule change' {
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Area = 'schedule'; Action = 'update'; Id = 'dev.autopilot.run'; PlistPath = '/p'; Text = 'x'; Diff = '' } }
    Set-Content (Get-ApPaths).Lock (@{ runId = 'r1'; startedAt = [DateTimeOffset]::UtcNow.AddHours(-5).ToString('o'); pid = 1 } | ConvertTo-Json -Compress)
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    Should -Invoke Invoke-ApScheduleChange -ModuleName Autopilot -Times 1 -Exactly
  }

  It 'clones to workspace/owner__repo with the hardened host git in the workspace, and excludes .wt/' {
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    $dest = Join-Path $script:ws 'o__r'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'git' -and ($Arguments -join ' ') -eq "clone -- https://github.com/o/r.git $dest" -and $WorkingDirectory -eq $script:ws -and
      $CleanEnvironment -and $Environment['GIT_CONFIG_COUNT'] -and $Environment['GIT_CONFIG_KEY_0'] -eq 'protocol.allow' -and $Environment['HOME']
    }
    @(Get-Content (Join-Path $dest '.git/info/exclude')) | Should -Contain '.wt/'
  }

  It 'keeps an existing exclude file and does not add .wt/ twice' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'git' -and $Arguments[0] -eq 'clone' } -MockWith {
      New-Item -ItemType Directory -Path (Join-Path $Arguments[-1] '.git/info') -Force | Out-Null
      Set-Content (Join-Path $Arguments[-1] '.git/info/exclude') "# git ls-files --others --exclude-from=.git/info/exclude`n*.log" -NoNewline
      Ok
    }
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    @(Get-Content (Join-Path $script:ws 'o__r/.git/info/exclude')) | Should -Be @('# git ls-files --others --exclude-from=.git/info/exclude', '*.log', '.wt/')
  }

  It 'never plans a clone into a folder that exists' {
    New-Item -ItemType Directory -Path (Join-Path $script:ws 'o__r/.git') -Force | Out-Null
    @((Plan).Changes | Where-Object Area -eq 'clone').Count | Should -Be 0
  }

  It 'a failed clone prints its error, the other changes still run, state is saved, and the exit code is 2' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'git' -and $Arguments[0] -eq 'clone' } -MockWith { Bad 'fatal: repository not found' 128 }
    $out = @(Invoke-ApApply -Yes 6>$null 2>&1)
    $out[-1] | Should -Be 2
    ($out -join "`n") | Should -Match 'cloning into .* failed: git clone exited 128: fatal: repository not found'
    Test-Path (Join-Path (Get-ApPaths).Generated 'run-prompt.md') | Should -BeTrue
    (Read-ApState).logIssues['o/r'] | Should -Be 42
  }

  It 'keeps what a concurrent run wrote to the state between plan and save, next to apply''s own updates' {
    Mock Get-ApScheduleChange -ModuleName Autopilot -MockWith { @{ Area = 'schedule'; Action = 'create'; Id = 'dev.autopilot.run'; PlistPath = '/p'; Text = 'x'; Diff = '' } }
    Mock Read-ApConfirm -ModuleName Autopilot -MockWith {
      # `autopilot state audited` and a run's pause land while the owner reads the plan.
      $s = Read-ApState
      $s.lastAudit = @{ 'o/r' = '2026-12-05T10:00:00Z' }
      $s.paused = $true
      Save-ApState -State $s
      $true
    }
    @(Invoke-ApApply 6>$null)[-1] | Should -Be 0
    $s = Read-ApState
    $s.lastAudit['o/r'] | Should -Be '2026-12-05T10:00:00Z'
    $s.paused | Should -BeTrue
    $s.logIssues['o/r'] | Should -Be 42
    $s.schedule.Id | Should -Be 'dev.autopilot.run'
    @($s.managedAgentFiles).Count | Should -Be 6
    @($s.managedDenyRules).Count | Should -BeGreaterThan 0
    @($s.managedAllowRules).Count | Should -BeGreaterThan 0
  }

  It 'creates the bodies folder with mode 700' {
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    $bodies = Join-Path $script:ws '.autopilot-bodies'
    Test-Path $bodies -PathType Container | Should -BeTrue
    [IO.File]::GetUnixFileMode($bodies) | Should -Be ([IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
  }

  It 'narrows an existing bodies folder to mode 700' {
    $bodies = Join-Path $script:ws '.autopilot-bodies'
    New-Item -ItemType Directory -Path $bodies -Force | Out-Null
    [IO.File]::SetUnixFileMode($bodies, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
    ((Plan).Changes | Where-Object Area -eq 'bodies').Action | Should -Be 'update'
  }
}

Describe 'Get-ApApplyPlan' {
  BeforeEach { New-World }

  It 'lists the labels with gh label list --json name,color,description --limit 500' {
    $null = Plan
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'gh' -and ($Arguments -join ' ') -eq 'label list --repo o/r --json name,color,description --limit 500'
    }
  }

  It 'a gh failure listing labels is an error finding' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'gh' -and $Arguments[0] -eq 'label' } -MockWith { Bad 'HTTP 401: Bad credentials' }
    $f = @((Plan).Findings | Where-Object Level -eq 'error')
    $f.Count | Should -Be 1
    $f[0].Message | Should -Match 'cannot list the labels'
  }

  It 'diffs a changed generated prompt with git diff --no-index --color' {
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    Set-Content (Join-Path (Get-ApPaths).Generated 'worker-prompt.md') 'old text'
    $d = @((Plan).PromptDiffs)
    $d.Count | Should -Be 1
    $d[0].Name | Should -Be 'worker-prompt.md'
    $d[0].Diff | Should -Be 'DIFF'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter {
      $Name -eq 'git' -and $Arguments[0] -eq 'diff' -and $Arguments[1] -eq '--no-index' -and $Arguments[2] -eq '--color' -and
      $Arguments[4] -eq (Join-Path (Get-ApPaths).Generated 'worker-prompt.md')
    }
  }

  Context 'agent definitions' {
    It 'a changed models.implementer gives exactly one agent-def change' {
      @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
      Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nrepos:`n  - name: o/r`nmodels:`n  implementer: opus`n"
      $c = @((Plan).Changes | Where-Object Area -eq 'agent-def')
      $c.Count | Should -Be 1
      $c[0].Name | Should -Be 'implementer'
      $c[0].Action | Should -Be 'update'
    }

    It 'an existing planner.md without the managed marker is an error finding and is never overwritten' {
      $planner = Join-Path $script:claudeDir 'agents/planner.md'
      New-Item -ItemType Directory -Path (Split-Path $planner) -Force | Out-Null
      Set-Content $planner "---`nname: planner`n---`nmine"
      $plan = Plan
      @($plan.Changes | Where-Object { $_.Area -eq 'agent-def' -and $_.Name -eq 'planner' }).Count | Should -Be 0
      $f = @($plan.Findings | Where-Object Level -eq 'error')
      $f.Count | Should -Be 1
      $f[0].Message | Should -Match 'rename your agent `planner`'
      $out = @(Invoke-ApApply -Yes 6>$null 2>$null)
      $out[-1] | Should -Be 1
      Get-Content $planner -Raw | Should -Be "---`nname: planner`n---`nmine`n"
    }

    It 'an identical marked file that state does not list is adopted into managedAgentFiles with no write' {
      @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
      Set-LabelsExist
      $s = Read-ApState
      $s.managedAgentFiles = @('explorer', 'implementer', 'implementer-escalation', 'knowledge', 'reviewer')   # planner forgotten
      Save-ApState -State $s
      $plan = Plan
      @($plan.Changes | Where-Object Area -eq 'agent-def').Count | Should -Be 0
      @($plan.Findings).Count | Should -Be 0
      @($plan.AdoptAgents) | Should -Be @('planner')
      Mock Invoke-ApChange -ModuleName Autopilot -MockWith { throw 'no change expected' }
      $planner = Join-Path $script:claudeDir 'agents/planner.md'
      [IO.File]::SetLastWriteTimeUtc($planner, [datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
      $out = @(Invoke-ApApply 6>&1)
      $out[-1] | Should -Be 0
      ($out -join "`n") | Should -Match 'Nothing to change'
      Should -Invoke Invoke-ApChange -ModuleName Autopilot -Times 0 -Exactly
      @((Read-ApState).managedAgentFiles) | Should -Contain 'planner'
      [IO.File]::GetLastWriteTimeUtc($planner) | Should -Be ([datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
    }

    It 'a differing marked file that state does not list gets one agent-def update' {
      $p = New-ApPrompts -Config (Read-ApConfig -Path (Get-ApPaths).Config)
      $planner = Join-Path $script:claudeDir 'agents/planner.md'
      New-Item -ItemType Directory -Path (Split-Path $planner) -Force | Out-Null
      Set-Content $planner ($p.Agents['planner'] + 'edited')
      $plan = Plan
      $c = @($plan.Changes | Where-Object { $_.Area -eq 'agent-def' -and $_.Name -eq 'planner' })
      $c.Count | Should -Be 1
      $c[0].Action | Should -Be 'update'
      @($plan.Findings | Where-Object Level -eq 'error').Count | Should -Be 0
      @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
      [IO.File]::ReadAllText($planner) | Should -BeExactly $p.Agents['planner']
      @((Read-ApState).managedAgentFiles) | Should -Contain 'planner'
    }
  }

  Context 'ruleset' {
    It 'is not planned (and GitHub not asked) when protect_main_on_github is off' {
      $plan = Plan
      @($plan.Changes | Where-Object Area -eq 'ruleset').Count | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { ($Arguments -join ' ') -match 'rulesets' }
    }
    It 'plans a create when the ruleset is missing' {
      New-World "enforcement:`n  protect_main_on_github: true`n"
      $script:rulesets = '[[{"id":3,"name":"someone else"}]]'
      $c = @((Plan).Changes | Where-Object Area -eq 'ruleset')
      $c.Count | Should -Be 1
      $c[0].Action | Should -Be 'create'
      $c[0].Repo | Should -Be 'o/r'
    }
    It 'plans nothing when the existing ruleset has the same target and rules (GitHub''s extra parameters ignored)' {
      New-World "enforcement:`n  protect_main_on_github: true`n"
      $script:rulesets = '[[{"id":7,"name":"autopilot: protect main"}]]'
      $have = Get-ApRulesetPayload
      $have.rules[2].parameters['allowed_merge_methods'] = @('merge', 'squash', 'rebase')
      $have['id'] = 7
      $script:ruleset = ConvertTo-Json -InputObject $have -Depth 10
      @((Plan).Changes | Where-Object Area -eq 'ruleset').Count | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'api repos/o/r/rulesets/7' }
    }
    It 'plans an update when the rules differ' {
      New-World "enforcement:`n  protect_main_on_github: true`n"
      $script:rulesets = '[[{"id":7,"name":"autopilot: protect main"}]]'
      $have = Get-ApRulesetPayload
      $have.rules[2].parameters.required_approving_review_count = 1
      $script:ruleset = ConvertTo-Json -InputObject $have -Depth 10
      $c = @((Plan).Changes | Where-Object Area -eq 'ruleset')
      $c.Count | Should -Be 1
      $c[0].Action | Should -Be 'update'
    }
    It 'plans an update when the ruleset is <What>' -ForEach @(
      @{ What = 'disabled'; Edit = { param($h) $h.enforcement = 'disabled' } }
      @{ What = 'in evaluate mode'; Edit = { param($h) $h.enforcement = 'evaluate' } }
      @{ What = 'given a bypass actor'; Edit = { param($h) $h.bypass_actors = @(@{ actor_id = 5; actor_type = 'RepositoryRole'; bypass_mode = 'always' }) } }
      @{ What = 'retargeted to another branch'; Edit = { param($h) $h.conditions.ref_name.include = @('refs/heads/release') } }
      @{ What = 'given an exclude'; Edit = { param($h) $h.conditions.ref_name.exclude = @('refs/heads/main') } }
    ) {
      New-World "enforcement:`n  protect_main_on_github: true`n"
      $script:rulesets = '[[{"id":7,"name":"autopilot: protect main"}]]'
      $have = Get-ApRulesetPayload
      & $Edit $have
      $script:ruleset = ConvertTo-Json -InputObject $have -Depth 10
      $c = @((Plan).Changes | Where-Object Area -eq 'ruleset')
      $c.Count | Should -Be 1
      $c[0].Action | Should -Be 'update'
    }
    It 'plans an update when the target differs or a rule is missing' {
      New-World "enforcement:`n  protect_main_on_github: true`n"
      $script:rulesets = '[[{"id":7,"name":"autopilot: protect main"}]]'
      $have = Get-ApRulesetPayload
      $have.rules = @($have.rules[0], $have.rules[1])
      $script:ruleset = ConvertTo-Json -InputObject $have -Depth 10
      @((Plan).Changes | Where-Object Area -eq 'ruleset').Count | Should -Be 1
      $have = Get-ApRulesetPayload
      $have.target = 'tag'
      $script:ruleset = ConvertTo-Json -InputObject $have -Depth 10
      @((Plan).Changes | Where-Object Area -eq 'ruleset').Count | Should -Be 1
    }
  }

  It 'plans claude-allow from Get-ApAllowRules' {
    $c = @((Plan).Changes | Where-Object Area -eq 'claude-allow')
    $c.Count | Should -Be 1
    $want = Get-ApAllowRules -Config (Read-ApConfig -Path (Get-ApPaths).Config)
    @($c[0].Add) | Should -Be @($want)
  }

  It 'plans no deny rules, and removes the managed ones, when claude_deny_rules is off' {
    @(Invoke-ApApply -Yes 6>$null)[-1] | Should -Be 0
    Set-LabelsExist
    Add-Content (Get-ApPaths).Config "enforcement:`n  claude_deny_rules: false`n"
    $c = @((Plan).Changes | Where-Object Area -eq 'claude-deny')
    $c.Count | Should -Be 1
    @($c[0].Add).Count | Should -Be 0
    @($c[0].Remove).Count | Should -Be @((Read-ApState).managedDenyRules).Count
  }
}

Describe 'Invoke-ApChange new areas' {
  BeforeEach { New-World }

  It 'clone refuses a folder that already exists' {
    $dest = Join-Path $script:ws 'o__r'
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    $r = Invoke-ApChange -Change @{ Area = 'clone'; Action = 'create'; Repo = 'o/r'; Path = $dest; Workspace = $script:ws; Url = 'https://github.com/o/r.git' }
    $r.Finding.Level | Should -Be 'error'
    $r.Finding.Message | Should -Match 'already exists'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { $Name -eq 'git' }
  }

  It 'agent-def refuses at write time a file without the marker' {
    $path = Join-Path $script:claudeDir 'agents/planner.md'
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    Set-Content $path 'mine'
    $r = Invoke-ApChange -Change @{ Area = 'agent-def'; Action = 'update'; Name = 'planner'; Path = $path; Text = 'new' }
    $r.Finding.Message | Should -Match 'rename your agent `planner`'
    (Get-Content $path -Raw).Trim() | Should -Be 'mine'
  }

  It 'schedule: a throwing Invoke-ApScheduleChange becomes an error finding' {
    Mock Invoke-ApScheduleChange -ModuleName Autopilot -MockWith { throw 'launchctl bootstrap exited 5' }
    $r = Invoke-ApChange -Change @{ Area = 'schedule'; Action = 'create' }
    $r.Result | Should -BeNullOrEmpty
    $r.Finding.Level | Should -Be 'error'
    $r.Finding.Message | Should -Match 'bootstrap exited 5'
  }
}

Describe 'autopilot state' {
  BeforeEach { New-World }

  It 'state set useCurrentAccount true writes it' {
    Invoke-ApCli -Command 'state' -Arguments @('set', 'useCurrentAccount', 'true') | Should -Be 0
    (Read-ApState).useCurrentAccount | Should -BeTrue
    Invoke-ApCli -Command 'state' -Arguments @('set', 'useCurrentAccount', 'false') | Should -Be 0
    (Read-ApState).useCurrentAccount | Should -BeFalse
  }

  It 'state set of any other key, or a value other than true/false, exits 1 and writes nothing' {
    @(Invoke-ApCli -Command 'state' -Arguments @('set', 'paused', 'false') 2>$null)[-1] | Should -Be 1
    @(Invoke-ApCli -Command 'state' -Arguments @('set', 'useCurrentAccount', 'yes') 2>$null)[-1] | Should -Be 1
    Test-Path (Get-ApPaths).State | Should -BeFalse
  }

  It 'state audited --repo sets lastAudit[repo] to now, under the config''s spelling' {
    Invoke-ApStateAuditedCommand -Repo 'O/R' -Now ([DateTimeOffset]'2026-12-05T10:00:00Z') | Should -Be 0
    (Read-ApState).lastAudit['o/r'] | Should -Be '2026-12-05T10:00:00Z'
    @(Invoke-ApCli -Command 'state' -Arguments @('audited', '--repo', 'o/r')) | Should -Be 0
  }

  It 'state audited for a repo not in the config exits 1 and writes nothing' {
    @(Invoke-ApCli -Command 'state' -Arguments @('audited', '--repo', 'x/y') 2>$null)[-1] | Should -Be 1
    @(Invoke-ApCli -Command 'state' -Arguments @('audited') 2>$null)[-1] | Should -Be 1
    Test-Path (Get-ApPaths).State | Should -BeFalse
  }

  It 'apply is wired: --yes passes -Yes, anything else is a usage error' {
    Mock Invoke-ApApply -ModuleName Autopilot -MockWith { if ($Yes) { 7 } else { 8 } }
    Invoke-ApCli -Command 'apply' -Arguments @('--yes') | Should -Be 7
    Invoke-ApCli -Command 'apply' -Arguments @() | Should -Be 8
    @(Invoke-ApCli -Command 'apply' -Arguments @('-y') 2>$null)[-1] | Should -Be 1
  }
}
