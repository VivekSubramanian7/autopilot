BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:now = [DateTimeOffset]::Parse('2026-12-04T12:00:00Z')

  function script:New-Pr($Number, $Checks = @()) {
    @{
      Number = $Number; Title = "PR $Number"; Body = 'body'; Author = 'octo'; BaseRef = 'main'; HeadRef = "feature/p$Number"
      IsDraft = $false; IsCrossRepository = $false; Labels = [string[]]@(); CreatedAt = '2026-12-01T09:00:00Z'; UpdatedAt = '2026-12-01T09:00:00Z'
      BehindBy = 0; Commits = @(); Checks = $Checks; Comments = @(); Files = @(); LinkedIssues = [int[]]@()
    }
  }
  function script:New-Snap($Extra = @{}) {
    $s = @{
      Repo = 'o/r'; Visibility = 'private'; DefaultBranch = 'main'; HasWorkflows = $true; PullRequests = @(); Issues = @()
      RegistryText = "features: []`n"; RepoFiles = [string[]]@('src/a.ts'); StoryPrs = @(); MergedSince = @()
    }
    foreach ($k in $Extra.Keys) { $s[$k] = $Extra[$k] }
    $s
  }
  function script:Set-Snap($Snap) { $s = $Snap; Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith ({ $s }.GetNewClosure()) }
  # Runs the command and splits what it produced into exit code, stdout lines and stderr records.
  function script:Invoke-Queue([hashtable]$Params) {
    $all = @(Invoke-ApQueueCommand @Params -Now $script:now 2>&1 6>&1)
    @{
      Code   = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
      Out    = @($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
      Err    = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    }
  }
}

Describe 'Invoke-ApQueueCommand' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    Set-Snap (New-Snap)
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = "failed step`n"; StdErr = '' } } -ModuleName Autopilot
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'returns 0 and prints parseable JSON with no items for an empty queue' {
    $r = Invoke-Queue @{ Json = $true }
    $r.Code | Should -Be 0
    $j = ($r.Out -join "`n") | ConvertFrom-Json
    @($j.items).Count | Should -Be 0
    $j.phase | Should -Be 'work'
    $r.Err.Count | Should -Be 0
  }

  It 'reuses the run id in Runs/current for both phases' {
    New-Item -ItemType Directory -Path (Get-ApPaths).Runs | Out-Null
    Set-Content (Join-Path (Get-ApPaths).Runs 'current') '20261204-110000' -NoNewline
    foreach ($phase in 'plan', 'work') {
      $j = ((Invoke-Queue @{ Json = $true; Phase = $phase }).Out -join "`n") | ConvertFrom-Json
      $j.runId | Should -Be '20261204-110000'
      $j.phase | Should -Be $phase
      Test-Path (Join-Path (Get-ApPaths).Runs "20261204-110000/queue-$phase.json") | Should -BeTrue
    }
  }

  It 'creates the run id and Runs/current when the file is missing' {
    $j = ((Invoke-Queue @{ Json = $true }).Out -join "`n") | ConvertFrom-Json
    $j.runId | Should -Be '20261204-120000'
    (Get-Content (Join-Path (Get-ApPaths).Runs 'current') -Raw).Trim() | Should -Be '20261204-120000'
  }

  It 'numbers the plan phase from 1 and continues the work phase after it' {
    Set-Snap (New-Snap @{
      Issues = @(@{ Number = 3; Title = 'Bug'; Body = ''; Author = 'maria'; Labels = [string[]]@('agent'); CreatedAt = '2026-12-01T00:00:00Z'; UpdatedAt = '2026-12-01T00:00:00Z'; Comments = @() })
      PullRequests = @((New-Pr 7), (New-Pr 8))
    })
    $plan = ((Invoke-Queue @{ Json = $true; Phase = 'plan' }).Out -join "`n") | ConvertFrom-Json
    @($plan.items.index) | Should -Be @(1)
    $plan.items[0].kind | Should -Be 'issue'
    $plan.items[0].jobs | Should -Contain 'plan_issue'
    # In the work phase both PRs still wait for a review pass, so they number 2 and 3.
    $work = ((Invoke-Queue @{ Json = $true; Phase = 'work' }).Out -join "`n") | ConvertFrom-Json
    @($work.items.index) | Should -Be @(2, 3)
    (@($plan.items.index) + @($work.items.index) | Select-Object -Unique).Count | Should -Be 3
  }

  It 'writes a brief per item and the same JSON to the queue file for the phase' {
    Set-Snap (New-Snap @{ PullRequests = @(New-Pr 7) })
    $j = ((Invoke-Queue @{ Json = $true }).Out -join "`n") | ConvertFrom-Json
    $item = $j.items[0]
    $item.brief | Should -Be (Join-Path (Join-Path (Get-ApPaths).Runs $j.runId) 'o__r#7.md')
    (Get-Content $item.brief -Raw) | Should -Match '^# o/r#7: PR 7'
    $item.worktree | Should -Be (Join-Path '/ws' 'o__r/.wt/pr-7')
    $item.model | Should -Be 'opus'
    $file = Get-Content (Join-Path (Join-Path (Get-ApPaths).Runs $j.runId) 'queue-work.json') -Raw | ConvertFrom-Json
    $file.items[0].number | Should -Be 7
    $file.items[0].worktree | Should -Be $item.worktree
  }

  It 'gives a fork PR with an Autopilot-Story line no story id and a fork-pr-<n> folder, and a real story PR its story folder' {
    $fork = New-Pr 8; $fork.IsCrossRepository = $true; $fork.HeadRef = 'agent-issue-12-s1'; $fork.Body = "Part of #12`nAutopilot-Story: #12/s1"
    $story = New-Pr 9 @(@{ Name = 'test'; Conclusion = 'FAILURE'; DetailsUrl = '' }); $story.HeadRef = 'agent/issue-12-s1'; $story.Body = "Part of #12`nAutopilot-Story: #12/s1"
    $wrong = New-Pr 10; $wrong.HeadRef = 'feature/claims-a-story'; $wrong.Body = "Autopilot-Story: #12/s1"
    Set-Snap (New-Snap @{ PullRequests = @($fork, $story, $wrong) })
    $j = ((Invoke-Queue @{ Json = $true }).Out -join "`n") | ConvertFrom-Json
    $by = @{}; foreach ($i in $j.items) { $by[[int]$i.number] = $i }
    $by[8].storyId | Should -BeNullOrEmpty
    $by[8].crossRepository | Should -BeTrue
    $by[8].worktree | Should -Be (Join-Path '/ws' 'o__r/.wt/fork-pr-8')
    $by[9].storyId | Should -Be 's1'
    $by[9].storyIssue | Should -Be 12
    $by[9].worktree | Should -Be (Join-Path '/ws' 'o__r/.wt/agent-issue-12-s1')
    $by[10].storyId | Should -BeNullOrEmpty
    $by[10].worktree | Should -Be (Join-Path '/ws' 'o__r/.wt/pr-10')
  }

  It 'records the branch, default branch and fork flag that worktree prepare needs' {
    $fork = New-Pr 8; $fork.IsCrossRepository = $true; $fork.HeadRef = 'patch-1'
    Set-Snap (New-Snap @{ PullRequests = @((New-Pr 7), $fork) })
    $j = ((Invoke-Queue @{ Json = $true }).Out -join "`n") | ConvertFrom-Json
    $j.items[0].branch | Should -Be 'feature/p7'
    $j.items[0].defaultBranch | Should -Be 'main'
    $j.items[0].crossRepository | Should -BeFalse
    $j.items[1].branch | Should -Be 'patch-1'
    $j.items[1].crossRepository | Should -BeTrue
  }

  It 'fetches the failing log from the run id in the check DetailsUrl' {
    Set-Snap (New-Snap @{ PullRequests = @(New-Pr 7 @(@{ Name = 'unit'; Conclusion = 'FAILURE'; DetailsUrl = 'https://github.com/o/r/actions/runs/123/job/4' })) })
    $j = ((Invoke-Queue @{ Json = $true }).Out -join "`n") | ConvertFrom-Json
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'gh' -and ($Arguments -join ' ') -like 'run view 123 --log-failed*'
    }
    (Get-Content $j.items[0].brief -Raw) | Should -Match 'failed step'
  }

  It 'exits 2, writing nothing, when gh run view fails for a reason other than a missing log' {
    Set-Snap (New-Snap @{ PullRequests = @(New-Pr 7 @(@{ Name = 'unit'; Conclusion = 'FAILURE'; DetailsUrl = 'https://github.com/o/r/actions/runs/123/job/4' })) })
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'To get started with GitHub CLI, please run:  gh auth login' } } -ModuleName Autopilot
    $r = Invoke-Queue @{ Json = $true }
    $r.Code | Should -Be 2
    $r.Out.Count | Should -Be 0
    ($r.Err | Out-String) | Should -Match 'gh auth login'
  }

  It 'says why there is no excerpt when the log has expired' {
    Set-Snap (New-Snap @{ PullRequests = @(New-Pr 7 @(@{ Name = 'unit'; Conclusion = 'FAILURE'; DetailsUrl = 'https://github.com/o/r/actions/runs/123/job/4' })) })
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'failed to get run log: HTTP 410: Gone (log has expired)' } } -ModuleName Autopilot
    $r = Invoke-Queue @{ Json = $true }
    $r.Code | Should -Be 0
    $j = ($r.Out -join "`
") | ConvertFrom-Json
    (Get-Content $j.items[0].brief -Raw) | Should -Match 'No log excerpt is available\. GitHub no longer has the log of run 123'
  }

  It 'leaves no run folder, Runs/current or files behind when briefing fails' {
    Set-Snap (New-Snap @{ PullRequests = @((New-Pr 6), (New-Pr 7 @(@{ Name = 'unit'; Conclusion = 'FAILURE'; DetailsUrl = 'https://github.com/o/r/actions/runs/123/job/4' }))) })
    Mock Invoke-ApExternal { throw (New-ApError -Id 'ApExternalError' -Message 'network down') } -ModuleName Autopilot
    $r = Invoke-Queue @{ Json = $true }
    $r.Code | Should -Be 2
    $r.Out.Count | Should -Be 0
    Test-Path (Join-Path (Get-ApPaths).Runs 'current') | Should -BeFalse
    Test-Path (Get-ApPaths).Runs | Should -BeFalse
  }

  It 'exits 2 with the error on stderr and nothing on stdout when a snapshot fails' {
    Mock Get-ApRepoSnapshot { throw (New-ApError -Id 'ApExternalError' -Message 'gh repo view o/r exited 4: not signed in') } -ModuleName Autopilot
    foreach ($args_ in @{ Json = $true }, @{ Json = $true; Phase = 'plan' }, @{}) {
      $r = Invoke-Queue $args_
      $r.Code | Should -Be 2
      $r.Out.Count | Should -Be 0
      $r.Err.Count | Should -BeGreaterThan 0
      ($r.Err | Out-String) | Should -Match 'not signed in'
    }
    Test-Path (Join-Path (Get-ApPaths).Runs 'current') | Should -BeFalse
  }
}

Describe 'autopilot queue wiring' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: UTC`nrepos: []`n"
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'dispatches queue --json --phase plan' {
    $all = @(Invoke-ApCli -Command queue -Arguments @('--json', '--phase', 'plan') 6>&1)
    ($all | Where-Object { $_ -is [int] }) | Should -Be 0
    $j = ([string]($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] }).MessageData) | ConvertFrom-Json
    $j.phase | Should -Be 'plan'
  }
  It 'rejects an unknown argument with exit 1' {
    Invoke-ApCli -Command queue -Arguments @('--bogus') 2>$null | Should -Be 1
  }
}
