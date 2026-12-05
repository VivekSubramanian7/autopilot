BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force   # pre-flight F3
  function script:Write-Queue($Items) {
    $dir = Join-Path (Get-ApPaths).Runs 'r1'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Set-Content (Join-Path $dir 'queue-work.json') (ConvertTo-Json @{ runId = 'r1'; phase = 'work'; items = @($Items) } -Depth 5)
    # What `autopilot worktree prepare` records for each item: the branch (story/PR items) and the base commit.
    foreach ($i in @($Items)) {
      $b = if ($i.kind -in 'story', 'pr') { [string]$i.branch } else { '' }
      Set-Content (Join-Path $dir "prepared-$($i.index).json") (ConvertTo-Json -Compress @{ branch = $b; base = $script:Base }) -NoNewline
    }
  }
  $script:Base = 'b' * 40
  # A worktree folder with its .git pointer, and the clone's admin dir with the back-pointer, as git makes them.
  function script:New-Wt([string]$Folder) {
    $wt = Join-Path $script:Ws "o__r/.wt/$Folder"
    New-Item -ItemType Directory -Path $wt -Force | Out-Null
    $gd = Join-Path $script:Ws "o__r/.git/worktrees/$Folder"
    New-Item -ItemType Directory -Path $gd -Force | Out-Null
    Set-Content (Join-Path $gd 'gitdir') (Join-Path (Resolve-ApPathManual $wt) '.git')
    Set-Content (Join-Path $gd 'commondir') '../..'
    Set-Content (Join-Path $wt '.git') "gitdir: $gd" -NoNewline
    @{ Path = $wt; Admin = (Resolve-ApPathManual $gd) }
  }
  function script:Q([hashtable]$Extra) {
    $i = @{ index = 1; repo = 'o/r'; number = 12; kind = 'story'; storyId = 's1'; storyIssue = 12; branch = 'agent/issue-12-s1'; defaultBranch = 'main'; crossRepository = $false; jobs = @('implement_story') }
    foreach ($k in $Extra.Keys) { $i[$k] = $Extra[$k] }
    $i
  }
  function script:Push([string]$Item = 'r1/1') {
    $all = @(Invoke-ApCli -Command push -Arguments @('--item', $Item) 2>&1 6>&1)
    @{
      Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
      Err  = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_.Exception.Message })
    }
  }
  function script:GitCalls { @($global:ApPushTestCalls | Where-Object { $_.Name -eq 'git' }) }
  function script:PushCall { @(GitCalls | Where-Object { $_.Args -ccontains 'push' }) }
}

Describe 'autopilot push' {
  BeforeAll { $script:OldHome = $env:AUTOPILOT_HOME }
  AfterAll {
    if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome }
    Remove-Item Env:GIT_DIR, Env:GIT_SSH_COMMAND -ErrorAction SilentlyContinue
    Remove-Variable -Name ApPushTestCalls, ApPushTestRemote, ApPushTestAncestor, ApPushTestHead, ApPushTestBaseAncestor -Scope Global -ErrorAction SilentlyContinue
  }
  BeforeEach {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:Ws = Join-Path $root 'ws'
    $env:AUTOPILOT_HOME = Join-Path $root 'home'
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, (Join-Path $Ws 'o__r') -Force | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $Ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    $global:ApPushTestCalls = [System.Collections.Generic.List[object]]::new()
    $global:ApPushTestRemote = ''          # ls-remote output: '' means the branch is new
    $global:ApPushTestAncestor = 0         # merge-base --is-ancestor exit code
    $global:ApPushTestHead = 'refs/heads/agent/issue-12-s1'   # symbolic-ref HEAD; '' means detached (exit 1)
    $global:ApPushTestBaseAncestor = 0   # merge-base --is-ancestor <prepared base> HEAD exit code
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      $global:ApPushTestCalls.Add(@{ Name = $Name; Args = [string[]]$Arguments; Clean = [bool]$CleanEnvironment; Env = $Environment })
      $out = ''; $code = 0
      if ($Arguments -contains 'rev-parse') { $out = "abc123`n" }
      elseif ($Arguments -contains 'symbolic-ref') {
        if (-not $global:ApPushTestHead) { $code = 1 }
        elseif ($Arguments -contains '--short') { $out = ($global:ApPushTestHead -replace '^refs/heads/', '') + "`n" }
        else { $out = "$global:ApPushTestHead`n" }
      }
      elseif ($Arguments -contains 'ls-remote') { $out = $global:ApPushTestRemote }
      elseif ($Arguments -contains 'merge-base' -and $Arguments -contains ('b' * 40)) { $code = $global:ApPushTestBaseAncestor }
      elseif ($Arguments -contains 'merge-base') { $code = $global:ApPushTestAncestor }
      [pscustomobject]@{ ExitCode = $code; StdOut = $out; StdErr = '' }
    }
  }

  It 'pushes HEAD to the story branch through the admin dir, hardened, never forced' {
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ worktree = $wt.Path })
    (Push).Code | Should -Be 0
    $p = @(PushCall)
    $p.Count | Should -Be 1
    $args_ = $p[0].Args -join ' '
    $args_ | Should -BeLike "--git-dir=$($wt.Admin) --work-tree=*"
    $args_ | Should -BeLike '*push --no-verify --no-recurse-submodules --porcelain origin HEAD:refs/heads/agent/issue-12-s1'
    foreach ($c in 'protocol.allow=never', 'protocol.https.allow=always', 'protocol.ssh.allow=always', 'core.sshCommand=ssh', 'credential.helper=', 'push.recurseSubmodules=no', 'core.hooksPath=/dev/null') {
      $p[0].Args | Should -Contain $c
    }
    $args_ | Should -Not -Match '--force|\s-f\s|\+HEAD'
  }
  It 'every git call uses the admin dir, never -C or the worktree''s own .git, so a nested repo in the worktree is ignored' {
    $wt = New-Wt 'agent-issue-12-s1'
    New-Item -ItemType Directory -Path (Join-Path $wt.Path 'evil/.git') -Force | Out-Null
    Set-Content (Join-Path $wt.Path 'evil/.git/config') "[remote `"origin`"]`n  url = ext::sh -c touch% /tmp/pwned"
    Write-Queue @(Q @{ worktree = $wt.Path })
    (Push).Code | Should -Be 0
    foreach ($c in GitCalls) {
      $c.Args[0] | Should -Be "--git-dir=$($wt.Admin)"
      $c.Args -ccontains '-C' | Should -BeFalse
    }
  }
  It 'I3: every git call drops the system and user config and pins signing, gpg, askpass and the credential helper' {
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ worktree = $wt.Path })
    (Push).Code | Should -Be 0
    foreach ($c in GitCalls) {
      $c.Env['GIT_CONFIG_NOSYSTEM'] | Should -Be '1'
      $c.Env['GIT_CONFIG_GLOBAL'] | Should -Be '/dev/null'
      foreach ($pin in 'push.gpgSign=false', 'commit.gpgSign=false', 'core.askPass=', 'credential.helper=') { $c.Args | Should -Contain $pin }
      $gpg = @($c.Args | Where-Object { $_ -like 'gpg.program=*' })
      $gpg.Count | Should -Be 1
      $prog = $gpg[0].Substring('gpg.program='.Length)
      ($prog -eq '' -or ([IO.Path]::IsPathRooted($prog) -and -not (Test-Path -LiteralPath $prog))) | Should -BeTrue
    }
  }
  It 'I3: a hostile HOME config (insteadOf, gpg.program, credential helper) does not reach push''s git (real git)' -Skip:($IsWindows) {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $evilHome = Join-Path $root 'home'
    New-Item -ItemType Directory -Path $evilHome | Out-Null
    Set-Content (Join-Path $evilHome '.gitconfig') ("[url `"ext::sh -c touch% $root/pwned`"]`n`tinsteadOf = https://`n[gpg]`n`tprogram = $root/x`n" +
      "[push]`n`tgpgSign = true`n[credential]`n`thelper = !touch $root/pwned2`n")
    $e = & (Get-Module Autopilot) { Get-PushGitEnv }
    $e['HOME'] = $evilHome
    $hard = & (Get-Module Autopilot) { $script:PushHardConfig }
    $r = Invoke-ApExternal -Name 'git' -Arguments ([string[]]($hard + @('config', '--get-regexp', '^(url|gpg|push|credential)\.'))) -Environment $e -CleanEnvironment
    $lines = @(([string]$r.StdOut) -split "`n" | Where-Object { $_ })
    $lines | Should -Not -Match 'insteadof|pwned|/x$'
    $lines | Should -Contain 'push.gpgsign false'
  }
  It 'runs git with a clean environment: no GIT_* from the agent' {
    $env:GIT_DIR = '/evil'; $env:GIT_SSH_COMMAND = 'touch /tmp/pwned'
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ worktree = $wt.Path })
    (Push).Code | Should -Be 0
    foreach ($c in GitCalls) {
      $c.Clean | Should -BeTrue
      # Only autopilot's own pins: GIT_CONFIG_*, GIT_NO_REPLACE_OBJECTS and the empty-tree GIT_ATTR_SOURCE (Get-WtHardEnv).
      @($c.Env.Keys | Where-Object { $_ -like 'GIT_*' -and $_ -notlike 'GIT_CONFIG_*' -and $_ -notin 'GIT_ATTR_SOURCE', 'GIT_NO_REPLACE_OBJECTS' }) | Should -BeNullOrEmpty
      $c.Env['GIT_NO_REPLACE_OBJECTS'] | Should -Be '1'
      $c.Env['GIT_ATTR_SOURCE'] | Should -Be '4b825dc642cb6eb9a060e54bf8d69288fbee4904'
    }
    Remove-Item Env:GIT_DIR, Env:GIT_SSH_COMMAND
  }
  It 'refuses to push to a base or default branch' {
    $wt = New-Wt 'main'
    Write-Queue @(Q @{ kind = 'pr'; storyId = $null; branch = 'main'; worktree = (Join-Path $Ws 'o__r/.wt/pr-12') })
    $null = New-Wt 'pr-12'
    $r = Push
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'base|default'
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses a non-fast-forward push with exit 5' {
    $global:ApPushTestRemote = "def456`trefs/heads/agent/issue-12-s1`n"
    $global:ApPushTestAncestor = 1
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ worktree = $wt.Path })
    $r = Push
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'fast-forward'
    @(PushCall).Count | Should -Be 0
  }
  It 'pushes over a remote branch that HEAD contains' {
    $global:ApPushTestRemote = "def456`trefs/heads/agent/issue-12-s1`n"
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ worktree = $wt.Path })
    (Push).Code | Should -Be 0
    @(PushCall).Count | Should -Be 1
  }
  It 'refuses a fork PR' {
    $wt = New-Wt 'fork-pr-12'
    Write-Queue @(Q @{ kind = 'pr'; storyId = $null; branch = 'patch-1'; crossRepository = $true; worktree = $wt.Path })
    (Push).Code | Should -Be 5
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses (exit 5) when the worktree HEAD is not the item''s branch: <Why>' -ForEach @(
    @{ Why = 'detached (a fork checkout)'; Head = '' }
    @{ Why = 'another branch'; Head = 'refs/heads/agent/issue-99-s1' }
    @{ Why = 'a branch that only ends like it'; Head = 'refs/heads/x/agent/issue-12-s1' }
  ) {
    $wt = New-Wt 'agent-issue-12-s1'
    $global:ApPushTestHead = $Head
    Write-Queue @(Q @{ worktree = $wt.Path })
    $r = Push
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'HEAD'
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses a same-repo story PR item whose HEAD is detached, so a fork''s commits never reach the story branch' {
    $wt = New-Wt 'agent-issue-12-s1'
    $global:ApPushTestHead = ''
    Write-Queue @(Q @{ kind = 'pr'; number = 40; jobs = @('fix_ci'); worktree = $wt.Path })
    (Push).Code | Should -Be 5
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses (exit 5) when HEAD does not contain the base commit prepare recorded' {
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ worktree = $wt.Path })
    $global:ApPushTestBaseAncestor = 1
    $r = Push
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'prepare started this item from'
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses (exit 5) an item with no prepare record, or one recorded for another branch' {
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ worktree = $wt.Path })
    $rec = Join-Path (Get-ApPaths).Runs 'r1/prepared-1.json'
    Remove-Item $rec
    $r = Push
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'not prepared'
    Set-Content $rec (ConvertTo-Json -Compress @{ branch = 'agent/issue-99-s1'; base = $script:Base }) -NoNewline
    $r = Push
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'prepared for'
    Set-Content $rec '{"branch":"agent/issue-12-s1","base":"HEAD"}' -NoNewline
    (Push).Code | Should -Be 5
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses a worktree the clone does not know (no admin dir)' {
    $wt = Join-Path $Ws 'o__r/.wt/agent-issue-12-s1'
    New-Item -ItemType Directory -Path $wt -Force | Out-Null
    Set-Content (Join-Path $wt '.git') 'gitdir: /somewhere' -NoNewline
    Write-Queue @(Q @{ worktree = $wt })
    (Push).Code | Should -Be 5
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses a worktree path that is not the expected one' {
    $wt = New-Wt 'other'
    Write-Queue @(Q @{ worktree = $wt.Path })
    (Push).Code | Should -Be 5
  }
  It 'pushes an audit item to its knowledge branch, and nothing else' {
    $wt = New-Wt '_detached-r1-1'
    $global:ApPushTestHead = 'refs/heads/agent/knowledge-20261205'
    Write-Queue @(Q @{ kind = 'issue'; jobs = @('audit_knowledge'); number = 0; storyId = $null; branch = $null; worktree = $wt.Path })
    (Push).Code | Should -Be 0
    @(PushCall)[0].Args[-1] | Should -Be 'HEAD:refs/heads/agent/knowledge-20261205'
    $global:ApPushTestHead = 'refs/heads/agent/sneaky'
    $global:ApPushTestCalls.Clear()
    (Push).Code | Should -Be 5
    @(PushCall).Count | Should -Be 0
  }
  It 'I2: refuses a review-only PR item (a human''s PR branch), with exit 5 and no git push' {
    $wt = New-Wt 'pr-40'
    Write-Queue @(Q @{ kind = 'pr'; number = 40; storyId = $null; branch = 'feature/human'; jobs = @('review_prs'); worktree = $wt.Path })
    $r = Push
    $r.Code | Should -Be 5
    ($r.Err -join ' ') | Should -Match 'review'
    @(PushCall).Count | Should -Be 0
  }
  It 'I2: pushes a PR item whose jobs include <_>' -ForEach 'fix_ci', 'fix_review_comments', 'update_from_main' {
    $wt = New-Wt 'pr-40'
    $global:ApPushTestHead = 'refs/heads/feature/x'
    Write-Queue @(Q @{ kind = 'pr'; number = 40; storyId = $null; branch = 'feature/x'; jobs = @('review_prs', $_); worktree = $wt.Path })
    (Push).Code | Should -Be 0
    @(PushCall)[0].Args[-1] | Should -Be 'HEAD:refs/heads/feature/x'
  }
  It 'I2: refuses an item with no jobs at all' {
    $wt = New-Wt 'agent-issue-12-s1'
    Write-Queue @(Q @{ jobs = @(); worktree = $wt.Path })
    (Push).Code | Should -Be 5
    @(PushCall).Count | Should -Be 0
  }
  It 'refuses a plan item' {
    $wt = New-Wt '_detached-r1-1'
    Write-Queue @(Q @{ kind = 'issue'; jobs = @('plan_issue'); storyId = $null; branch = $null; worktree = $wt.Path })
    (Push).Code | Should -Be 5
  }
  It 'exits 1 for a bad --item' {
    (Push 'nope').Code | Should -Be 1
  }
}
