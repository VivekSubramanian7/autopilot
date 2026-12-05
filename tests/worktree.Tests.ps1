BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }

Describe 'Get-ApWorktreePath' {
  It 'maps a branch with slashes to dashes under .wt' {
    Get-ApWorktreePath -Workspace '/ws' -Repo 'owner/repo' -Branch 'agent/issue-12-s1' | Should -Be (Join-Path '/ws' 'owner__repo/.wt/agent-issue-12-s1')
  }
  It 'replaces backslashes too' {
    Get-ApWorktreePath -Workspace '/ws' -Repo 'owner/repo' -Branch 'a\b/c' | Should -Be (Join-Path '/ws' 'owner__repo/.wt/a-b-c')
  }
  It 'refuses <_>' -ForEach '../x', 'a/../b', '..', '/etc/passwd', 'C:\x', '\\host\share', '', '  ' {
    { Get-ApWorktreePath -Workspace '/ws' -Repo 'owner/repo' -Branch $_ } | Should -Throw
  }
}

Describe 'Get-ApItemBranch' {
  BeforeAll {
    $script:cfg = Get-ApDefaultConfig
    $script:cfg.repos = @(@{ name = 'o/r' })
  }
  It 'names a story branch from the prefix, issue and story id' {
    Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'story'; Number = 12; StoryId = 's1' } -Config $script:cfg -RunId 'r1' | Should -Be 'agent/issue-12-s1'
  }
  It 'honours a per-repo branch prefix' {
    $c = Get-ApDefaultConfig
    $c.repos = @(@{ name = 'o/r'; jobs = @{ issues_to_prs = @{ branch_prefix = 'bot/' } } })
    Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'story'; Number = 12; StoryId = 's1' } -Config $c -RunId 'r1' | Should -Be 'bot/issue-12-s1'
  }
  It 'uses the head ref of a PR' {
    Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'pr'; Number = 7; HeadRef = 'feature/x' } -Config $script:cfg -RunId 'r1' | Should -Be 'feature/x'
  }
  It 'throws for a PR without a head ref' {
    { Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'pr'; Number = 7 } -Config $script:cfg -RunId 'r1' } | Should -Throw
  }
  It 'gives a plan item a detached folder name, in the .wt folder' {
    $b = Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'issue'; Number = 3; Index = 2; Jobs = @('plan_issue') } -Config $script:cfg -RunId '20261204-120000'
    $b | Should -Be '_detached-20261204-120000-2'
    Get-ApWorktreePath -Workspace '/ws' -Repo 'o/r' -Branch $b | Should -Be (Join-Path '/ws' 'o__r/.wt/_detached-20261204-120000-2')
  }
}

Describe 'Get-ApItemFolder' {
  BeforeAll {
    $script:cfg = Get-ApDefaultConfig
    $script:cfg.repos = @(@{ name = 'o/r' })
    function script:Folder($Item) { Get-ApWorktreePath -Workspace '/ws' -Repo 'o/r' -Branch (Get-ApItemFolder -Item $Item -Config $script:cfg -RunId 'r1') }
  }
  It 'puts every non-story PR in pr-<n>, while Get-ApItemBranch keeps the real head ref' {
    $pr = @{ Repo = 'o/r'; Kind = 'pr'; Number = 7; HeadRef = 'feature/x'; StoryId = $null }
    Folder $pr | Should -Be (Join-Path '/ws' 'o__r/.wt/pr-7')
    Get-ApItemBranch -Item $pr -Config $script:cfg -RunId 'r1' | Should -Be 'feature/x'
  }
  It 'gives two fork PRs on the same head ref different folders' {
    (Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 7; HeadRef = 'patch-1' }) | Should -Not -Be (Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 8; HeadRef = 'patch-1' })
  }
  It 'does not let a fork PR named like a story branch collide with the story folder' {
    $fork = @{ Repo = 'o/r'; Kind = 'pr'; Number = 9; HeadRef = 'agent/issue-12-s1'; StoryId = $null }
    $story = @{ Repo = 'o/r'; Kind = 'story'; Number = 12; StoryId = 's1' }
    Folder $fork | Should -Not -Be (Folder $story)
    Folder $story | Should -Be (Join-Path '/ws' 'o__r/.wt/agent-issue-12-s1')
  }
  It 'keeps the story folder for a same-repo story PR on exactly its story branch' {
    Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 40; HeadRef = 'agent/issue-12-s1'; StoryId = 's1'; StoryIssue = 12; IsFork = $false } | Should -Be (Join-Path '/ws' 'o__r/.wt/agent-issue-12-s1')
  }
  It 'puts a fork PR in fork-pr-<n>, even one that carries a story id and a story-shaped head ref' {
    Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 9; HeadRef = 'agent/issue-12-s1'; StoryId = 's1'; StoryIssue = 12; IsFork = $true } | Should -Be (Join-Path '/ws' 'o__r/.wt/fork-pr-9')
    Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 9; HeadRef = 'patch-1'; IsFork = $true } | Should -Be (Join-Path '/ws' 'o__r/.wt/fork-pr-9')
  }
  It 'falls back to pr-<n> for a story id the item cannot back: <Why>' -ForEach @(
    @{ Why = 'no fork flag (an older queue file)'; Item = @{ StoryId = 's1'; StoryIssue = 12; HeadRef = 'agent/issue-12-s1' } }
    @{ Why = 'no story issue'; Item = @{ StoryId = 's1'; IsFork = $false; HeadRef = 'agent/issue-12-s1' } }
    @{ Why = 'head ref is another branch'; Item = @{ StoryId = 's1'; StoryIssue = 12; IsFork = $false; HeadRef = 'agent-issue-12-s1' } }
    @{ Why = 'head ref names another issue'; Item = @{ StoryId = 's1'; StoryIssue = 13; IsFork = $false; HeadRef = 'agent/issue-12-s1' } }
  ) {
    $i = @{ Repo = 'o/r'; Kind = 'pr'; Number = 40 } + $Item
    Folder $i | Should -Be (Join-Path '/ws' 'o__r/.wt/pr-40')
  }
  It 'keeps the detached folder for plan and audit items' {
    Folder @{ Repo = 'o/r'; Kind = 'issue'; Number = 3; Index = 2 } | Should -Be (Join-Path '/ws' 'o__r/.wt/_detached-r1-2')
  }
}

Describe 'Resolve-ApItemWorktree' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, $script:ws | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    $script:runDir = Join-Path (Get-ApPaths).Runs 'r1'
    New-Item -ItemType Directory -Path $script:runDir | Out-Null
    function script:Write-Queue([string]$Phase, $Items) {
      Set-Content (Join-Path $script:runDir "queue-$Phase.json") (ConvertTo-Json @{ runId = 'r1'; phase = $Phase; items = @($Items) } -Depth 5)
    }
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'accepts a worktree inside a workspace that lives under TestDrive (a /var symlink on macOS)' {
    $wt = Join-Path $script:ws 'o__r/.wt/pr-7'
    New-Item -ItemType Directory -Path $wt -Force | Out-Null
    Write-Queue 'work' @{ index = 2; worktree = $wt }
    Resolve-ApItemWorktree -RunId r1 -Index 2 | Should -Be (Resolve-ApRealPath $wt)
  }
  It 'looks in queue-plan.json when the index is not in queue-work.json' {
    $wt = Join-Path $script:ws 'o__r/.wt/_detached-r1-1'
    New-Item -ItemType Directory -Path $wt -Force | Out-Null
    Write-Queue 'work' @{ index = 2; worktree = (Join-Path $script:ws 'nope') }
    Write-Queue 'plan' @{ index = 1; worktree = $wt }
    Resolve-ApItemWorktree -RunId r1 -Index 1 | Should -Be (Resolve-ApRealPath $wt)
  }
  It 'refuses a worktree outside the workspace' {
    $out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $out | Out-Null
    Write-Queue 'work' @{ index = 1; worktree = $out }
    { Resolve-ApItemWorktree -RunId r1 -Index 1 } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'refuses a ".." escape' {
    $out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $out | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:ws 'o__r') | Out-Null
    Write-Queue 'work' @{ index = 1; worktree = (Join-Path $script:ws "o__r/../../$(Split-Path $out -Leaf)") }
    { Resolve-ApItemWorktree -RunId r1 -Index 1 } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'refuses a symlink inside the workspace that points outside it' -Skip:($IsWindows) {
    $out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $out, (Join-Path $script:ws 'o__r/.wt') -Force | Out-Null
    $link = Join-Path $script:ws 'o__r/.wt/pr-9'
    New-Item -ItemType SymbolicLink -Path $link -Target $out | Out-Null
    Write-Queue 'work' @{ index = 1; worktree = $link }
    { Resolve-ApItemWorktree -RunId r1 -Index 1 } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'refuses the workspace itself and a worktree that does not exist' {
    Write-Queue 'work' @(@{ index = 1; worktree = $script:ws }, @{ index = 2; worktree = (Join-Path $script:ws 'gone') })
    { Resolve-ApItemWorktree -RunId r1 -Index 1 } | Should -Throw -ErrorId 'ApWorktreeError'
    { Resolve-ApItemWorktree -RunId r1 -Index 2 } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'throws for an unknown item and a bad run id' {
    Write-Queue 'work' @{ index = 1; worktree = $script:ws }
    { Resolve-ApItemWorktree -RunId r1 -Index 9 } | Should -Throw -ErrorId 'ApStateError'
    { Resolve-ApItemWorktree -RunId '../x' -Index 1 } | Should -Throw -ErrorId 'ApStateError'
  }
}

Describe 'Resolve-ApRealPath' {
  It 'follows symlinks component by component when /bin/realpath is not used' -Skip:($IsWindows) {
    $real = Join-Path $TestDrive 'real/sub'
    New-Item -ItemType Directory -Path $real -Force | Out-Null
    New-Item -ItemType SymbolicLink -Path (Join-Path $TestDrive 'link') -Target (Join-Path $TestDrive 'real') | Out-Null
    $viaLink = Join-Path $TestDrive 'link/sub'
    (Resolve-ApPathManual $viaLink) | Should -Be (Resolve-ApPathManual $real)
    (Resolve-ApPathManual $viaLink) | Should -Be (Resolve-ApRealPath $real)
  }
}

Describe 'Remove-ApWorktrees' {
  BeforeEach {
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:clone = Join-Path $script:ws 'o__r'
    $script:now = [DateTimeOffset]::Parse('2026-12-10T12:00:00Z')
    foreach ($f in 'agent-issue-1-s1', 'agent-issue-2-s1', 'feature-x', '_detached-r1-1', 'pr-30', 'fork-pr-31') {
      New-Item -ItemType Directory -Path (Join-Path $script:clone ".wt/$f") -Force | Out-Null
      (Get-Item (Join-Path $script:clone ".wt/$f")).LastWriteTimeUtc = $script:now.UtcDateTime.AddHours(-2)
      # The admin dir git keeps in the clone, with its back-pointer to the worktree's .git.
      $admin = Join-Path $script:clone ".git/worktrees/$f"
      New-Item -ItemType Directory -Path $admin -Force | Out-Null
      Set-Content (Join-Path $admin 'gitdir') (Join-Path (Resolve-ApPathManual (Join-Path $script:clone ".wt/$f")) '.git')
      Set-Content (Join-Path $admin 'commondir') '../..'
    }
    $list = @(
      "worktree $script:clone`nHEAD aaa`nbranch refs/heads/main`n"
      "worktree $script:clone/.wt/agent-issue-1-s1`nHEAD bbb`nbranch refs/heads/agent/issue-1-s1`n"
      "worktree $script:clone/.wt/agent-issue-2-s1`nHEAD ccc`nbranch refs/heads/agent/issue-2-s1`n"
      "worktree $script:clone/.wt/feature-x`nHEAD ddd`nbranch refs/heads/feature/x`n"
      "worktree $script:clone/.wt/_detached-r1-1`nHEAD eee`ndetached`n"
      "worktree $script:clone/.wt/pr-30`nHEAD fff`ndetached`n"
      "worktree $script:clone/.wt/fork-pr-31`nHEAD 999`ndetached`n"
    ) -join "`n"
    $script:listOut = $list
    Mock Get-ApDockerContext { @{ Name = 'colima'; Socket = '/s'; Env = @{ DOCKER_HOST = 'unix:///s' } } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    $lo = $list
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = $lo; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'list' }
    function script:Snap($Extra = @{}) {
      $s = @{ Repo = 'o/r'; PullRequests = @(); MergedSince = @(); StoryPrs = @() }
      foreach ($k in $Extra.Keys) { $s[$k] = $Extra[$k] }
      $s
    }
  }

  It 'removes the worktree of a merged story PR and keeps one with an open PR' {
    $snap = Snap @{
      StoryPrs     = @(@{ Number = 11; Issue = 1; StoryId = 's1'; State = 'merged'; HeadRef = 'agent/issue-1-s1' }, @{ Number = 12; Issue = 2; StoryId = 's1'; State = 'open'; HeadRef = 'agent/issue-2-s1' })
      PullRequests = @(@{ Number = 12; HeadRef = 'agent/issue-2-s1'; IsCrossRepository = $false })
    }
    $removed = @(Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws)
    $removed | Should -Be @("$script:clone/.wt/agent-issue-1-s1")
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'git' -and ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree remove --force *agent-issue-1-s1' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'remove' -and $Arguments[-1] -like '*agent-issue-2-s1' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'git' -and ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree prune' }
  }
  It 'removes the worktree of a branch whose PR merged recently, and a pr-<n> or fork-pr-<n> folder whose PR number merged' {
    $snap = Snap @{ MergedSince = @(@{ Number = 5; HeadRef = 'feature/x'; MergedAt = '2026-12-10T00:00:00Z' }, @{ Number = 30; HeadRef = 'patch-1'; MergedAt = '2026-12-10T00:00:00Z' },
        @{ Number = 31; HeadRef = 'patch-2'; MergedAt = '2026-12-10T00:00:00Z' }) }
    $removed = @(Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws)
    $removed | Should -Contain "$script:clone/.wt/feature-x"
    $removed | Should -Contain "$script:clone/.wt/pr-30"
    $removed | Should -Contain "$script:clone/.wt/fork-pr-31"
    $removed.Count | Should -Be 3
  }
  It 'does not remove a story worktree for a merged or closed fork PR on a story-named head' {
    $snap = Snap @{ MergedSince = @(@{ Number = 70; HeadRef = 'agent/issue-1-s1'; IsCrossRepository = $true; MergedAt = '2026-12-10T00:00:00Z' }) }
    @(Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws).Count | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'remove' }
    # The same PR from this repo does finish it.
    $snap.MergedSince[0].IsCrossRepository = $false
    @(Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws) | Should -Be @("$script:clone/.wt/agent-issue-1-s1")
  }
  It 'removes a worktree whose PR was closed without merging' {
    $snap = Snap @{ StoryPrs = @(@{ Number = 12; Issue = 2; StoryId = 's1'; State = 'closed'; HeadRef = 'agent/issue-2-s1' }) }
    @(Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws) | Should -Be @("$script:clone/.wt/agent-issue-2-s1")
  }
  It 'removes a detached worktree older than a day, and any worktree untouched for more than 7 days' {
    (Get-Item "$script:clone/.wt/_detached-r1-1").LastWriteTimeUtc = $script:now.UtcDateTime.AddHours(-25)
    (Get-Item "$script:clone/.wt/feature-x").LastWriteTimeUtc = $script:now.UtcDateTime.AddDays(-8)
    (Get-Item "$script:clone/.wt/agent-issue-2-s1").LastWriteTimeUtc = $script:now.UtcDateTime.AddDays(-6)
    $removed = @(Remove-ApWorktrees -Snapshot (Snap) -Now $script:now -Workspace $script:ws)
    @($removed | ForEach-Object { Split-Path $_ -Leaf } | Sort-Object) | Should -Be @('_detached-r1-1', 'feature-x')
  }
  It 'keeps an idle worktree with uncommitted changes and reports it on stderr, but still removes a clean idle one' {
    (Get-Item "$script:clone/.wt/feature-x").LastWriteTimeUtc = $script:now.UtcDateTime.AddDays(-8)
    (Get-Item "$script:clone/.wt/agent-issue-2-s1").LastWriteTimeUtc = $script:now.UtcDateTime.AddDays(-8)
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = " M a.txt`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'status' -and $Arguments[1] -like '*feature-x' }
    $all = @(Remove-ApWorktrees -Snapshot (Snap) -Now $script:now -Workspace $script:ws 2>&1)
    @($all | Where-Object { $_ -is [string] } | ForEach-Object { Split-Path $_ -Leaf }) | Should -Be @('agent-issue-2-s1')
    @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ }) -join ' ' | Should -Match 'kept idle worktree .*feature-x'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/.git/worktrees/feature-x --work-tree=*feature-x -c core.fsmonitor=false -c core.hooksPath=/dev/null -c submodule.recurse=false -c diff.ignoreSubmodules=all status --porcelain --ignore-submodules=all' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'remove' -and $Arguments[-1] -like '*feature-x' }
  }
  It 'keeps an idle worktree it cannot verify, reports it on stderr, and runs no git status in it' {
    (Get-Item "$script:clone/.wt/feature-x").LastWriteTimeUtc = $script:now.UtcDateTime.AddDays(-8)
    Remove-Item "$script:clone/.git/worktrees/feature-x" -Recurse -Force
    $all = @(Remove-ApWorktrees -Snapshot (Snap) -Now $script:now -Workspace $script:ws 2>&1)
    @($all | Where-Object { $_ -is [string] }).Count | Should -Be 0
    @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ }) -join ' ' | Should -Match 'kept idle worktree .*feature-x.*cannot be verified'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'status' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'remove' }
  }
  It 'verifies an idle worktree through a relative back-pointer, and keeps one that two admin dirs claim' {
    foreach ($f in 'feature-x', 'agent-issue-2-s1') { (Get-Item "$script:clone/.wt/$f").LastWriteTimeUtc = $script:now.UtcDateTime.AddDays(-8) }
    Set-Content "$script:clone/.git/worktrees/feature-x/gitdir" '../../../.wt/feature-x/.git'
    New-Item -ItemType Directory -Path "$script:clone/.git/worktrees/agent-issue-2-s1-1" | Out-Null
    Set-Content "$script:clone/.git/worktrees/agent-issue-2-s1-1/gitdir" '../../../.wt/agent-issue-2-s1/.git'
    $all = @(Remove-ApWorktrees -Snapshot (Snap) -Now $script:now -Workspace $script:ws 2>&1)
    @($all | Where-Object { $_ -is [string] } | ForEach-Object { Split-Path $_ -Leaf }) | Should -Be @('feature-x')
    @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ }) -join ' ' | Should -Match 'agent-issue-2-s1.*cannot be verified'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'status' -and $Arguments -contains '--ignore-submodules=all' -and $Arguments -contains 'submodule.recurse=false' }
  }
  It 'still force-removes a dirty worktree whose PR is merged' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = " M a.txt`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'status' }
    $snap = Snap @{ MergedSince = @(@{ Number = 5; HeadRef = 'feature/x' }) }
    @(Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws).Count | Should -Be 1
  }
  It 'keeps everything that is recent, open and not merged' {
    @(Remove-ApWorktrees -Snapshot (Snap) -Now $script:now -Workspace $script:ws).Count | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'remove' }
  }
  It 'removes the containers labelled with the worktree folder, before the worktree' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = "abc123`ndef456`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Name -eq 'docker' -and $Arguments -contains 'ps' }
    $snap = Snap @{ StoryPrs = @(@{ Number = 11; Issue = 1; StoryId = 's1'; State = 'merged'; HeadRef = 'agent/issue-1-s1' }) }
    Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'docker' -and ($Arguments -join ' ') -eq 'ps -aq --filter label=autopilot.worktree=agent-issue-1-s1' -and $Environment['DOCKER_HOST'] -eq 'unix:///s'
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'docker' -and ($Arguments -join ' ') -eq 'rm -f abc123 def456' -and $Environment['DOCKER_HOST'] -eq 'unix:///s'
    }
  }
  It 'does not call docker rm when there are no containers' {
    $snap = Snap @{ StoryPrs = @(@{ Number = 11; Issue = 1; StoryId = 's1'; State = 'merged'; HeadRef = 'agent/issue-1-s1' }) }
    Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'docker' -and $Arguments -contains 'rm' }
  }
  It 'keeps a worktree whose containers could not be listed, removes the others, and throws at the end' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'cannot connect' } } -ModuleName Autopilot -ParameterFilter { $Name -eq 'docker' -and $Arguments -contains 'ps' -and $Arguments[-1] -like '*agent-issue-1-s1' }
    $snap = Snap @{ MergedSince = @(@{ Number = 5; HeadRef = 'feature/x' }, @{ Number = 6; HeadRef = 'agent/issue-1-s1' }) }
    { Remove-ApWorktrees -Snapshot $snap -Now $script:now -Workspace $script:ws } | Should -Throw -ErrorId 'ApWorktreeError'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'remove' -and $Arguments[-1] -like '*feature-x' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'remove' -and $Arguments[-1] -like '*agent-issue-1-s1' }
  }
  It 'does nothing when the repo has no clone' {
    Remove-Item $script:clone -Recurse -Force
    @(Remove-ApWorktrees -Snapshot (Snap) -Now $script:now -Workspace $script:ws).Count | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0
  }
}

Describe 'C1: host git on the main clone (real git)' {
  BeforeEach {
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:clone = Join-Path $script:ws 'o__r'
    New-Item -ItemType Directory -Path $script:clone -Force | Out-Null
    & git -C $script:clone init -q -b main 2>&1 | Out-Null
  }
  It 'gives --git-dir=<clone>/.git for a clone whose .git is a real folder' {
    Get-ApCloneGit $script:clone | Should -Be @("--git-dir=$(Join-Path $script:clone '.git')")
  }
  It 'refuses a clone whose .git/commondir points elsewhere' {
    Set-Content (Join-Path $script:clone '.git/commondir') '../.wt/x/evil'
    { Get-ApCloneGit $script:clone } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'refuses a clone whose .git is a file (gitdir:)' {
    $real = Join-Path $script:ws 'elsewhere.git'
    Move-Item (Join-Path $script:clone '.git') $real
    Set-Content (Join-Path $script:clone '.git') "gitdir: $real"
    { Get-ApCloneGit $script:clone } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'refuses a clone whose .git is a symbolic link' -Skip:($IsWindows) {
    $real = Join-Path $script:ws 'elsewhere.git'
    Move-Item (Join-Path $script:clone '.git') $real
    New-Item -ItemType SymbolicLink -Path (Join-Path $script:clone '.git') -Target $real | Out-Null
    { Get-ApCloneGit $script:clone } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'refuses a clone folder that is itself a symbolic link, or is missing' -Skip:($IsWindows) {
    $link = Join-Path $script:ws 'o__s'
    New-Item -ItemType SymbolicLink -Path $link -Target $script:clone | Out-Null
    { Get-ApCloneGit $link } | Should -Throw -ErrorId 'ApWorktreeError'
    { Get-ApCloneGit (Join-Path $script:ws 'nope') } | Should -Throw -ErrorId 'ApWorktreeError'
  }
  It 'sweep runs worktree list, remove and prune with --git-dir and the hardened clean environment, never -C' {
    $wt = Join-Path $script:clone '.wt/feature-x'
    $list = "worktree $script:clone`nHEAD aaa`nbranch refs/heads/main`n`nworktree $wt`nHEAD bbb`nbranch refs/heads/feature/x`n"
    New-Item -ItemType Directory -Path $wt -Force | Out-Null
    Mock Get-ApDockerContext { @{ Name = 'colima'; Socket = '/s'; Env = @{ DOCKER_HOST = 'unix:///s' } } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = $list; StdErr = '' } }.GetNewClosure() -ModuleName Autopilot -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'list' }
    $snap = @{ Repo = 'o/r'; PullRequests = @(); StoryPrs = @(); MergedSince = @(@{ Number = 5; HeadRef = 'feature/x' }) }
    @(Remove-ApWorktrees -Snapshot $snap -Now ([DateTimeOffset]::UtcNow) -Workspace $script:ws) | Should -Be @($wt)
    $gd = "--git-dir=$(Join-Path $script:clone '.git')"
    foreach ($verb in 'list', 'remove', 'prune') {
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
        $Name -eq 'git' -and $Arguments[0] -ceq $gd -and $Arguments[1] -ceq 'worktree' -and $Arguments[2] -ceq $verb -and $CleanEnvironment -and
          $Environment['GIT_CONFIG_NOSYSTEM'] -eq '1' -and [int]$Environment['GIT_CONFIG_COUNT'] -gt 0
      }
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains '-C' }
  }
  It 'sweep runs no git at all in a clone whose .git/commondir was planted, and reports it' {
    Set-Content (Join-Path $script:clone '.git/commondir') '../.wt/x/evil'
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    $snap = @{ Repo = 'o/r'; PullRequests = @(); StoryPrs = @(); MergedSince = @() }
    { Remove-ApWorktrees -Snapshot $snap -Now ([DateTimeOffset]::UtcNow) -Workspace $script:ws } | Should -Throw -ErrorId 'ApWorktreeError'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' }
  }
}

Describe 'R2: Get-WtAdminDir checks the commondir host-side, and host git in a worktree reads no attributes (real git)' {
  BeforeAll { function script:AdminOf { & (Get-Module Autopilot) { param($c, $p) Get-WtAdminDir $c $p } $script:clone $script:wtPath } }
  BeforeEach {
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:clone = Join-Path $script:ws 'o__r'
    New-Item -ItemType Directory -Path $script:clone -Force | Out-Null
    & git -C $script:clone init -q -b main 2>&1 | Out-Null
    & git -C $script:clone -c user.name=t -c user.email=t@t commit -q --allow-empty -m init 2>&1 | Out-Null
    $script:wtPath = Join-Path $script:clone '.wt/feat'
    & git -C $script:clone worktree add -q -b feat $script:wtPath 2>&1 | Out-Null
    $script:adminDir = Join-Path $script:clone '.git/worktrees/feat'
  }
  It 'still returns the admin dir of a normal git worktree add (relative ../.. commondir)' {
    (Get-Content (Join-Path $script:adminDir 'commondir') -TotalCount 1) | Should -Be '../..'
    AdminOf | Should -Be $script:adminDir
  }
  It 'accepts an absolute commondir that names the clone .git' {
    Set-Content (Join-Path $script:adminDir 'commondir') (Join-Path $script:clone '.git')
    AdminOf | Should -Be $script:adminDir
  }
  It 'returns $null when commondir points elsewhere (into the worktree)' {
    New-Item -ItemType Directory -Path (Join-Path $script:wtPath 'evil') | Out-Null
    Set-Content (Join-Path $script:adminDir 'commondir') (Join-Path $script:wtPath 'evil')
    AdminOf | Should -BeNullOrEmpty
  }
  It 'returns $null when commondir points at a sibling of the clone .git by a relative path' {
    Set-Content (Join-Path $script:adminDir 'commondir') '../../../.wt'
    AdminOf | Should -BeNullOrEmpty
  }
  It 'returns $null for commondir forms git would read differently from a trimmed first line' -ForEach @(
    @{ Name = 'leading space'; Text = "" }
    @{ Name = 'trailing space'; Text = "../.. " }
    @{ Name = 'second line'; Text = "../..`nX" }
    @{ Name = 'CR inside'; Text = "../..`rX" }
    @{ Name = 'NUL inside'; Text = "../..$([char]0)X" }
  ) {
    $text = if ($Name -eq 'leading space') { ' ' + (Join-Path $script:clone '.git') } else { $Text }
    [IO.File]::WriteAllBytes((Join-Path $script:adminDir 'commondir'), [Text.Encoding]::UTF8.GetBytes($text))
    AdminOf | Should -BeNullOrEmpty
  }
  It 'accepts commondir with only a trailing newline stripped' {
    [IO.File]::WriteAllBytes((Join-Path $script:adminDir 'commondir'), [Text.Encoding]::UTF8.GetBytes("../..`r`n"))
    AdminOf | Should -Be $script:adminDir
  }
  It 'returns $null when there is no commondir' {
    Remove-Item (Join-Path $script:adminDir 'commondir')
    AdminOf | Should -BeNullOrEmpty
  }
  It 'returns $null when commondir is a symbolic link, even to the right place' -Skip:($IsWindows) {
    $good = Join-Path $script:ws 'good-commondir'
    Set-Content $good '../..'
    Remove-Item (Join-Path $script:adminDir 'commondir')
    New-Item -ItemType SymbolicLink -Path (Join-Path $script:adminDir 'commondir') -Target $good | Out-Null
    AdminOf | Should -BeNullOrEmpty
  }
  It 'returns $null when config.worktree is a symbolic link' -Skip:($IsWindows) {
    $other = Join-Path $script:ws 'cw'
    Set-Content $other '[core]'
    New-Item -ItemType SymbolicLink -Path (Join-Path $script:adminDir 'config.worktree') -Target $other | Out-Null
    AdminOf | Should -BeNullOrEmpty
  }
  It 'Get-WtHardEnv adds the empty-tree attribute source and the attributesFile pin to the hardened environment' {
    $e = & (Get-Module Autopilot) { Get-WtHardEnv }
    $e['GIT_ATTR_SOURCE'] | Should -Be '4b825dc642cb6eb9a060e54bf8d69288fbee4904'
    $base = & (Get-Module Autopilot) { Get-ApHardHostEnv }
    [int]$e['GIT_CONFIG_COUNT'] | Should -Be ([int]$base['GIT_CONFIG_COUNT'] + 1)
    $n = [int]$base['GIT_CONFIG_COUNT']
    $e["GIT_CONFIG_KEY_$n"] | Should -Be 'core.attributesFile'
    $e["GIT_CONFIG_VALUE_$n"] | Should -Be '/dev/null'
    foreach ($k in $base.Keys) { if ($k -ne 'GIT_CONFIG_COUNT') { $e[$k] | Should -Be $base[$k] } }
  }
  It 'the sweep status check runs with that environment' {
    Mock Get-ApDockerContext { @{ Name = 'colima'; Socket = '/s'; Env = @{ DOCKER_HOST = 'unix:///s' } } } -ModuleName Autopilot
    $list = "worktree $script:clone`nHEAD aaa`nbranch refs/heads/main`n`nworktree $script:wtPath`nHEAD bbb`nbranch refs/heads/feat`n"
        Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = $list; StdErr = '' } }.GetNewClosure() -ModuleName Autopilot -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'list' }
    $snap = @{ Repo = 'o/r'; PullRequests = @(); StoryPrs = @(); MergedSince = @() }
    (Get-Item $script:wtPath).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-30)
    foreach ($n in 'HEAD', 'index') { $f = Join-Path $script:adminDir $n; if (Test-Path $f) { (Get-Item $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-30) } }
    Remove-ApWorktrees -Snapshot $snap -Now ([DateTimeOffset]::UtcNow) -Workspace $script:ws | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'git' -and $Arguments -contains 'status' -and $Environment['GIT_ATTR_SOURCE'] -eq '4b825dc642cb6eb9a060e54bf8d69288fbee4904' -and
        ($Environment.Keys | Where-Object { $_ -like 'GIT_CONFIG_KEY_*' -and $Environment[$_] -eq 'core.attributesFile' }) -and
        ($Environment.Keys | Where-Object { $_ -like 'GIT_CONFIG_VALUE_*' -and $Environment[$_] -eq '/dev/null' })
    }
  }
}

Describe 'I1: one attribute policy for host checkouts and status (real git)' {
  It 'a worktree of a repo with eol=crlf attributes is clean after worktree add, reset --hard and the sweep status check' {
    $ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $clone = Join-Path $ws 'o__r'
    New-Item -ItemType Directory -Path $clone -Force | Out-Null
    & git -C $clone init -q -b main 2>&1 | Out-Null
    Set-Content (Join-Path $clone '.gitattributes') '*.bat eol=crlf' -NoNewline
    [IO.File]::WriteAllText((Join-Path $clone 'a.bat'), "echo hi`n")
    & git -C $clone add -A 2>&1 | Out-Null
    & git -C $clone -c user.name=t -c user.email=t@t commit -q -m init 2>&1 | Out-Null
    $path = Join-Path $clone '.wt/feat'
    $r = & (Get-Module Autopilot) {
      param($clone, $path)
      [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '-b', 'feat', $path, 'main')) -AttrSource (Resolve-WtSha $clone 'main'))
      $admin = Get-WtAdminDir $clone $path
      $hard = Get-WtHardGit $admin $path
      $out = @{ Admin = $admin }
      $out.Status1 = ([string](Invoke-WtGit ($hard + @('status', '--porcelain', '--ignore-submodules=all')) -AttrSource (Get-WtHeadSha $hard)).StdOut).Trim()
      [void](Invoke-WtGit ($hard + @('reset', '--hard', 'main')) -AttrSource (Resolve-WtSha $clone 'main'))
      $out.Status2 = ([string](Invoke-WtGit ($hard + @('status', '--porcelain', '--ignore-submodules=all')) -AttrSource (Get-WtHeadSha $hard)).StdOut).Trim()
      $out
    } $clone $path
    $r.Admin | Should -Not -BeNullOrEmpty
    [IO.File]::ReadAllText((Join-Path $path 'a.bat')) | Should -Be "echo hi`r`n"   # the built-in eol conversion ran
    $r.Status1 | Should -BeNullOrEmpty
    $r.Status2 | Should -BeNullOrEmpty
  }
  It 'Get-WtHardEnv drops the user config and takes the attribute source as a parameter' {
    $e = & (Get-Module Autopilot) { Get-WtHardEnv 'abc123' }
    $e['GIT_ATTR_SOURCE'] | Should -Be 'abc123'
    $e['GIT_CONFIG_GLOBAL'] | Should -Be '/dev/null'
    $e['GIT_CONFIG_NOSYSTEM'] | Should -Be '1'
  }
}
