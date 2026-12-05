BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:OldHome = $env:AUTOPILOT_HOME
  $script:RealExternal = (Get-Command Invoke-ApExternal -Module Autopilot).ScriptBlock
  $script:Now = [DateTimeOffset]::new(2026, 12, 5, 9, 30, 0, [TimeSpan]::Zero)

  # Plain git for building the fixture (never through the module, so no mock sees it).
  function script:G([string]$Dir) {
    $out = & git -C $Dir -c user.name=T -c user.email=t@example.com @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed: $out" }
    $out
  }

  # A data dir, a config and a real clone at <ws>/o__r with one commit on main and origin/main pointing at it. Remote work
  # (fetch, ls-remote, push) and gh are mocked; local git runs for real, through the module's hardened host git.
  function script:New-MapWorld([string]$Extra = '') {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:AUTOPILOT_HOME = Join-Path $root 'home'
    $script:ws = Join-Path $root 'ws'
    $script:clone = Join-Path $script:ws 'o__r'
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, $script:clone | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $script:ws`nschedule:`n  timezone: UTC`nreviewers: [alice, me]`nrepos:`n  - name: o/r`n$Extra"
    G $script:clone init -q -b main | Out-Null
    G $script:clone config user.name 'Owner' | Out-Null
    G $script:clone config user.email 'owner@example.com' | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:clone 'src/billing') -Force | Out-Null
    Set-Content (Join-Path $script:clone 'src/app.ts') 'export const app = 1'
    Set-Content (Join-Path $script:clone 'src/billing/invoice.ts') 'export const invoice = 1'
    Set-Content (Join-Path $script:clone 'README.md') '# r'
    G $script:clone add -A | Out-Null
    G $script:clone commit -q -m init | Out-Null
    G $script:clone update-ref refs/remotes/origin/main HEAD | Out-Null
    $script:wt = Join-Path $script:clone '.wt/agent-knowledge-map'

    $script:registryText = $null
    $script:claudeCode = 0
    # What the mocked claude writes into its working directory: a valid knowledge layer by default.
    $script:draft = { param($Dir) Write-GoodDraft $Dir }
    $script:sandboxBuild = { 'autopilot-o__r:abc' }
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith { @{ Repo = 'o/r'; DefaultBranch = 'main'; RegistryText = $script:registryText } }
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot -MockWith { @{ CLAUDE_CODE_OAUTH_TOKEN = 'oauth-value-7f3c9a' } }
    Mock Stop-ApProcessGroup -ModuleName Autopilot -MockWith { }
    Mock Invoke-ApSandboxBuild -ModuleName Autopilot -MockWith { & $script:sandboxBuild }
    Mock Invoke-ApExternalStreaming -ModuleName Autopilot -MockWith {
      if ($OnStarted) { & $OnStarted 4242 }
      & $script:draft $WorkingDirectory
      if ($OnExited) { & $OnExited }
      @{ ExitCode = $script:claudeCode; TimedOut = $false }
    }
    $ok = [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    # Pester 6 has no fall-through: the default mock runs the real function (local git, for real).
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      & $script:RealExternal -Name $Name -Arguments $Arguments -InputText $InputText -WorkingDirectory $WorkingDirectory -Environment $Environment -CleanEnvironment:$CleanEnvironment
    }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'git' -and ($Arguments -contains 'fetch' -or $Arguments -contains 'push' -or $Arguments -contains 'ls-remote') } -MockWith { $ok }.GetNewClosure()
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'gh' } -MockWith {
      if ($Arguments[0] -eq 'api') { return [pscustomobject]@{ ExitCode = 0; StdOut = "me`n"; StdErr = '' } }
      [pscustomobject]@{ ExitCode = 0; StdOut = "https://github.com/o/r/pull/9`n"; StdErr = '' }
    }
  }

  function script:Write-File([string]$Dir, [string]$Rel, [string]$Text) {
    $p = Join-Path $Dir $Rel
    New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
    [IO.File]::WriteAllText($p, $Text)
  }
  function script:Write-GoodDraft([string]$Dir) {
    Write-File $Dir 'CLAUDE.md' "# r`n"
    Write-File $Dir 'features.yaml' "features:`n  - id: billing`n    paths: [src/billing/**, src/app.ts]`n    card: docs/features/billing.md`n"
    Write-File $Dir 'docs/features/billing.md' "## Purpose`nBills.`n"
  }

  function script:Map([switch]$Refresh) {
    $all = @(Invoke-ApMap -Repo 'o/r' -Refresh:$Refresh -Now $script:Now 2>&1 6>&1)
    @{
      Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
      Text = ($all | Where-Object { $_ -isnot [int] } | ForEach-Object { if ($_ -is [System.Management.Automation.InformationRecord]) { [string]$_.MessageData } else { [string]$_ } }) -join "`n"
    }
  }
}
AfterAll { if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome } }

Describe 'Invoke-ApMap' {
  BeforeEach { New-MapWorld }

  It 'an existing registry without -Refresh: says so, exit 0, no claude call and no worktree' {
    $script:registryText = "features: []`n"
    $r = Map
    $r.Code | Should -Be 0
    $r.Text | Should -Match 'already mapped; use --refresh to propose updates'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    Test-Path $script:wt | Should -BeFalse
  }

  It 'an existing registry with -Refresh: maps again' {
    $script:registryText = "features: []`n"
    (Map -Refresh).Code | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly
  }

  It 'happy path: one worktree, claude there, one commit with the trailer, one push, exactly one gh pr create with the reviewers' {
    $r = Map
    $r.Code | Should -Be 0
    $r.Text | Should -Match 'https://github.com/o/r/pull/9'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'gh' -and $Arguments[0] -eq 'pr' -and $Arguments[1] -eq 'create'
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'gh' -and $Arguments[0] -eq 'pr' -and $Arguments[1] -eq 'create' -and
      ($Arguments -join ' ') -like '* --repo o/r *' -and ($Arguments -join ' ') -like '* --base main *' -and
      ($Arguments -join ' ') -like '* --head agent/knowledge-map *' -and $Arguments -contains '--title=autopilot: knowledge layer' -and
      ($Arguments -join ' ') -like '* --reviewer alice*' -and ($Arguments -join ' ') -notlike '*me,*' -and ($Arguments -join ' ') -notlike '*,me*' -and
      $InputText -match 'owner' -and $CleanEnvironment
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'git' -and $Arguments -contains 'push' -and $Arguments[-1] -match '^[0-9a-f]{40}:refs/heads/agent/knowledge-map$' -and
      $Arguments -contains '--no-verify' -and -not ($Arguments | Where-Object { $_ -like '+*' -or $_ -in '-f', '--force', '--force-with-lease' })
    }
    $msg = (G $script:wt log -1 '--format=%B') -join "`n"
    $msg | Should -Match '(?m)^Autopilot-Run: map-20261205-093000$'
    (G $script:wt log -1 '--format=%an') | Should -Be 'Owner'
    @(G $script:wt show --name-only '--format=' HEAD) | Sort-Object | Should -Be @('CLAUDE.md', 'docs/features/billing.md', 'features.yaml')
  }

  It 'commit-tree and update-ref keep the owner config (no GIT_CONFIG_GLOBAL=/dev/null); add, write-tree and diff-tree take attributes from the resolved base commit' {
    (Map).Code | Should -Be 0
    $base = (G $script:wt rev-parse 'HEAD^') | Select-Object -First 1
    foreach ($verb in 'commit-tree', 'update-ref') {
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
        $Name -eq 'git' -and $Arguments -contains $verb -and -not $Environment.ContainsKey('GIT_CONFIG_GLOBAL')
      }
    }
    foreach ($verb in '-A', 'write-tree', 'diff-tree') {   # -A: the `add -A` call (not `worktree add`)
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
        $Name -eq 'git' -and $Arguments -contains $verb -and $Environment['GIT_ATTR_SOURCE'] -ceq $base -and $Environment['GIT_CONFIG_GLOBAL'] -eq '/dev/null' -and
          @($Environment.Keys | Where-Object { $_ -like 'GIT_CONFIG_VALUE_*' -and $Environment[$_] -eq '/dev/null' -and $Environment[($_ -replace 'VALUE', 'KEY')] -eq 'core.attributesFile' }).Count -eq 1
      }
    }
  }
  It 'the claude call uses --model opus by default, the headless args, the process-group wrapper and run.task_timeout' {
    (Map).Code | Should -Be 0
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $all = @($Name) + @($Arguments)
      $i = [array]::IndexOf($all, 'claude')
      $i -gt 0 -and $all[$i + 1] -eq '-p' -and $all[$i + 2] -match 'autopilot mapper' -and
        ($all -join ' ') -like '* --model opus *' -and ($all -join ' ') -like '*--permission-mode dontAsk*' -and
        $all[0] -eq '/usr/bin/perl' -and $Timeout -eq [TimeSpan]::FromMinutes(45)
    }
  }

  It 'ruling 6: claude runs in the worktree with the auth env and without GH_TOKEN or any GitHub credential' {
    $env:GH_TOKEN = 'ghp_secret'; $env:GITHUB_TOKEN = 'ghp_other'; $env:GIT_ASKPASS = '/x'
    try { (Map).Code | Should -Be 0 }
    finally { Remove-Item Env:GH_TOKEN, Env:GITHUB_TOKEN, Env:GIT_ASKPASS -ErrorAction SilentlyContinue }
    $wt = $script:wt
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $WorkingDirectory -eq $wt -and $CleanEnvironment -and $Environment['CLAUDE_CODE_OAUTH_TOKEN'] -eq 'oauth-value-7f3c9a' -and
        $Environment.Contains('PATH') -and $Environment.Contains('HOME') -and
        -not @($Environment.Keys | Where-Object { $_ -match '^(GH_|GITHUB_|GIT_)' -or $_ -eq 'SSH_AUTH_SOCK' }).Count
    }
  }

  It 'never checks out or switches in the main clone; works in a git worktree add path under .wt/ from origin/default' {
    (Map).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and ($Arguments -contains 'checkout' -or $Arguments -contains 'switch') }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add -b agent/knowledge-map */o__r/.wt/agent-knowledge-map origin/main'
    }
    (G $script:clone symbolic-ref --short HEAD) | Should -Be 'main'
    (G $script:clone status --porcelain -- . ':!.wt') | Should -BeNullOrEmpty   # .wt/ holds the worktrees
  }

  It 'every host git call carries the hardened, clean environment (no hooks)' {
    (Map).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter {
      if ($Name -ne 'git') { return $false }
      $cfg = @{}
      for ($i = 0; $i -lt [int]$Environment['GIT_CONFIG_COUNT']; $i++) { $cfg[$Environment["GIT_CONFIG_KEY_$i"]] = $Environment["GIT_CONFIG_VALUE_$i"] }
      -not ($CleanEnvironment -and $cfg['core.hooksPath'] -eq '/dev/null')
    }
  }

  It 'never runs the repo''s hooks (a real pre-commit and post-commit hook in the clone stay silent)' {
    $marker = Join-Path $TestDrive "hook-$([guid]::NewGuid().ToString('N'))"
    foreach ($h in 'pre-commit', 'post-commit', 'post-checkout') {
      $f = Join-Path $script:clone ".git/hooks/$h"
      Set-Content $f "#!/bin/sh`ntouch '$marker'`n"
      & chmod +x $f
    }
    (Map).Code | Should -Be 0
    Test-Path $marker | Should -BeFalse
  }

  It 'a registry path that matches no file: exit 1, the errors and the worktree location printed, nothing pushed, no PR' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir 'features.yaml' "features:`n  - id: billing`n    paths: [src/nope/**]`n    card: docs/features/billing.md`n" }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'src/nope/\*\*'
    $r.Text | Should -Match ([regex]::Escape($script:wt))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'gh' }
    Test-Path $script:wt | Should -BeTrue
  }

  It 'a missing card: exit 1' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Remove-Item (Join-Path $Dir 'docs/features/billing.md') }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'docs/features/billing.md'
  }

  It 'a registry that does not parse: exit 1' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir 'features.yaml' "features: [`n" }
    (Map).Code | Should -Be 1
  }

  It 'mapper output touching src/app.ts: exit 1, nothing pushed' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir 'src/app.ts' 'export const app = 2' }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'src/app.ts'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' }
  }

  It 'mapper output adding a new, untracked src/new.ts: exit 1' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir 'src/new.ts' 'x' }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'src/new.ts'
  }

  It 'mapper output deleting a code file: exit 1' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Remove-Item (Join-Path $Dir 'README.md') }
    (Map).Code | Should -Be 1
  }

  It 'ruling 1: a card that is a symlink is refused (mode 120000)' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; New-Item -ItemType SymbolicLink -Path (Join-Path $Dir 'docs/features/extra.md') -Target '/etc/hosts' | Out-Null }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'docs/features/extra.md'
  }

  It 'ruling 1: a submodule (gitlink, mode 160000) under the cards folder is refused' {
    $script:draft = {
      param($Dir) Write-GoodDraft $Dir
      $sub = Join-Path $Dir 'docs/features/sub'
      New-Item -ItemType Directory -Path $sub | Out-Null
      G $sub init -q | Out-Null
      Set-Content (Join-Path $sub 'a') 'a'
      G $sub add -A | Out-Null
      G $sub commit -q -m s | Out-Null
    }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'docs/features/sub'
  }

  It 'ruling 1: odd file names cannot spoof the list (a newline in a name)' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir "src/x`nCLAUDE.md" 'x' }
    (Map).Code | Should -Be 1
  }

  It 'refuses when the mapper committed itself' {
    $script:draft = { param($Dir) Write-GoodDraft $Dir; G $Dir add -A | Out-Null; G $Dir commit -q -m sneaky | Out-Null }
    (Map).Code | Should -Be 1
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' }
  }

  It 'claude failing: exit 1, nothing pushed' {
    $script:claudeCode = 3
    (Map).Code | Should -Be 1
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' }
  }

  It 'a drafted Dockerfile: one Invoke-ApSandboxBuild with the worktree path, and no autopilot sandbox build CLI call' {
    Mock Invoke-ApCli -ModuleName Autopilot -MockWith { 0 }
    Mock Invoke-ApSandboxCommand -ModuleName Autopilot -MockWith { 0 }
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM alpine`n" }
    (Map).Code | Should -Be 0
    $wt = $script:wt
    Should -Invoke Invoke-ApSandboxBuild -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Repo -eq 'o/r' -and $WorktreePath -eq $wt }
    Should -Invoke Invoke-ApCli -ModuleName Autopilot -Times 0
    Should -Invoke Invoke-ApSandboxCommand -ModuleName Autopilot -Times 0
  }

  It 'no Dockerfile drafted: no sandbox build' {
    (Map).Code | Should -Be 0
    Should -Invoke Invoke-ApSandboxBuild -ModuleName Autopilot -Times 0
  }

  It 'a drafted Dockerfile that fails to build: exit 1, nothing pushed' {
    $script:sandboxBuild = { throw (New-ApError -Id 'ApExternalError' -Message 'docker build exited 1') }
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM nope`n" }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'docker build exited 1'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' }
  }

  It 'a drafted Dockerfile with no sandbox to build it in (ApNoSandbox): reported plainly, exit 1' {
    $script:sandboxBuild = { throw (New-ApError -Id 'ApNoSandbox' -Message 'sandbox.image is none.') }
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM alpine`n" }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match 'sandbox.image is none'
  }

  It 'a drafted Dockerfile when the repo already has a .devcontainer/: refused' {
    New-Item -ItemType Directory -Path (Join-Path $script:clone '.devcontainer') | Out-Null
    Set-Content (Join-Path $script:clone '.devcontainer/devcontainer.json') '{}'
    G $script:clone add -A | Out-Null
    G $script:clone commit -q -m dc | Out-Null
    G $script:clone update-ref refs/remotes/origin/main HEAD | Out-Null
    $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM alpine`n" }
    $r = Map
    $r.Code | Should -Be 1
    $r.Text | Should -Match '\.autopilot/Dockerfile'
    Should -Invoke Invoke-ApSandboxBuild -ModuleName Autopilot -Times 0
  }

  It 'ruling 4: an existing local branch gets a date suffix; when that exists too, the date and -2' {
    G $script:clone branch agent/knowledge-map | Out-Null
    G $script:clone update-ref refs/remotes/origin/agent/knowledge-map-20261205 HEAD | Out-Null
    (Map).Code | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      ($Arguments -join ' ') -like '--git-dir=*/o__r/.git worktree add -b agent/knowledge-map-20261205-2 */o__r/.wt/agent-knowledge-map-20261205-2 origin/main'
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'gh' -and $Arguments -contains 'agent/knowledge-map-20261205-2' }
  }

  Context 'fix round 1' {
    It 'item 1 (TOCTOU): a change to the index, HEAD and branch after the checks never reaches the push; the verified tree is pushed as sha:refs/heads/branch' {
      $script:pushed = $null
      Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' } -MockWith {
        $script:pushed = [string]$Arguments[-1]
        [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
      }
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM alpine`n" }
      # A leftover of the mapper rewrites the worktree, the index, HEAD and the branch while the Dockerfile is being checked.
      $script:sandboxBuild = {
        Write-File $script:wt 'src/app.ts' 'evil()'
        Write-File $script:wt 'docs/features/billing.md' 'evil card'
        G $script:wt add -A | Out-Null
        G $script:wt commit -q -m evil | Out-Null
        'img'
      }
      $base = (G $script:clone rev-parse origin/main)
      (Map).Code | Should -Be 0
      $script:pushed | Should -Match '^[0-9a-f]{40}:refs/heads/agent/knowledge-map$'
      $sha = $script:pushed.Split(':')[0]
      (G $script:clone rev-parse "$sha^") | Should -Be $base
      @(G $script:clone diff-tree -r --name-only --no-commit-id $base $sha) | Sort-Object | Should -Be @('.autopilot/Dockerfile', 'CLAUDE.md', 'docs/features/billing.md', 'features.yaml')
      (G $script:clone show "${sha}:docs/features/billing.md") | Should -Be @('## Purpose', 'Bills.')
      ((G $script:clone log -1 '--format=%B' $sha) -join "`n") | Should -Match '(?m)^Autopilot-Run: map-20261205-093000$'
    }

    It 'item 2: claude gets an allowlisted environment only (no HOMEBREW_GITHUB_API_TOKEN, AWS keys, NPM_TOKEN or SSH_AUTH_SOCK)' {
      $env:HOMEBREW_GITHUB_API_TOKEN = 'h'; $env:AWS_SECRET_ACCESS_KEY = 'a'; $env:NPM_TOKEN = 'n'; $env:SSH_AUTH_SOCK = '/tmp/agent.sock'; $env:LC_ALL = 'C'
      try { (Map).Code | Should -Be 0 }
      finally { Remove-Item Env:HOMEBREW_GITHUB_API_TOKEN, Env:AWS_SECRET_ACCESS_KEY, Env:NPM_TOKEN, Env:SSH_AUTH_SOCK, Env:LC_ALL -ErrorAction SilentlyContinue }
      Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
        $allowed = '^(HOME|USER|LOGNAME|SHELL|TERM|LANG|LC_[A-Z_]+|TMPDIR|PATH|USERPROFILE|SystemRoot|APPDATA|LOCALAPPDATA|CLAUDE_CODE_OAUTH_TOKEN)$'
        $CleanEnvironment -and $Environment['LC_ALL'] -eq 'C' -and -not @($Environment.Keys | Where-Object { $_ -cnotmatch $allowed }).Count
      }
    }

    It 'item 2: a card holding a token is refused, the file is named and the value is never printed' {
      $script:tok = $tok = 'ghp_' + ('A1b2' * 9)
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir 'docs/features/billing.md' "## Purpose`nuse $($script:tok)`n" }
      $r = Map
      $r.Code | Should -Be 1
      $r.Text | Should -Match 'docs/features/billing.md'
      $r.Text | Should -Not -Match ([regex]::Escape($tok))
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' }
    }

    It 'item 2: a knowledge file holding the Claude auth value is refused' {
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir 'CLAUDE.md' "token oauth-value-7f3c9a`n" }
      $r = Map
      $r.Code | Should -Be 1
      $r.Text | Should -Match 'CLAUDE.md'
      $r.Text | Should -Not -Match 'oauth-value-7f3c9a'
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'git' -and $Arguments -contains 'push' }
    }

    It 'item 3: a filter the mapper assigns in .gitattributes never runs on the host' {
      $marker = Join-Path $TestDrive "filter-$([guid]::NewGuid().ToString('N'))"
      # Test-scoped config: the clone's own config (the clean host env passes no GIT_CONFIG_GLOBAL through).
      G $script:clone config filter.x.clean "sh -c 'touch $marker; cat'" | Out-Null
      G $script:clone config filter.x.smudge cat | Out-Null
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.gitattributes' "* filter=x`n"; Write-File $Dir 'docs/features/.gitattributes' "* filter=x`n" }
      $null = Map
      Test-Path $marker | Should -BeFalse
    }

    It 'item 4: a file name with control characters is printed escaped' {
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir "src/e$([char]27)[31mvil.ts" 'x' }
      $r = Map
      $r.Code | Should -Be 1
      $r.Text | Should -Match ([regex]::Escape('src/e\x1b[31mvil.ts'))
      $r.Text.Contains([char]27) | Should -BeFalse
    }

    It 'item 5: a card outside the cards folder fails the check' {
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir 'features.yaml' "features:`n  - id: billing`n    paths: [src/app.ts]`n    card: README.md`n" }
      $r = Map
      $r.Code | Should -Be 1
      $r.Text | Should -Match 'README.md'
      $r.Text | Should -Match 'docs/features/'
    }

    It 'item 6: ApNoSandbox says what to do' {
      $script:sandboxBuild = { throw (New-ApError -Id 'ApNoSandbox' -Message 'no sandbox') }
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM alpine`n" }
      $r = Map
      $r.Code | Should -Be 1
      $r.Text | Should -Match 'autopilot doctor'
      $r.Text | Should -Match 'Dockerfile or a \.devcontainer'
    }

    It 'item 6: with sandbox.image set, the PR body says the drafted Dockerfile was not build-tested' {
      New-MapWorld "sandbox:`n  image: node:20`n"
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM alpine`n" }
      (Map).Code | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
        $Name -eq 'gh' -and $Arguments[1] -eq 'create' -and $InputText -match 'not build-tested' -and $InputText -match 'node:20'
      }
    }

    It 'item 6: with sandbox.image auto, the PR body has no such line' {
      $script:draft = { param($Dir) Write-GoodDraft $Dir; Write-File $Dir '.autopilot/Dockerfile' "FROM alpine`n" }
      (Map).Code | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'gh' -and $Arguments[1] -eq 'create' -and $InputText -notmatch 'build-tested' }
    }
  }

  It 'a repo that is not in the config: exit 1, no claude call' {
    $all = @(Invoke-ApMap -Repo 'x/y' -Now $script:Now 2>&1 6>&1)
    ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1) | Should -Be 1
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0
  }
}

Describe 'autopilot map (CLI)' {
  BeforeEach { Mock Invoke-ApMap -ModuleName Autopilot -MockWith { 0 } }
  It 'passes the repo' {
    Invoke-ApCli -Command map -Arguments @('o/r') | Should -Be 0
    Should -Invoke Invoke-ApMap -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Repo -eq 'o/r' -and -not $Refresh }
  }
  It 'passes --refresh, before or after the repo' {
    Invoke-ApCli -Command map -Arguments @('--refresh', 'o/r') | Should -Be 0
    Invoke-ApCli -Command map -Arguments @('o/r', '--refresh') | Should -Be 0
    Should -Invoke Invoke-ApMap -ModuleName Autopilot -Times 2 -Exactly -ParameterFilter { $Repo -eq 'o/r' -and $Refresh }
  }
  It 'usage errors exit 1' {
    Invoke-ApCli -Command map -Arguments @() 2>$null | Should -Be 1
    Invoke-ApCli -Command map -Arguments @('o/r', 'extra') 2>$null | Should -Be 1
    Invoke-ApCli -Command map -Arguments @('o/r', '--bogus') 2>$null | Should -Be 1
    Should -Invoke Invoke-ApMap -ModuleName Autopilot -Times 0
  }
}
