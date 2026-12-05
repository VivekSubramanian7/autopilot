BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Plan-Comment($Stories) {
    $y = "stories:`n"
    foreach ($s in $Stories) { $y += "  - id: $($s.id)`n    title: t`n    priority: p1`n    size: s`n    touch: [$($s.touch -join ', ')]`n" }
    @{ Body = "<!-- autopilot:plan -->`n``````yaml`n$y``````"; Author = 'bot'; CreatedAt = '2026-12-01T00:05:00Z'; NoteAttrs = @{} }
  }
  function script:Issue([int]$N, $Stories) { @{ Number = $N; Labels = @('agent', 'agent:planned'); CreatedAt = '2026-12-01T09:00:00Z'; Comments = @(Plan-Comment $Stories) } }
  function script:Story-Pr([int]$N, [int]$Issue, [string]$Id, [string[]]$Files, [bool]$Draft = $false) {
    @{ Number = $N; Title = 't'; Body = "Autopilot-Story: #$Issue/$Id"; HeadRef = "agent/issue-$Issue-$Id"; IsDraft = $Draft; Labels = @(); Comments = @(); Files = @($Files | ForEach-Object { @{ Path = $_ } }) }
  }
  function script:Run-Scope() {
    $all = @(Invoke-ApScopeCommand -Repo 'o/r' -Pr 7 2>&1 6>&1)
    @{ Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1); Err = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) }
  }
}

Describe 'Invoke-ApScopeCommand' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    $script:issues = @((Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })), (Issue 2 @(@{ id = 's1'; touch = @('src/c.ts') })))
    $script:prs = @((Story-Pr 7 1 's1' @('src/a.ts')), (Story-Pr 8 2 's1' @('src/c.ts')))
    $script:storyPrs = @(
      @{ Number = 7; Issue = 1; StoryId = 's1'; State = 'open'; IsDraft = $false; HeadRef = 'agent/issue-1-s1'; Files = @('src/a.ts') }
      @{ Number = 8; Issue = 2; StoryId = 's1'; State = 'open'; IsDraft = $false; HeadRef = 'agent/issue-2-s1'; Files = @('src/c.ts') })
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith {
      @{ Repo = 'o/r'; RegistryText = "features: []`n"; RepoFiles = [string[]]@('src/a.ts', 'src/b.ts', 'src/c.ts'); Issues = $script:issues; PullRequests = $script:prs; StoryPrs = $script:storyPrs }
    }
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'exits 0 and posts nothing when inside' {
    (Run-Scope).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0
  }
  It 'posts one widen note and exits 0 for a free outside file' {
    $script:prs[0].Files = @(@{ Path = 'src/a.ts' }, @{ Path = 'src/b.ts' })
    (Run-Scope).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter {
      $Arguments[0] -eq 'pr' -and $Arguments[1] -eq 'comment' -and $Arguments[2] -eq '7' -and
      ($Arguments -join ' ') -match [regex]::Escape('<!-- autopilot:note story=s1 widen=src/b.ts -->')
    }
  }
  It 'labels the issue, notes the issue, then sends the PR back to draft and exits 4 on a clash' {
    $script:prs[0].Files = @(@{ Path = 'src/a.ts' }, @{ Path = 'src/c.ts' })
    (Run-Scope).Code | Should -Be 4
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'issue edit 1 --repo o/r --add-label agent:replan' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Arguments[0] -eq 'issue' -and $Arguments[1] -eq 'comment' -and $Arguments[2] -eq '1' -and
      $Arguments[-1] -match '^<!-- autopilot:note story=s1 clash=2/s1 -->'
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -eq 'pr ready --undo 7 --repo o/r' }
  }
  It 'leaves the PR ready when labelling the issue fails' {
    $script:prs[0].Files = @(@{ Path = 'src/a.ts' }, @{ Path = 'src/c.ts' })
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'boom' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains '--add-label' }
    (Run-Scope).Code | Should -Be 2
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments[1] -eq 'ready' }
  }
  It 'is safe to re-run: no second note, no ready --undo on a PR that is already a draft' {
    $script:prs[0].Files = @(@{ Path = 'src/a.ts' }, @{ Path = 'src/c.ts' })
    $script:prs[0].IsDraft = $true
    $script:issues[0].Comments += @(@{ Body = '<!-- autopilot:note story=s1 clash=2/s1 -->'; CreatedAt = '2026-12-02T00:00:00Z'; NoteAttrs = @{ story = 's1'; clash = '2/s1' } })
    (Run-Scope).Code | Should -Be 4
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains '--add-label' }
  }
  It 'refuses (exit 1, nothing posted) a PR whose story line is not backed by its head: <Why>' -ForEach @(
    @{ Why = 'a fork on the story branch name'; Head = 'agent/issue-1-s1'; Fork = $true }
    @{ Why = 'a same-repo PR on another branch'; Head = 'feature/x'; Fork = $false }
  ) {
    $script:prs[0].HeadRef = $Head
    $script:prs[0].IsCrossRepository = $Fork
    $r = Run-Scope
    $r.Code | Should -Be 1
    ($r.Err -join ' ') | Should -Match 'not a story PR'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0
  }
  It 'does not count a fork PR claiming another story as in flight, so no clash is raised' {
    $fork = Story-Pr 9 2 's1' @('src/c.ts')
    $fork.IsCrossRepository = $true
    $script:prs = @($script:prs[0], $fork)
    $script:storyPrs = @($script:storyPrs[0])
    $script:prs[0].Files = @(@{ Path = 'src/a.ts' }, @{ Path = 'src/c.ts' })
    $script:issues = @($script:issues[0])
    (Run-Scope).Code | Should -Be 0   # widened, not a clash
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments[1] -eq 'ready' -or $Arguments -contains '--add-label' }
  }
  It 'is wired into the CLI' {
    @(Invoke-ApCli -Command scope -Arguments @('--repo', 'o/r', '--pr', '7') 6>$null)[-1] | Should -Be 0
    @(Invoke-ApCli -Command scope -Arguments @('--repo', 'o/r', '--pr', 'x') 2>$null 6>$null)[-1] | Should -Be 1
  }
}
