BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Plan-Comment($Stories, [string]$At) {
    $y = "stories:`n"
    foreach ($s in $Stories) { $y += "  - id: $($s.id)`n    title: t`n    priority: p1`n    size: s`n    touch: [$($s.touch -join ', ')]`n" }
    @{ Body = "<!-- autopilot:plan -->`n``````yaml`n$y``````"; Author = 'bot'; CreatedAt = $At; NoteAttrs = @{} }
  }
  function script:Issue([int]$N, $Comments, [string[]]$Labels = @('agent', 'agent:planned')) { @{ Number = $N; Labels = $Labels; CreatedAt = '2026-12-01T09:00:00Z'; Comments = @($Comments) } }
  function script:Spr([int]$N, [int]$Issue, [string]$Id, [string]$State, [bool]$Draft = $false, [string]$At = '2026-12-02T00:00:00Z') {
    @{ Number = $N; Issue = $Issue; StoryId = $Id; State = $State; IsDraft = $Draft; HeadRef = "agent/issue-$Issue-$Id"; CreatedAt = $At; Files = @() }
  }
  function script:Set-Snap($Issues, $StoryPrs) {
    $s = @{ Repo = 'o/r'; RegistryText = "features: []`n"; RepoFiles = [string[]]@('src/a.ts', 'src/b.ts'); Issues = @($Issues); StoryPrs = @($StoryPrs); PullRequests = @() }
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith ({ $s }.GetNewClosure())
  }
  $script:two = @(@{ id = 's1'; touch = @('src/a.ts') }, @{ id = 's2'; touch = @('src/b.ts') })
  function script:Calls { @(Get-Variable -Name calls -Scope Script -ValueOnly -ErrorAction SilentlyContinue) }
}

Describe 'Invoke-ApSweepCommand' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'comments, unlabels and closes an issue whose stories are all merged' {
    Set-Snap @(Issue 5 @(Plan-Comment $script:two '2026-12-01T00:05:00Z')) @((Spr 11 5 's1' 'merged'), (Spr 12 5 's2' 'merged'))
    @(Invoke-ApSweepCommand -Repo 'o/r' 6>$null)[-1] | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Arguments[1] -eq 'close' -and $Arguments[2] -eq '5' -and $Arguments -contains '--comment' -and
      $Arguments[-1] -match '^<!-- autopilot:note -->\r?\nAll stories merged: #11, #12$'
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'issue edit 5 --repo o/r --remove-label agent:planned' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 2 -Exactly
  }
  It 'exits 2 but has closed the issue when the label removal fails after the close' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'boom' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains '--remove-label' }
    Set-Snap @(Issue 5 @(Plan-Comment $script:two '2026-12-01T00:05:00Z')) @((Spr 11 5 's1' 'merged'), (Spr 12 5 's2' 'merged'))
    @(Invoke-ApSweepCommand -Repo 'o/r' 2>$null 6>$null)[-1] | Should -Be 2
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments[1] -eq 'close' -and $Arguments[2] -eq '5' }
  }
  It 'keeps sweeping after one issue fails and exits 2' {
    $plan = Plan-Comment $script:two '2026-12-01T00:05:00Z'
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'boom' } } -ModuleName Autopilot -ParameterFilter { $Arguments[2] -eq '5' }
    Set-Snap @((Issue 5 @($plan)), (Issue 6 @($plan))) @((Spr 11 5 's1' 'merged'), (Spr 12 5 's2' 'merged'), (Spr 21 6 's1' 'merged'), (Spr 22 6 's2' 'merged'))
    $all = @(Invoke-ApSweepCommand -Repo 'o/r' 2>&1 6>$null)
    $all[-1] | Should -Be 2
    @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 1
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments[1] -eq 'close' -and $Arguments[2] -eq '6' }
  }
  It 'leaves an issue with only one of two stories merged' {
    Set-Snap @(Issue 5 @(Plan-Comment $script:two '2026-12-01T00:05:00Z')) @((Spr 11 5 's1' 'merged'), (Spr 12 5 's2' 'open'))
    Invoke-ApSweepCommand 6>$null | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0
  }
  It 'leaves an issue whose plan is invalid' {
    $bad = Plan-Comment @(@{ id = 's1'; touch = @('src/nope/x.ts') }) '2026-12-01T00:05:00Z'
    Set-Snap @(Issue 5 @($bad)) @((Spr 11 5 's1' 'merged'))
    Invoke-ApSweepCommand 6>$null | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0
  }
  It 'closes a draft story PR whose story is missing from a newer plan' {
    $old = Plan-Comment $script:two '2026-12-01T00:05:00Z'
    $new = Plan-Comment @($script:two[0]) '2026-12-03T00:00:00Z'
    Set-Snap @(Issue 5 @($old, $new)) @((Spr 12 5 's2' 'open' $true))
    Invoke-ApSweepCommand 6>$null | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'pr' -and $Arguments[1] -eq 'close' -and $Arguments[2] -eq '12' }
  }
  It 'closes a draft story PR whose touch changed in the newer plan' {
    $old = Plan-Comment $script:two '2026-12-01T00:05:00Z'
    $new = Plan-Comment @($script:two[0], @{ id = 's2'; touch = @('src/a.ts') }) '2026-12-03T00:00:00Z'
    Set-Snap @(Issue 5 @($old, $new)) @((Spr 12 5 's2' 'open' $true))
    Invoke-ApSweepCommand 6>$null | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments[1] -eq 'close' -and $Arguments[2] -eq '12' }
  }
  It 'leaves the draft when s2 is unchanged in the newer plan' {
    $old = Plan-Comment $script:two '2026-12-01T00:05:00Z'
    $new = Plan-Comment $script:two '2026-12-03T00:00:00Z'
    Set-Snap @(Issue 5 @($old, $new)) @((Spr 12 5 's2' 'open' $true))
    Invoke-ApSweepCommand 6>$null | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0
  }
  It 'leaves a ready (non-draft) story PR and a draft newer than the plan' {
    $new = Plan-Comment @($script:two[0]) '2026-12-03T00:00:00Z'
    Set-Snap @(Issue 5 @($new)) @((Spr 12 5 's2' 'open' $false), (Spr 13 5 's3' 'open' $true '2026-12-04T00:00:00Z'))
    Invoke-ApSweepCommand 6>$null | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0
  }
  It 'never removes agent:replan' {
    $old = Plan-Comment $script:two '2026-12-01T00:05:00Z'
    $new = Plan-Comment @($script:two[0]) '2026-12-03T00:00:00Z'
    Set-Snap @((Issue 5 @($old, $new) @('agent', 'agent:planned', 'agent:replan')), (Issue 6 @(Plan-Comment $script:two '2026-12-01T00:05:00Z') @('agent', 'agent:planned', 'agent:replan'))) @((Spr 12 5 's2' 'open' $true), (Spr 21 6 's1' 'merged'), (Spr 22 6 's2' 'merged'))
    Invoke-ApSweepCommand 6>$null | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'agent:replan' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 3 -Exactly
  }
  It 'exits 2 when a gh call fails' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'boom' } } -ModuleName Autopilot
    Set-Snap @(Issue 5 @(Plan-Comment $script:two '2026-12-01T00:05:00Z')) @((Spr 11 5 's1' 'merged'), (Spr 12 5 's2' 'merged'))
    @(Invoke-ApSweepCommand 2>$null 6>$null)[-1] | Should -Be 2
  }
  It 'is wired into the CLI' {
    Set-Snap @() @()
    @(Invoke-ApCli -Command sweep -Arguments @() 6>$null)[-1] | Should -Be 0
    @(Invoke-ApCli -Command sweep -Arguments @('--bogus') 2>$null 6>$null)[-1] | Should -Be 1
  }
}

Describe 'Invoke-ApSweepCommand worktree clean-up' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n  - name: o/s`n"
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith { @{ Repo = $Repo; RegistryText = "features: []`n"; RepoFiles = [string[]]@(); Issues = @(); StoryPrs = @(); PullRequests = @() } }
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'calls Remove-ApWorktrees for each repo with its snapshot' {
    Mock Remove-ApWorktrees { @() } -ModuleName Autopilot
    @(Invoke-ApSweepCommand 6>$null)[-1] | Should -Be 0
    Should -Invoke Remove-ApWorktrees -ModuleName Autopilot -Times 2 -Exactly
    Should -Invoke Remove-ApWorktrees -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Snapshot.Repo -eq 'o/r' -and $Workspace -eq '/ws' }
  }
  It 'reports a clean-up failure on stderr, exits 2 and still sweeps the next repo' {
    Mock Remove-ApWorktrees { throw 'disk on fire Bearer abcdefghijklmnopqrstuvwxyz0123' } -ModuleName Autopilot -ParameterFilter { $Snapshot.Repo -eq 'o/r' }
    Mock Remove-ApWorktrees { @() } -ModuleName Autopilot -ParameterFilter { $Snapshot.Repo -ne 'o/r' }
    $all = @(Invoke-ApSweepCommand 2>&1 6>$null)
    $all[-1] | Should -Be 2
    $err = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    $err.Count | Should -Be 1
    [string]$err[0] | Should -Match 'o/r'
    [string]$err[0] | Should -Not -Match 'abcdefghijkl'
    Should -Invoke Remove-ApWorktrees -ModuleName Autopilot -Times 2 -Exactly
  }
}
