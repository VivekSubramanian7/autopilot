BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Write-Queue($Items) {
    $dir = Join-Path (Get-ApPaths).Runs 'r1'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Set-Content (Join-Path $dir 'queue-work.json') (ConvertTo-Json @{ runId = 'r1'; phase = 'work'; items = @($Items) } -Depth 5)
  }
  function script:Q($Extra) {
    $i = @{ index = 1; repo = 'o/r'; number = 12; kind = 'story'; storyId = 's1'; storyIssue = 12; branch = 'agent/issue-12-s1'; defaultBranch = 'main'; crossRepository = $false }
    foreach ($k in $Extra.Keys) { $i[$k] = $Extra[$k] }
    $i
  }
  # Makes an existing worktree folder and the clone's admin dir for it, the way git does (back-pointer file with the real path of <wt>/.git).
  function script:New-ExistingWt([string]$Ws, [string]$Name) {
    $wt = Join-Path $Ws "o__r/.wt/$Name"
    New-Item -ItemType Directory -Path $wt -Force | Out-Null
    New-WtAdmin $Ws $Name (Join-Path (Resolve-ApPathManual $wt) '.git')
    Set-Content (Join-Path $wt '.git') "gitdir: $(Join-Path $Ws "o__r/.git/worktrees/$Name")" -NoNewline
  }
  function script:New-WtAdmin([string]$Ws, [string]$Name, [string]$Pointer) {
    $gd = Join-Path $Ws "o__r/.git/worktrees/$Name"
    New-Item -ItemType Directory -Path $gd -Force | Out-Null
    Set-Content (Join-Path $gd 'gitdir') $Pointer
    Set-Content (Join-Path $gd 'commondir') '../..'
  }
  # The mocked `worktree add` creates the folder and, like git, the clone's admin dir with its back-pointer.
  function script:Mock-WtAdd([string]$Ws, [string]$Name) {
    $made = Join-Path $Ws "o__r/.wt/$Name"
    $ptr = Join-Path (Resolve-ApPathManual $Ws) "o__r/.wt/$Name/.git"
    $gd = Join-Path $Ws "o__r/.git/worktrees/$Name"
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'worktree' -and $Arguments -contains 'add' } -MockWith ({
        New-Item -ItemType Directory -Path $made, $gd -Force | Out-Null
        Set-Content (Join-Path $gd 'gitdir') $ptr
        Set-Content (Join-Path $gd 'commondir') '../..'
        [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
      }.GetNewClosure())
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
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, (Join-Path $script:ws 'o__r/.git') | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    # Default: every git call succeeds with no output, except rev-parse --verify, which says "no such ref".
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    # HEAD of a reused worktree, as `symbolic-ref -q HEAD` reports it: a full ref, or '' for detached (exit 1).
    $global:ApWtTestHead = 'refs/heads/agent/issue-12-s1'
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'symbolic-ref' } -MockWith {
      if ($global:ApWtTestHead) { [pscustomobject]@{ ExitCode = 0; StdOut = "$global:ApWtTestHead`n"; StdErr = '' } }
      else { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
    }
  }
  AfterAll {
    Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue
    Remove-Variable -Name ApWtTestHead -Scope Global -ErrorAction SilentlyContinue
  }

  It 'fetches, then adds a new story worktree on a new branch cut from origin/default, and prints the path' {
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 0
    $r.Out | Should -Be @((Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'git' -and ($Arguments -join ' ') -like '--git-dir=*/o__r/.git fetch --prune' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add -b agent/issue-12-s1 */o__r/.wt/agent-issue-12-s1 origin/main'
    }
  }
  It 'Task 12 ruling 3 item 8: fetches with hardened host git (clean environment, fixed protocols, no hooks)' {
    $env:GIT_SSH_COMMAND = 'touch /tmp/pwned'
    try {
      Write-Queue (Q @{})
      (Prepare).Code | Should -Be 0
    } finally { Remove-Item Env:GIT_SSH_COMMAND -ErrorAction SilentlyContinue }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      if (($Arguments -join ' ') -notlike '--git-dir=*/o__r/.git fetch --prune') { return $false }
      $cfg = @{}
      for ($i = 0; $i -lt [int]$Environment['GIT_CONFIG_COUNT']; $i++) { $cfg[$Environment["GIT_CONFIG_KEY_$i"]] = $Environment["GIT_CONFIG_VALUE_$i"] }
      $CleanEnvironment -and -not $Environment.Contains('GIT_SSH_COMMAND') -and $cfg['protocol.allow'] -eq 'never' -and
        $cfg['protocol.https.allow'] -eq 'always' -and $cfg['core.sshCommand'] -eq 'ssh' -and $cfg['core.hooksPath'] -eq '/dev/null' -and
        $cfg['core.fsmonitor'] -eq 'false' -and $cfg['submodule.recurse'] -eq 'false'
    }
  }
  It 'adds a PR from the same repo on its head branch in pr-N' {
    Mock-WtAdd $script:ws 'pr-7'
    Write-Queue (Q @{ kind = 'pr'; number = 7; storyId = $null; branch = 'feature/x' })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add */o__r/.wt/pr-7 feature/x' }
  }
  It 'adds a story PR on its story branch folder' {
    Mock-WtAdd $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{ kind = 'pr'; number = 40 })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add */o__r/.wt/agent-issue-12-s1 agent/issue-12-s1' }
  }
  It 'fetches pull/N/head and adds a fork PR detached at FETCH_HEAD in fork-pr-N, never touching origin/HEADREF' {
    Write-Queue (Q @{ kind = 'pr'; number = 8; storyId = $null; branch = 'main'; crossRepository = $true })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git fetch origin pull/8/head' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add --detach */o__r/.wt/fork-pr-8 FETCH_HEAD' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { ($Arguments -join ' ') -like '*origin/main*' -and $Arguments -notcontains 'rev-parse' }
  }
  It 'adds a plan item detached from origin/default in its _detached folder' {
    Write-Queue (Q @{ kind = 'issue'; storyId = $null; branch = '_detached-r1-1' })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add --detach */o__r/.wt/_detached-r1-1 origin/main' }
  }
  It 'reuses a clean story worktree and resets it to origin/BRANCH when that exists' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/.git/worktrees/agent-issue-12-s1 --work-tree=*/.wt/agent-issue-12-s1 -c core.fsmonitor=false -c core.hooksPath=/dev/null -c submodule.recurse=false -c diff.ignoreSubmodules=all reset --hard origin/agent/issue-12-s1' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'add' }
  }
  It 'fails with exit 5 and never resets a dirty existing worktree' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = " M src/a.ts`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'status' }
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 5
    $r.Out.Count | Should -Be 0
    ($r.Err -join ' ') | Should -Match 'uncommitted'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'reset' }
  }
  It 'keeps a clean reused story worktree as it is when origin/BRANCH does not exist (never pushed)' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 0
    $r.Out | Should -Be @((Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'reset' }
  }
  It 'reuses a clean fork worktree by fetching the pull head and resetting to its commit, not to origin/HEADREF' {
    New-ExistingWt $script:ws 'fork-pr-8'
    $global:ApWtTestHead = ''   # detached, as a fork checkout is
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = "deadbeef`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    Write-Queue (Q @{ kind = 'pr'; number = 8; storyId = $null; branch = 'main'; crossRepository = $true })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git fetch origin pull/8/head' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/.git/worktrees/fork-pr-8 --work-tree=*/.wt/fork-pr-8 -c core.fsmonitor=false -c core.hooksPath=/dev/null -c submodule.recurse=false -c diff.ignoreSubmodules=all reset --hard deadbeef' }
  }
  It 'refuses (exit 5) to reuse a folder whose HEAD is not what the item needs: <Why>' -ForEach @(
    @{ Why = 'a story item on another branch'; Folder = 'agent-issue-12-s1'; Head = 'refs/heads/agent/issue-99-s1'; Extra = @{} }
    @{ Why = 'a story item on a detached HEAD'; Folder = 'agent-issue-12-s1'; Head = ''; Extra = @{} }
    @{ Why = 'a same-repo PR on another branch'; Folder = 'pr-7'; Head = 'refs/heads/agent/issue-12-s1'; Extra = @{ kind = 'pr'; number = 7; storyId = $null; storyIssue = $null; branch = 'feature/x' } }
    @{ Why = 'a fork PR on a branch ref'; Folder = 'fork-pr-8'; Head = 'refs/heads/agent/issue-12-s1'; Extra = @{ kind = 'pr'; number = 8; storyId = $null; storyIssue = $null; branch = 'agent-issue-12-s1'; crossRepository = $true } }
    @{ Why = 'a plan item on a branch ref'; Folder = '_detached-r1-1'; Head = 'refs/heads/agent/issue-12-s1'; Extra = @{ kind = 'issue'; storyId = $null; storyIssue = $null; branch = '_detached-r1-1' } }
  ) {
    New-ExistingWt $script:ws $Folder
    $global:ApWtTestHead = $Head
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = "deadbeef`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    Write-Queue (Q $Extra)
    $r = Prepare
    $r.Code | Should -Be 5
    $r.Out.Count | Should -Be 0
    ($r.Err -join ' ') | Should -Match 'belongs to another item'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'reset' -or $Arguments -contains 'merge-base' -or $Arguments -contains 'status' }
  }
  It 'refuses to reuse a worktree that no admin dir of the clone points to, or whose admin dir points elsewhere (exit 5, no git run inside it)' {
    $wt = Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'
    New-Item -ItemType Directory -Path $wt | Out-Null
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 5                                            # not registered at all
    New-WtAdmin $script:ws 'agent-issue-12-s1' (Join-Path $script:ws 'elsewhere/.git')
    New-Item -ItemType Directory -Path (Join-Path $script:ws 'elsewhere') | Out-Null
    (Prepare).Code | Should -Be 5                                            # back-pointer names another worktree
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'status' -or $Arguments -contains 'reset' -or $Arguments -contains 'merge-base' }
  }
  It 'runs git inside a reused worktree with no attributes from it (GIT_ATTR_SOURCE, attributesFile pinned)' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Arguments -contains 'status' -and $Environment['GIT_ATTR_SOURCE'] -eq '4b825dc642cb6eb9a060e54bf8d69288fbee4904' -and
        @($Environment.Keys | Where-Object { $_ -like 'GIT_CONFIG_KEY_*' -and $Environment[$_] -eq 'core.attributesFile' }).Count -eq 1
    }
  }
  It 'never uses a gitdir planted in .git, including one that reaches a sandbox-made dir with ".." after a symlink' -Skip:($IsWindows) {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    $wt = Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'
    New-Item -ItemType Directory -Path (Join-Path $wt 'p/q/r/t'), (Join-Path $wt 'p/.git/worktrees/agent-issue-12-s1') -Force | Out-Null
    New-Item -ItemType SymbolicLink -Path (Join-Path $wt 's') -Target (Join-Path $wt 'p/q/r/t') | Out-Null
    Set-Content (Join-Path $wt '.git') "gitdir: $wt/s/../../../.git/worktrees/agent-issue-12-s1" -NoNewline
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments[0] -eq '-C' -and $Arguments[1] -like '*/.wt/*' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { ($Arguments -join ' ') -like '*/.wt/agent-issue-12-s1/p*' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments[0] -like '--git-dir=*/o__r/.git/worktrees/agent-issue-12-s1' -and $Arguments -contains 'status' }
  }
  It 'runs host git inside a reused worktree with fsmonitor and hooks disabled' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/.git/worktrees/agent-issue-12-s1 --work-tree=*/.wt/agent-issue-12-s1 -c core.fsmonitor=false -c core.hooksPath=/dev/null -c submodule.recurse=false -c diff.ignoreSubmodules=all status --porcelain --ignore-submodules=all' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments[0] -eq '-C' -and $Arguments[1] -like '*/.wt/*' }
  }
  It 'puts the submodule and hardening flags on every git call inside a worktree, and --ignore-submodules=all on status' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    $flags = '-c core.fsmonitor=false -c core.hooksPath=/dev/null -c submodule.recurse=false -c diff.ignoreSubmodules=all'
    # the HEAD symbolic-ref (ownership), the HEAD rev-parse that picks status's attribute source, the status and the merge-base calls
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 5 -Exactly -ParameterFilter { $Arguments[0] -like '--git-dir=*' -and $Arguments[1] -like '--work-tree=*' -and ($Arguments -join ' ') -like "* $flags *" }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'status' -and $Arguments -contains '--ignore-submodules=all' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments[0] -eq '-C' -and $Arguments[1] -like '*/.wt/*' }
  }
  It 'accepts a relative back-pointer (worktree.useRelativePaths) and refuses a worktree matched by two admin dirs' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    $gd = Join-Path $script:ws 'o__r/.git/worktrees/agent-issue-12-s1'
    Set-Content (Join-Path $gd 'gitdir') '../../../.wt/agent-issue-12-s1/.git'
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'status' }
    New-WtAdmin $script:ws 'agent-issue-12-s1-1' '../../../.wt/agent-issue-12-s1/.git'
    (Prepare).Code | Should -Be 5
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'status' }
  }
  Context 'a reused story branch that also exists on origin' {
    BeforeEach {
      New-ExistingWt $script:ws 'agent-issue-12-s1'
      Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
      Write-Queue (Q @{})
    }
    It 'fast-forwards when the worktree is behind origin' {
      (Prepare).Code | Should -Be 0   # merge-base HEAD origin/b succeeds by default
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'reset' -and $Arguments[-1] -eq 'origin/agent/issue-12-s1' }
    }
    It 'keeps unpushed local commits when ahead of origin' {
      Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { ($Arguments -join ' ') -like '*merge-base --is-ancestor HEAD origin/*' }
      (Prepare).Code | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'reset' }
    }
    It 'exits 5 when local and origin have diverged' {
      Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'merge-base' }
      $r = Prepare
      $r.Code | Should -Be 5
      ($r.Err -join ' ') | Should -Match 'diverged'
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'reset' }
    }
  }
  It 'fast-forwards a stale existing local branch right after a fresh worktree add, and keeps one that is ahead' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' }
    Mock-WtAdd $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add */o__r/.wt/agent-issue-12-s1 agent/issue-12-s1' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/.git/worktrees/agent-issue-12-s1 --work-tree=*/.wt/agent-issue-12-s1 * reset --hard origin/agent/issue-12-s1' }
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { ($Arguments -join ' ') -like '*merge-base --is-ancestor HEAD origin/*' }
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'reset' }
  }
  It 'checks out an existing local story branch instead of recreating it' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { ($Arguments -join ' ') -like '*rev-parse*refs/heads/agent/issue-12-s1' }
    Mock-WtAdd $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add */o__r/.wt/agent-issue-12-s1 agent/issue-12-s1' }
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
    # Host git allows only https and ssh (protocol.allow=never); this local origin needs file://, which only the git config in
    # HOME can allow back (protocol.file.allow beats protocol.allow). A real clone's origin is https or ssh.
    $script:OldEnvHome = $env:HOME
    $env:HOME = Join-Path $script:ws 'home'
    New-Item -ItemType Directory -Path $env:HOME | Out-Null
    Set-Content (Join-Path $env:HOME '.gitconfig') "[protocol `"file`"]`n`tallow = always`n"
  }
  AfterEach { $env:HOME = $script:OldEnvHome }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'C1: refuses a clone whose .git/commondir was planted, so the planted config never runs on the host' -Skip:($IsWindows) {
    $clone = Join-Path $script:ws 'o__r'
    $evil = Join-Path $clone '.wt/evil/gitdata'
    New-Item -ItemType Directory -Path (Split-Path $evil) -Force | Out-Null
    Copy-Item -Recurse (Join-Path $clone '.git') $evil
    $pwned = Join-Path $script:ws 'PWNED'
    Add-Content (Join-Path $evil 'config') "[remote `"origin`"]`n`tuploadpack = touch '$pwned' && git-upload-pack`n"
    Set-Content (Join-Path $clone '.git/commondir') $evil
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 2
    ($r.Err -join ' ') | Should -Match 'commondir'
    Test-Path -LiteralPath $pwned | Should -BeFalse
  }
  It 'C1: refuses a clone whose .git is a gitdir: file' -Skip:($IsWindows) {
    $clone = Join-Path $script:ws 'o__r'
    Move-Item (Join-Path $clone '.git') (Join-Path $script:ws 'moved.git')
    Set-Content (Join-Path $clone '.git') "gitdir: $(Join-Path $script:ws 'moved.git')"
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 2
    ($r.Err -join ' ') | Should -Match 'not a plain folder'
  }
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
  It 'refuses (exit 5) to reuse a story folder whose admin HEAD is another branch, or detached, and moves nothing' {
    Write-Queue @(Q @{ index = 1 })
    $story = Prepare 'r1/1'
    $story.Code | Should -Be 0
    $wt = $story.Out[0]
    $sha = (Invoke-TestGit $wt @('rev-parse', 'HEAD')) | Select-Object -Last 1
    Invoke-TestGit $wt @('switch', '-q', '-c', 'other') | Out-Null
    $r = Prepare 'r1/1'
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'refs/heads/other'
    (Invoke-TestGit $wt @('rev-parse', '--abbrev-ref', 'HEAD')) | Should -Be 'other'

    Invoke-TestGit $wt @('switch', '-q', '--detach', $sha) | Out-Null
    $r = Prepare 'r1/1'
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'detached'
  }
  It 'refuses (exit 5) a fork item whose folder is on a branch ref, and never moves that branch (the fork hijack)' {
    $clone = Join-Path $script:ws 'o__r'
    # A story worktree squats where the fork's folder is: the old shared-folder collision, forced.
    Invoke-TestGit $clone @('branch', 'agent/issue-12-s1', 'origin/main') | Out-Null
    $storySha = (Invoke-TestGit $clone @('rev-parse', 'agent/issue-12-s1')) | Select-Object -Last 1
    Invoke-TestGit $clone @('worktree', 'add', '-q', (Join-Path $clone '.wt/fork-pr-8'), 'agent/issue-12-s1') | Out-Null
    Write-Queue @(Q @{ index = 1; kind = 'pr'; number = 8; storyId = 's1'; storyIssue = 12; branch = 'agent-issue-12-s1'; crossRepository = $true })
    $r = Prepare 'r1/1'
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'belongs to another item'
    ((Invoke-TestGit $clone @('rev-parse', 'agent/issue-12-s1')) | Select-Object -Last 1) | Should -Be $storySha
  }
  It 'refuses (exit 5) a branch item whose folder is detached' {
    $clone = Join-Path $script:ws 'o__r'
    Invoke-TestGit $clone @('worktree', 'add', '-q', '--detach', (Join-Path $clone '.wt/pr-7'), 'origin/main') | Out-Null
    Invoke-TestGit (Join-Path $script:ws 'seed') @('push', '-q', (Join-Path $script:ws 'origin.git'), 'HEAD:refs/heads/feature/x') | Out-Null
    Write-Queue @(Q @{ index = 1; kind = 'pr'; number = 7; storyId = $null; storyIssue = $null; branch = 'feature/x' })
    $r = Prepare 'r1/1'
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'detached'
  }
}
