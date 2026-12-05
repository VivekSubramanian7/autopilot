BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Write-Queue($Items) {
    $dir = Join-Path (Get-ApPaths).Runs 'r1'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Set-Content (Join-Path $dir 'queue-work.json') (ConvertTo-Json @{ runId = 'r1'; phase = 'work'; items = @($Items) } -Depth 5)
  }
  function script:Q($Extra) {
    $i = @{ index = 1; repo = 'o/r'; number = 12; kind = 'story'; storyId = 's1'; branch = 'agent/issue-12-s1'; defaultBranch = 'main'; crossRepository = $false }
    foreach ($k in $Extra.Keys) { $i[$k] = $Extra[$k] }
    $i
  }
  function script:Prepare([string]$Item = 'r1/1') {
    $all = @(Invoke-ApWorktreePrepareCommand -Item $Item 2>&1 6>&1)
    @{
      Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
      Out  = @($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
      Err  = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
    }
  }
}

Describe 'Invoke-ApWorktreePrepareCommand (mocked git)' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, (Join-Path $script:ws 'o__r') | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    # Default: every git call succeeds with no output, except rev-parse --verify, which says "no such ref".
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'fetches, then adds a new story worktree on a new branch cut from origin/default, and prints the path' {
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 0
    $r.Out | Should -Be @((Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'git' -and ($Arguments -join ' ') -like '-C */o__r fetch --prune' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      ($Arguments -join ' ') -like '-C */o__r worktree add -b agent/issue-12-s1 */o__r/.wt/agent-issue-12-s1 origin/main'
    }
  }
  It 'adds a PR from the same repo on its head branch in pr-N' {
    Write-Queue (Q @{ kind = 'pr'; number = 7; storyId = $null; branch = 'feature/x' })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */o__r worktree add */o__r/.wt/pr-7 feature/x' }
  }
  It 'adds a story PR on its story branch folder' {
    Write-Queue (Q @{ kind = 'pr'; number = 40 })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */o__r worktree add */o__r/.wt/agent-issue-12-s1 agent/issue-12-s1' }
  }
  It 'fetches pull/N/head and adds a fork PR detached at FETCH_HEAD, never touching origin/HEADREF' {
    Write-Queue (Q @{ kind = 'pr'; number = 8; storyId = $null; branch = 'main'; crossRepository = $true })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */o__r fetch origin pull/8/head' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */o__r worktree add --detach */o__r/.wt/pr-8 FETCH_HEAD' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { ($Arguments -join ' ') -like '*origin/main*' -and $Arguments -notcontains 'rev-parse' }
  }
  It 'adds a plan item detached from origin/default in its _detached folder' {
    Write-Queue (Q @{ kind = 'issue'; storyId = $null; branch = '_detached-r1-1' })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */o__r worktree add --detach */o__r/.wt/_detached-r1-1 origin/main' }
  }
  It 'reuses a clean story worktree and resets it to origin/BRANCH when that exists' {
    New-Item -ItemType Directory -Path (Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1') | Out-Null
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */.wt/agent-issue-12-s1 reset --hard origin/agent/issue-12-s1' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'add' }
  }
  It 'fails with exit 5 and never resets a dirty existing worktree' {
    New-Item -ItemType Directory -Path (Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1') | Out-Null
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = " M src/a.ts`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'status' }
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 5
    $r.Out.Count | Should -Be 0
    ($r.Err -join ' ') | Should -Match 'uncommitted'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'reset' }
  }
  It 'keeps a clean reused story worktree as it is when origin/BRANCH does not exist (never pushed)' {
    New-Item -ItemType Directory -Path (Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1') | Out-Null
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 0
    $r.Out | Should -Be @((Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'reset' }
  }
  It 'reuses a clean fork worktree by fetching the pull head and resetting to its commit, not to origin/HEADREF' {
    New-Item -ItemType Directory -Path (Join-Path $script:ws 'o__r/.wt/pr-8') | Out-Null
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = "deadbeef`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    Write-Queue (Q @{ kind = 'pr'; number = 8; storyId = $null; branch = 'main'; crossRepository = $true })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */o__r fetch origin pull/8/head' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */.wt/pr-8 reset --hard deadbeef' }
  }
  It 'checks out an existing local story branch instead of recreating it' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { ($Arguments -join ' ') -like '*rev-parse*refs/heads/agent/issue-12-s1' }
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '-C */o__r worktree add */o__r/.wt/agent-issue-12-s1 agent/issue-12-s1' }
  }
  It 'exits 2 with the redacted git error when git fails' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 128; StdOut = ''; StdErr = 'fatal: Bearer abcdefghijklmnopqrstuvwxyz0123' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'fetch' }
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 2
    ($r.Err -join ' ') | Should -Match 'REDACTED'
    ($r.Err -join ' ') | Should -Not -Match 'abcdefghijkl'
  }
  It 'exits 1 for an unknown item or a malformed --item, and 2 for a branch that looks like an option' {
    Write-Queue (Q @{})
    (Prepare 'r1/9').Code | Should -Be 1
    (Prepare 'nonsense').Code | Should -Be 1
    Write-Queue (Q @{ kind = 'pr'; number = 7; storyId = $null; branch = '--upload-pack=x' })
    (Prepare).Code | Should -Be 2
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'add' }
  }
  It 'is wired into the CLI' {
    Write-Queue (Q @{})
    @(Invoke-ApCli -Command worktree -Arguments @('prepare', '--item', 'r1/1') 6>$null)[-1] | Should -Be 0
    @(Invoke-ApCli -Command worktree -Arguments @('prepare') 2>$null 6>$null)[-1] | Should -Be 1
    @(Invoke-ApCli -Command worktree -Arguments @('bogus') 2>$null 6>$null)[-1] | Should -Be 1
  }
}

Describe 'autopilot worktree prepare (real git)' {
  BeforeAll {
    function script:Invoke-TestGit([string]$Dir, [string[]]$GitArgs) {
      $o = & git -C $Dir -c user.name=t -c user.email=t@t -c commit.gpgsign=false @GitArgs 2>&1
      if ($LASTEXITCODE -ne 0) { throw "git $GitArgs failed: $o" }
      $o
    }
  }
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $origin = Join-Path $script:ws 'origin.git'
    $seed = Join-Path $script:ws 'seed'
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, $origin, $seed | Out-Null
    Invoke-TestGit $origin @('init', '--bare', '-b', 'main') | Out-Null
    Invoke-TestGit $seed @('init', '-b', 'main') | Out-Null
    Set-Content (Join-Path $seed 'a.txt') 'one'
    Invoke-TestGit $seed @('add', '.') | Out-Null
    Invoke-TestGit $seed @('commit', '-m', 'one') | Out-Null
    Invoke-TestGit $seed @('push', $origin, 'main') | Out-Null
    Set-Content (Join-Path $seed 'a.txt') 'fork change'
    Invoke-TestGit $seed @('commit', '-am', 'fork') | Out-Null
    Invoke-TestGit $seed @('push', $origin, 'HEAD:refs/pull/8/head') | Out-Null
    Invoke-TestGit $script:ws @('clone', $origin, 'o__r') | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'creates story, fork and detached worktrees, and refuses a dirty one' {
    Write-Queue @((Q @{ index = 1 }), (Q @{ index = 2; kind = 'pr'; number = 8; storyId = $null; branch = 'main'; crossRepository = $true }), (Q @{ index = 3; kind = 'issue'; storyId = $null; branch = '_detached-r1-3' }))
    $story = Prepare 'r1/1'
    $story.Code | Should -Be 0
    (Invoke-TestGit $story.Out[0] @('rev-parse', '--abbrev-ref', 'HEAD')) | Should -Be 'agent/issue-12-s1'

    $fork = Prepare 'r1/2'
    $fork.Code | Should -Be 0
    (Get-Content (Join-Path $fork.Out[0] 'a.txt') -Raw).Trim() | Should -Be 'fork change'

    $plan = Prepare 'r1/3'
    $plan.Code | Should -Be 0
    (Get-Content (Join-Path $plan.Out[0] 'a.txt') -Raw).Trim() | Should -Be 'one'

    # Reusing the never-pushed story worktree keeps its commit; a dirty one is refused.
    Set-Content (Join-Path $story.Out[0] 'b.txt') 'local'
    Invoke-TestGit $story.Out[0] @('add', '.') | Out-Null
    Invoke-TestGit $story.Out[0] @('commit', '-m', 'local work') | Out-Null
    (Prepare 'r1/1').Code | Should -Be 0
    (Test-Path (Join-Path $story.Out[0] 'b.txt')) | Should -BeTrue
    Set-Content (Join-Path $story.Out[0] 'b.txt') 'dirty'
    (Prepare 'r1/1').Code | Should -Be 5
  }
}
