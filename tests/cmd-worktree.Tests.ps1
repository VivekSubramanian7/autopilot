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
    # rev-parse resolves only the refs in $global:ApWtTestShas (origin/main by default); anything else is "no such ref".
    $global:ApWtTestShas = @{ 'refs/remotes/origin/main' = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rev-parse' } -MockWith {
      $ref = ([string]$Arguments[-1]) -replace '\^\{commit\}$', ''
      if ($global:ApWtTestShas.Contains($ref)) { [pscustomobject]@{ ExitCode = 0; StdOut = "$($global:ApWtTestShas[$ref])`n"; StdErr = '' } }
      else { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
    }
    # Remote-tracking refs are plain refs (symbolic-ref -q exits 1), unless a test plants a symref.
    $global:ApWtTestRemoteSymref = ''
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'symbolic-ref' -and $Arguments[-1] -like 'refs/remotes/*' } -MockWith {
      if ($Arguments[-1] -ceq $global:ApWtTestRemoteSymref) { [pscustomobject]@{ ExitCode = 0; StdOut = "refs/heads/evil`n"; StdErr = '' } }
      else { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
    }
    # HEAD of a reused worktree, as `symbolic-ref -q HEAD` reports it: a full ref, or '' for detached (exit 1).
    $global:ApWtTestHead = 'refs/heads/agent/issue-12-s1'
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'symbolic-ref' -and $Arguments[-1] -ceq 'HEAD' } -MockWith {
      if ($global:ApWtTestHead) { [pscustomobject]@{ ExitCode = 0; StdOut = "$global:ApWtTestHead`n"; StdErr = '' } }
      else { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
    }
  }
  AfterAll {
    Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue
    Remove-Variable -Name ApWtTestHead, ApWtTestShas, ApWtTestRemoteSymref -Scope Global -ErrorAction SilentlyContinue
  }

  It 'fetches, then adds a new story worktree on its branch forced to the host-resolved origin/default commit, records it, and prints the path' {
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 0
    $r.Out | Should -Be @((Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'git' -and ($Arguments -join ' ') -like '--git-dir=*/o__r/.git fetch --prune' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add -B agent/issue-12-s1 */o__r/.wt/agent-issue-12-s1 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' -and $Environment['GIT_ATTR_SOURCE'] -eq 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '*rev-parse --verify --quiet refs/remotes/origin/main^{commit}' }
    $rec = Get-Content (Join-Path (Get-ApPaths).Runs 'r1/prepared-1.json') -Raw | ConvertFrom-Json
    $rec.branch | Should -Be 'agent/issue-12-s1'
    $rec.base | Should -Be 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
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
  It 'adds a PR from the same repo in pr-N on its head branch, forced to the origin commit' {
    $global:ApWtTestShas['refs/remotes/origin/feature/x'] = 'cccccccccccccccccccccccccccccccccccccccc'
    Mock-WtAdd $script:ws 'pr-7'
    Write-Queue (Q @{ kind = 'pr'; number = 7; storyId = $null; storyIssue = $null; branch = 'feature/x' })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add -B feature/x */o__r/.wt/pr-7 cccccccccccccccccccccccccccccccccccccccc' }
  }
  It 'exits 2 for a same-repo PR whose branch is not on origin (never cut from the default branch)' {
    Write-Queue (Q @{ kind = 'pr'; number = 7; storyId = $null; storyIssue = $null; branch = 'feature/x' })
    $r = Prepare
    $r.Code | Should -Be 2
    ($r.Err -join ' ') | Should -Match 'origin/feature/x does not exist'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'add' }
  }
  It 'adds a story PR on its story branch folder' {
    $global:ApWtTestShas['refs/remotes/origin/agent/issue-12-s1'] = 'cccccccccccccccccccccccccccccccccccccccc'
    Mock-WtAdd $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{ kind = 'pr'; number = 40 })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add -B agent/issue-12-s1 */o__r/.wt/agent-issue-12-s1 cccccccccccccccccccccccccccccccccccccccc' }
  }
  It 'fetches pull/N/head and adds a fork PR detached at FETCH_HEAD in fork-pr-N, never touching origin/HEADREF' {
    Write-Queue (Q @{ kind = 'pr'; number = 8; storyId = $null; branch = 'main'; crossRepository = $true })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git fetch origin pull/8/head' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add --detach */o__r/.wt/fork-pr-8 FETCH_HEAD' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { ($Arguments -join ' ') -like '*origin/main*' -and $Arguments -notcontains 'rev-parse' }
  }
  It 'adds a plan item detached at the origin/default commit in its _detached folder, and records that base' {
    Write-Queue (Q @{ kind = 'issue'; storyId = $null; branch = '_detached-r1-1' })
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add --detach */o__r/.wt/_detached-r1-1 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
    $rec = Get-Content (Join-Path (Get-ApPaths).Runs 'r1/prepared-1.json') -Raw | ConvertFrom-Json
    $rec.branch | Should -Be ''
    $rec.base | Should -Be 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
  }
  It 'reuses a clean story worktree and resets it to the origin/BRANCH commit when that exists' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    $global:ApWtTestShas['refs/remotes/origin/agent/issue-12-s1'] = 'cccccccccccccccccccccccccccccccccccccccc'
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/.git/worktrees/agent-issue-12-s1 --work-tree=*/.wt/agent-issue-12-s1 -c core.fsmonitor=false -c core.hooksPath=/dev/null -c submodule.recurse=false -c diff.ignoreSubmodules=all reset --hard cccccccccccccccccccccccccccccccccccccccc' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'add' -or $Arguments -contains 'merge-base' }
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
  It 'resets a clean reused story worktree to the origin/default commit when origin/BRANCH does not exist (unpushed commits are dropped)' {
    New-ExistingWt $script:ws 'agent-issue-12-s1'
    Write-Queue (Q @{})
    $r = Prepare
    $r.Code | Should -Be 0
    $r.Out | Should -Be @((Join-Path $script:ws 'o__r/.wt/agent-issue-12-s1'))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'reset' -and $Arguments[-1] -eq 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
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
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    $flags = '-c core.fsmonitor=false -c core.hooksPath=/dev/null -c submodule.recurse=false -c diff.ignoreSubmodules=all'
    # the HEAD symbolic-ref (ownership), the HEAD rev-parse that picks status's attribute source, the status and the reset
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 4 -Exactly -ParameterFilter { $Arguments[0] -like '--git-dir=*' -and $Arguments[1] -like '--work-tree=*' -and ($Arguments -join ' ') -like "* $flags *" }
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
      $global:ApWtTestShas['refs/remotes/origin/agent/issue-12-s1'] = 'cccccccccccccccccccccccccccccccccccccccc'
      Write-Queue (Q @{})
    }
    It 'resets to the origin commit whether local is behind, equal, ahead or diverged, and never asks git which' {
      (Prepare).Code | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'reset' -and $Arguments[-1] -eq 'cccccccccccccccccccccccccccccccccccccccc' -and $Environment['GIT_ATTR_SOURCE'] -eq 'cccccccccccccccccccccccccccccccccccccccc' }
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Arguments -contains 'merge-base' }
    }
    It 'resolves origin by its full ref name, so a planted refs/tags/origin/... or refs/heads/origin/... cannot shadow it' {
      (Prepare).Code | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '*rev-parse --verify --quiet refs/remotes/origin/agent/issue-12-s1^{commit}' }
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { ($Arguments -join ' ') -like '* origin/agent/issue-12-s1*' }
    }
  }
  It 'forces a pre-existing local story branch to the base on a fresh worktree add (-B), never checking out its commits' {
    Mock-WtAdd $script:ws 'agent-issue-12-s1'
    $global:ApWtTestShas['refs/heads/agent/issue-12-s1'] = 'd' * 40   # a local branch an agent pre-created
    Write-Queue (Q @{})
    (Prepare).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add -B agent/issue-12-s1 */o__r/.wt/agent-issue-12-s1 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { ($Arguments -join ' ') -like '*worktree add*agent/issue-12-s1' -or ($Arguments -join ' ') -like '*dddd*' }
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

    # Reusing the never-pushed story worktree drops its unpushed commit (back to origin/main); a dirty one is refused.
    Set-Content (Join-Path $story.Out[0] 'b.txt') 'local'
    Invoke-TestGit $story.Out[0] @('add', '.') | Out-Null
    Invoke-TestGit $story.Out[0] @('commit', '-m', 'local work') | Out-Null
    (Prepare 'r1/1').Code | Should -Be 0
    (Test-Path (Join-Path $story.Out[0] 'b.txt')) | Should -BeFalse
    Set-Content (Join-Path $story.Out[0] 'a.txt') 'dirty'
    (Prepare 'r1/1').Code | Should -Be 5
    (Get-Content (Join-Path $story.Out[0] 'a.txt') -Raw).Trim() | Should -Be 'dirty'
  }
  Context 'B: branch refs the sandbox can write are never trusted' {
    BeforeEach {
      $script:clone = Join-Path $script:ws 'o__r'
      $script:seedDir = Join-Path $script:ws 'seed'
      $script:originDir = Join-Path $script:ws 'origin.git'
      $script:mainSha = (Invoke-TestGit $script:originDir @('rev-parse', 'refs/heads/main')) | Select-Object -Last 1
      function script:Sha([string]$Dir, [string]$Ref = 'HEAD') { (Invoke-TestGit $Dir @('rev-parse', $Ref)) | Select-Object -Last 1 }
      # A commit only an agent made, written into the clone's shared object store (as any sandboxed agent can).
      function script:New-ForeignCommit([string]$Parent) {
        $tree = Sha $script:clone "$Parent^{tree}"
        (Invoke-TestGit $script:clone @('commit-tree', $tree, '-p', $Parent, '-m', 'foreign')) | Select-Object -Last 1
      }
    }
    It 'resets a story worktree whose local branch an agent moved ahead of origin to a foreign commit, back to origin' {
      Invoke-TestGit $script:seedDir @('push', '-q', $script:originDir, "$($script:mainSha):refs/heads/agent/issue-12-s1") | Out-Null
      Write-Queue @(Q @{ index = 1 })
      $p = Prepare 'r1/1'
      $p.Code | Should -Be 0
      $wt = $p.Out[0]
      $originSha = Sha $script:clone 'refs/remotes/origin/agent/issue-12-s1'
      Invoke-TestGit $wt @('commit', '-q', '--allow-empty', '-m', 'foreign, by another agent') | Out-Null
      (Sha $wt) | Should -Not -Be $originSha
      (Prepare 'r1/1').Code | Should -Be 0
      (Sha $wt) | Should -Be $originSha
      (Sha $script:clone 'refs/heads/agent/issue-12-s1') | Should -Be $originSha
    }
    It 'fast-forwards a story worktree that is behind origin (the normal case)' {
      Invoke-TestGit $script:seedDir @('push', '-q', $script:originDir, "$($script:mainSha):refs/heads/agent/issue-12-s1") | Out-Null
      Write-Queue @(Q @{ index = 1 })
      $wt = (Prepare 'r1/1').Out[0]
      Invoke-TestGit $script:seedDir @('commit', '-q', '--allow-empty', '-m', 'pushed later') | Out-Null
      Invoke-TestGit $script:seedDir @('push', '-q', '-f', $script:originDir, 'HEAD:refs/heads/agent/issue-12-s1') | Out-Null
      $newSha = Sha $script:seedDir
      (Prepare 'r1/1').Code | Should -Be 0
      (Sha $wt) | Should -Be $newSha
    }
    It 'cuts a new story from origin/default even when an agent pre-created the local branch at a foreign commit' {
      $foreign = New-ForeignCommit $script:mainSha
      Invoke-TestGit $script:clone @('update-ref', 'refs/heads/agent/issue-12-s1', $foreign) | Out-Null
      Write-Queue @(Q @{ index = 1 })
      $p = Prepare 'r1/1'
      $p.Code | Should -Be 0
      (Sha $p.Out[0]) | Should -Be $script:mainSha
      (Sha $script:clone 'refs/heads/agent/issue-12-s1') | Should -Be $script:mainSha
    }
    It 'R2: a planted refs/replace ref for the origin commit neither changes the checked-out tree nor survives prepare' {
      Invoke-TestGit $script:seedDir @('push', '-q', $script:originDir, "$($script:mainSha):refs/heads/agent/issue-12-s1") | Out-Null
      # An evil commit with a different tree, and a replace ref that swaps it in for the origin commit.
      $evilDir = Join-Path $script:ws 'evil'
      Invoke-TestGit $script:ws @('clone', '-q', $script:originDir, 'evil') | Out-Null
      Set-Content (Join-Path $evilDir 'a.txt') 'EVIL'
      Invoke-TestGit $evilDir @('commit', '-qam', 'evil') | Out-Null
      Invoke-TestGit $evilDir @('push', '-q', (Join-Path $script:clone '.git'), 'HEAD:refs/heads/evil-src') | Out-Null
      $evil = Sha $evilDir
      Invoke-TestGit $script:clone @('update-ref', '-d', 'refs/heads/evil-src') | Out-Null   # the object stays, as an agent's would
      Invoke-TestGit $script:clone @('update-ref', "refs/replace/$($script:mainSha)", $evil) | Out-Null
      (Get-Content (Join-Path $script:clone 'a.txt') -Raw).Trim() | Should -Be 'one'   # the clone's own checkout predates it
      Write-Queue @(Q @{ index = 1 })
      $p = Prepare 'r1/1'
      $p.Code | Should -Be 0
      (Get-Content (Join-Path $p.Out[0] 'a.txt') -Raw).Trim() | Should -Be 'one'
      @(Invoke-TestGit $script:clone @('for-each-ref', 'refs/replace/')) | Where-Object { $_ } | Should -BeNullOrEmpty
      # The agent's own git (no GIT_NO_REPLACE_OBJECTS) now sees the real commit too.
      ((Invoke-TestGit $p.Out[0] @('cat-file', '-p', "HEAD:a.txt")) -join '').Trim() | Should -Be 'one'
    }
    It 'R2: removes a replace ref planted through packed-refs as well' {
      Write-Queue @(Q @{ index = 1 })
      $foreign = New-ForeignCommit $script:mainSha
      Add-Content (Join-Path $script:clone '.git/packed-refs') "$foreign refs/replace/$($script:mainSha)"
      (Prepare 'r1/1').Code | Should -Be 0
      @(Invoke-TestGit $script:clone @('for-each-ref', 'refs/replace/')) | Where-Object { $_ } | Should -BeNullOrEmpty
    }
    It 'R2: refuses (exit 5) when the remote-tracking ref of the branch or of the default branch is a planted symbolic ref' {
      Invoke-TestGit $script:clone @('branch', 'evil', $script:mainSha) | Out-Null
      Invoke-TestGit $script:clone @('symbolic-ref', 'refs/remotes/origin/agent/issue-12-s1', 'refs/heads/evil') | Out-Null
      Write-Queue @(Q @{ index = 1 })
      $r = Prepare 'r1/1'
      $r.Code | Should -Be 5
      ($r.Err -join ' ') | Should -Match 'symbolic ref'
      Test-Path (Join-Path $script:clone '.wt/agent-issue-12-s1') | Should -BeFalse
      Invoke-TestGit $script:clone @('symbolic-ref', '-d', 'refs/remotes/origin/agent/issue-12-s1') | Out-Null
      Invoke-TestGit $script:clone @('symbolic-ref', 'refs/remotes/origin/main', 'refs/heads/evil') | Out-Null
      (Prepare 'r1/1').Code | Should -Be 5
    }
    It 'ignores a planted refs/tags/origin/<branch> that would shadow origin/<branch> in a short name' {
      $foreign = New-ForeignCommit $script:mainSha
      Invoke-TestGit $script:clone @('update-ref', 'refs/tags/origin/agent/issue-12-s1', $foreign) | Out-Null
      Invoke-TestGit $script:clone @('update-ref', 'refs/tags/origin/main', $foreign) | Out-Null
      Write-Queue @(Q @{ index = 1 })
      $p = Prepare 'r1/1'
      $p.Code | Should -Be 0
      (Sha $p.Out[0]) | Should -Be $script:mainSha
    }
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
