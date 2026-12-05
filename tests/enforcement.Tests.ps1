BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force   # pre-flight F3
  function script:Cfg([hashtable]$Override = @{}) {
    $base = Merge-ApHashtable -Base (Get-ApDefaultConfig) -Override @{ repos = @(@{ name = 'o/a' }, @{ name = 'o/b' }) }
    Merge-ApHashtable -Base $base -Override $Override
  }
  function script:Ok($Out = '', $Err = '') { [pscustomobject]@{ ExitCode = 0; StdOut = $Out; StdErr = $Err } }
  function script:Bad($Err) { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = $Err } }
  function script:Real([string]$Path) { (Resolve-ApPathManual $Path).TrimEnd('/') }
  # A Claude Code Bash rule pattern as a regex: `*` is any text, and a trailing ` *` may also match nothing.   # spike: M5
  function script:Test-BashRule([string]$Pattern, [string]$Command) {
    $rx = [regex]::Escape($Pattern) -replace '\\ \\\*$', '(?: .*)?' -replace '\\\*', '.*'
    $Command -cmatch "^$rx$"
  }
}

Describe 'Get-ApDenyRules' {
  It 'always denies pushes to main and force-pushes' {
    $r = Get-ApDenyRules -Config (Cfg)
    $r | Should -Contain 'Bash(git push * main)'
    $r | Should -Contain 'Bash(git push *:main)'
    $r | Should -Contain 'Bash(git push *--force*)'
    $r | Should -Contain 'Bash(git push * +*)'
  }
  It 'denies pushes to every configured base branch' {
    (Get-ApDenyRules -Config (Cfg @{ pr_scope = @{ base_branches = @('main', 'release') } })) | Should -Contain 'Bash(git push * release *)'
  }
  It 'denies the git and gh commands that escape the sandbox or change credentials' {
    $r = Get-ApDenyRules -Config (Cfg)
    foreach ($x in 'Bash(git -c *)', 'Bash(git config *)', 'Bash(git worktree *)', 'Bash(git submodule *)', 'Bash(gh alias *)',
      'Bash(gh extension *)', 'Bash(gh auth *)', 'Bash(git push *--receive-pack*)', 'Bash(gh *--web*)') { $r | Should -Contain $x }
  }
  It 'includes the merge rules when merge is off everywhere' {
    $r = Get-ApDenyRules -Config (Cfg)
    $r | Should -Contain 'Bash(gh pr merge *)'
    $r | Should -Contain 'Bash(autopilot merge*)'
  }
  It 'drops the autopilot merge rule when merge is allowed in one repo; raw gh pr merge stays denied' {
    $cfg = Cfg @{ repos = @(@{ name = 'o/a' }, @{ name = 'o/b'; merge = @{ allowed = $true } }) }
    $r = Get-ApDenyRules -Config $cfg
    $r | Should -Not -Contain 'Bash(autopilot merge*)'
    $r | Should -Contain 'Bash(gh pr merge *)'
  }
  It 'Task 12 ruling 3 item 1: denies the autopilot commands an agent must never run' {
    $r = Get-ApDenyRules -Config (Cfg)
    foreach ($c in 'apply', 'setup', 'run', 'resume', 'doctor', 'map') { $r | Should -Contain "Bash(autopilot $c*)" }
  }
  It 'Review Focus 11: denies the Docker-host tools on macOS' -Skip:(-not $IsMacOS) {
    $r = Get-ApDenyRules -Config (Cfg)
    foreach ($c in 'docker', 'colima', 'limactl', 'launchctl', 'sudo') { $r | Should -Contain "Bash($c *)" }
  }
  It 'has no duplicates' {
    $r = @(Get-ApDenyRules -Config (Cfg))
    @($r | Select-Object -Unique).Count | Should -Be $r.Count
  }
}

Describe 'Edit and Read rules for the Claude tools' {
  # The Write/Edit/Read tools are not Bash, so the Seatbelt lists may not cover them: the same paths are denied as tool rules.
  BeforeAll {
    $script:C = Cfg @{ workspace = '/ws' }
    $script:OldHome = $env:AUTOPILOT_HOME
    $env:AUTOPILOT_HOME = Join-Path $TestDrive 'rules-data'
    [void](New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME -Force)
  }
  AfterAll { if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome } }
  It 'denies Edit of the git config and hook paths and of the worktree .git file' {
    $r = Get-ApDenyRules -Config $C
    foreach ($p in '/ws/*/.git/config', '/ws/*/.git/hooks/**', '/ws/**/.wt/*/.git', "$(Real $HOME)/.gitconfig") { $r | Should -Contain "Edit(/$p)" }
  }
  It 'denies Read of the secret paths' {
    $r = Get-ApDenyRules -Config $C
    $r | Should -Contain "Read(/$(Real $HOME)/.ssh/**)"
    $r | Should -Contain "Read(/$(Real $HOME)/.colima/**)"
  }
  It 'Task 12 ruling 3 item 10: denies Read of the other credential stores on macOS' -Skip:(-not $IsMacOS) {
    $r = Get-ApDenyRules -Config $C
    foreach ($p in '.netrc', '.git-credentials', '.npmrc', '.pypirc', '.docker', '.aws', '.gnupg', '.config/gcloud') {
      $r | Should -Contain "Read(/$(Real $HOME)/$p)"
    }
    $r | Should -Contain "Read(/$(Real $HOME)/.aws/**)"
  }
  It 'Task 12 ruling 3 item 9: denies Edit of Claude''s settings, the shell start-up files, LaunchAgents and the whole data dir' -Skip:(-not $IsMacOS) {
    $r = Get-ApDenyRules -Config $C
    $h = Real $HOME
    foreach ($p in "$h/.claude/**", "$h/.claude.json", "$h/.zshenv", "$h/.zprofile", "$h/.zshrc", "$h/.zlogin", "$h/.bash_profile",
      "$h/.bashrc", "$h/.profile", "$h/Library/LaunchAgents/**", "$(Real (Get-ApPaths).Home)/**") { $r | Should -Contain "Edit(/$p)" }
  }
  It 'M3: denies writes to ~/.local/bin (the autopilot launcher) and ~/.local/share/claude (the Claude install) in the sandbox and as Edit rules' -Skip:(-not $IsMacOS) {
    $h = Real $HOME
    $cfg = $C
    $deny = @(& (Get-Module Autopilot) { param($c) (Get-EnfSandboxPaths $c).DenyWrite } $cfg)
    $r = Get-ApDenyRules -Config $C
    foreach ($p in "$h/.local/bin/**", "$h/.local/share/claude/**") {
      $deny | Should -Contain $p
      $r | Should -Contain "Edit(/$p)"
    }
  }
  It 'Task 12 ruling 3 item 9: allows each excluded autopilot command, Edit of the bodies folder and worktrees, Read of the workspace and data dir (spike M2)' {
    $data = Real (Get-ApPaths).Home
    $want = @($ApSandboxExcludedCommands | ForEach-Object { "Bash($_)" }) +
      @('Edit(//ws/.autopilot-bodies/**)', 'Edit(//ws/*/.wt/**)', 'Read(//ws/**)', "Read(/$data/**)")
    Get-ApAllowRules -Config $C | Should -Be $want
    $m = Cfg @{ workspace = '/ws'; repos = @(@{ name = 'o/a'; merge = @{ allowed = $true } }) }
    Get-ApAllowRules -Config $m | Should -Contain 'Bash(autopilot merge *)'
    Get-ApAllowRules -Config $C | Should -Not -Contain 'Bash(autopilot merge *)'
  }
  It 'plans allow rules like deny rules: Area claude-allow, only managed rules removed' {
    $c = @(Get-ApAllowRuleChanges -SettingsJson '{"permissions":{"allow":["Mine","Old"]}}' -Managed @('Old') -Desired @('A'))
    $c[0].Area | Should -Be 'claude-allow'
    $c[0].Add | Should -Be @('A')
    $c[0].Remove | Should -Be @('Old')
    @(Get-ApAllowRuleChanges -SettingsJson '{"permissions":{"allow":["A"]}}' -Managed @('A') -Desired @('A')).Count | Should -Be 0
  }
}

Describe 'Get-ApDenyRuleChanges' {
  It 'adds the missing rules and keeps the user''s own' {
    $json = '{"permissions":{"deny":["Bash(rm -rf *)"]}}'
    $c = @(Get-ApDenyRuleChanges -SettingsJson $json -Managed @() -Desired @('A', 'B'))
    $c.Count | Should -Be 1
    $c[0].Area | Should -Be 'claude-deny'
    $c[0].Add | Should -Be @('A', 'B')
    @($c[0].Remove).Count | Should -Be 0
    $c[0].Managed | Should -Be @('A', 'B')
  }
  It 'removes only managed rules that are no longer wanted' {
    $json = '{"permissions":{"deny":["A","Old","Mine"]}}'
    $c = @(Get-ApDenyRuleChanges -SettingsJson $json -Managed @('A', 'Old') -Desired @('A'))
    $c[0].Remove | Should -Be @('Old')
    @($c[0].Add).Count | Should -Be 0
    $c[0].Managed | Should -Be @('A')
  }
  It 'never removes a rule it does not manage' {
    $json = '{"permissions":{"deny":["Mine"]}}'
    @(Get-ApDenyRuleChanges -SettingsJson $json -Managed @() -Desired @()).Count | Should -Be 0
  }
  It 'does not claim a wanted rule the user already had' {
    $c = @(Get-ApDenyRuleChanges -SettingsJson '{"permissions":{"deny":["A"]}}' -Managed @() -Desired @('A', 'B'))
    $c[0].Add | Should -Be @('B')
    $c[0].Managed | Should -Be @('B')
  }
  It 'plans nothing for an identical state' {
    $json = '{"permissions":{"deny":["Mine","A","B"]},"model":"opus"}'
    @(Get-ApDenyRuleChanges -SettingsJson $json -Managed @('A', 'B') -Desired @('A', 'B')).Count | Should -Be 0
  }
  It 'treats a missing settings file as empty' {
    $c = @(Get-ApDenyRuleChanges -SettingsJson '' -Managed @() -Desired @('A'))
    $c[0].Add | Should -Be @('A')
  }
}

Describe 'Get-ApRulesetPayload' {
  It 'matches the spec' {
    $p = Get-ApRulesetPayload
    $p.name | Should -Be 'autopilot: protect main'
    $p.target | Should -Be 'branch'
    $p.enforcement | Should -Be 'active'
    $p.conditions.ref_name.include | Should -Be @('~DEFAULT_BRANCH')
    @($p.conditions.ref_name.exclude).Count | Should -Be 0
    ($p.rules | ForEach-Object { $_.type }) | Should -Be @('deletion', 'non_fast_forward', 'pull_request')
    $pr = $p.rules | Where-Object { $_.type -eq 'pull_request' }
    $pr.parameters.required_approving_review_count | Should -Be 0
  }
}

Describe 'the agent-shell sandbox' {
  BeforeAll {
    $script:Ws = Join-Path $TestDrive 'ws'
    $script:Tmp = Join-Path $TestDrive 'tmp'
    $script:Data = Join-Path $TestDrive 'data'
    $script:SettingsPath = Join-Path $TestDrive 'claude/settings.json'
    foreach ($d in $Ws, $Tmp, $Data) { [void](New-Item -ItemType Directory -Path $d -Force) }
    $script:OldHome = $env:AUTOPILOT_HOME
    $env:AUTOPILOT_HOME = $Data
    $plat = Get-ApPlatformPaths
    $plat.TempDir = "$Tmp/"
    $plat.ClaudeSettingsPath = $SettingsPath
    Mock Get-ApPlatformPaths -ModuleName Autopilot -MockWith { $plat.Clone() }.GetNewClosure()
    function script:SbCfg([hashtable]$Override = @{}) { Cfg (Merge-ApHashtable -Base @{ workspace = $script:Ws } -Override $Override) }
  }
  AfterAll { if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome } }
  AfterEach { Remove-Item -LiteralPath $SettingsPath -Force -ErrorAction SilentlyContinue }

  It 'is off when agent_shell is false' {
    Get-ApAgentShellSandboxSettings -Config (SbCfg @{ sandbox = @{ agent_shell = $false } }) | Should -BeNullOrEmpty
    @(Get-ApSandboxSettingsChange -SettingsJson '{}' -Config (SbCfg @{ sandbox = @{ agent_shell = $false } })).Count | Should -Be 0
  }
  It 'is off for auto when the platform failed its spike check' {
    Mock Get-ApPlatformDefaults -ModuleName Autopilot -MockWith { @{ AgentShell = $true; AgentShellSupported = $false } }
    Get-ApAgentShellSandboxSettings -Config (SbCfg) | Should -BeNullOrEmpty
  }
  It 'Review Focus 11: auto on macOS gives a claude-sandbox change matching the golden block' -Skip:(-not $IsMacOS) {
    $c = @(Get-ApSandboxSettingsChange -SettingsJson '{"theme":"dark"}' -Config (SbCfg))
    $c.Count | Should -Be 1
    $c[0].Area | Should -Be 'claude-sandbox'
    $json = ConvertTo-Json -InputObject $c[0].To -Depth 10
    foreach ($pair in @(@((Real $Ws), '<W>'), @((Real $Tmp), '<TMP>'), @((Real $Data), '<DATA>'), @((Real $HOME), '<HOME>'))) {
      $json = $json.Replace($pair[0], $pair[1])
    }
    $json | Should -Be (Get-Content -LiteralPath "$PSScriptRoot/golden/claude-sandbox-macos.json" -Raw).TrimEnd()
    $c[0].To.filesystem.denyRead | Should -Contain "$(Real $HOME)/.colima/**"
    $c[0].To.filesystem.denyWrite | Should -Contain "$(Real $HOME)/.colima/**"
    $c[0].To.filesystem.denyRead | Should -Contain "$(Real $HOME)/Library/Keychains"
    $c[0].To.excludedCommands | Should -Contain 'autopilot post *'
  }
  It 'pre-flight F36: writes the real TempDir in its /private/var form' -Skip:(-not $IsMacOS) {
    $plat = Get-ApPlatformPaths
    $plat.TempDir = [IO.Path]::GetTempPath()
    Mock Get-ApPlatformPaths -ModuleName Autopilot -MockWith { $plat.Clone() }.GetNewClosure()
    $plat.TempDir | Should -BeLike '/var/*'
    (Get-ApAgentShellSandboxSettings -Config (SbCfg)).filesystem.allowWrite | Should -Contain ('/private' + $plat.TempDir.TrimEnd('/'))
  }
  It 'leaves allowUnixSockets unset and binds no local ports' {
    $b = Get-ApAgentShellSandboxSettings -Config (SbCfg)
    $b.network.Contains('allowUnixSockets') | Should -BeFalse
    $b.network.Contains('allowAllUnixSockets') | Should -BeFalse
    $b.network.allowLocalBinding | Should -BeFalse
    $b.network.allowedDomains | Should -Be $ApSandboxRegistries
    $b.allowUnsandboxedCommands | Should -BeFalse
  }
  It 'Task 12 ruling 3 item 1: excludes exactly the allowlisted autopilot subcommands' {
    $list = @('autopilot post *', 'autopilot push *', 'autopilot label *', 'autopilot read *', 'autopilot sandbox run *', 'autopilot sandbox build *',
      'autopilot plan validate *', 'autopilot scope *', 'autopilot sweep', 'autopilot queue *', 'autopilot lock *', 'autopilot worktree prepare *',
      'autopilot state audited *')
    (Get-ApAgentShellSandboxSettings -Config (SbCfg)).excludedCommands | Should -Be $list
    (Get-ApAgentShellSandboxSettings -Config (SbCfg @{ merge = @{ allowed = $true } })).excludedCommands | Should -Be ($list + 'autopilot merge *')
  }
  It 'Task 12 ruling 3: no raw git or gh ever runs outside the sandbox (model of Claude''s matcher, spike M5)' {
    $ex = (Get-ApAgentShellSandboxSettings -Config (SbCfg @{ merge = @{ allowed = $true } })).excludedCommands
    @($ex | Where-Object { $_ -notlike 'autopilot *' }) | Should -BeNullOrEmpty
    foreach ($cmd in 'git push origin HEAD', 'gh pr view 1', 'gh api repos/o/r', 'gh pr merge 1 --squash', 'autopilot apply', 'autopilot map --repo o/r') {
      @($ex | Where-Object { Test-BashRule $_ $cmd }) | Should -BeNullOrEmpty -Because "'$cmd' must stay in the sandbox"
    }
  }
  It 'Task 12 ruling 3 item 12: every autopilot command in the rendered prompts runs outside the sandbox and no deny rule blocks it (model of Claude''s matcher, spike M5)' {
    $cfg = SbCfg @{ merge = @{ allowed = $true }; reviewers = @('someone'); jobs = @{ update_from_main = @{ on = $true } } }
    $ex = (Get-ApAgentShellSandboxSettings -Config $cfg).excludedCommands
    $deny = @(Get-ApDenyRules -Config $cfg | Where-Object { $_ -like 'Bash(*)' } | ForEach-Object { $_.Substring(5, $_.Length - 6) })
    $p = New-ApPrompts -Config $cfg
    # The mapper is started by `autopilot map` and names it; it runs no autopilot command itself.
    $text = (@($p.Run, $p.Planner, $p.Worker) + @($p.Agents.Values)) -join "`n"
    $found = @([regex]::Matches($text, '`(autopilot [^`\n]+)`') | ForEach-Object { $_.Groups[1].Value }) +
      @([regex]::Matches($text, '(?m)^\s*(autopilot .+)$') | ForEach-Object { $_.Groups[1].Value }) | Sort-Object -Unique
    # Not commands: the stderr prefix of `autopilot sandbox run`, and the log issue's title.
    $found = @($found | Where-Object { $_ -cnotin 'autopilot sandbox:', 'autopilot log' })
    foreach ($sub in 'post', 'push', 'label', 'read', 'merge', 'sandbox run', 'plan validate', 'scope', 'sweep', 'queue', 'lock', 'worktree prepare', 'state audited') {
      @($found | Where-Object { $_ -like "autopilot $sub*" }).Count | Should -BeGreaterThan 0 -Because "the prompts use autopilot $sub"
    }
    foreach ($cmd in $found) {
      @($deny | Where-Object { Test-BashRule $_ $cmd }) | Should -BeNullOrEmpty -Because "no deny rule may block '$cmd'"
      @($ex | Where-Object { Test-BashRule $_ $cmd }).Count | Should -BeGreaterThan 0 -Because "'$cmd' must be an allowlisted autopilot subcommand"
    }
  }
  It 'Task 12 ruling 3 items 8 and 12: no rendered prompt tells an agent to run gh or git push, fetch, pull, clone or remote' {
    foreach ($cfg in (SbCfg), (SbCfg @{ merge = @{ allowed = $true }; reviewers = @('someone'); jobs = @{ update_from_main = @{ on = $true }; review_prs = @{ on = $true } } })) {
      $p = New-ApPrompts -Config $cfg
      foreach ($t in @($p.Run, $p.Planner, $p.Worker, $p.Mapper) + @($p.Agents.Values)) {
        $spans = @([regex]::Matches($t, '`([^`\n]+)`') | ForEach-Object { $_.Groups[1].Value }) +
          @([regex]::Matches($t, '(?m)^\s*((?:gh|git) .+)$') | ForEach-Object { $_.Groups[1].Value })
        foreach ($sp in $spans) {
          $sp | Should -Not -Match '^(gh\s|git\s+(push|fetch|pull|clone|remote)\b)' -Because 'agents reach GitHub only through autopilot commands'
        }
      }
    }
  }
  It 'the deny rules still close gh''s file-reading flags and make gh api GET-only, as defence in depth (model of Claude''s matcher, spike M5)' {
    $deny = @(Get-ApDenyRules -Config (SbCfg) | ForEach-Object { $_.Substring(5, $_.Length - 6) })
    foreach ($cmd in 'gh issue edit 5 --body-file /x', 'gh pr edit 5 --body x', 'gh pr edit 5 -b x', 'gh api repos/o/r/issues -F body=@/x',
      'gh api repos/o/r -f x=y', 'gh api graphql --field query=@q', 'gh api x --raw-field a=b', 'gh api x --input /x', 'gh api --input /x x',
      'gh api x -X POST', 'gh api -X PATCH x', 'gh api --method POST x', 'gh issue edit 5 -T t', 'gh issue edit 5 --template t') {
      @($deny | Where-Object { Test-BashRule $_ $cmd }).Count | Should -BeGreaterThan 0 -Because "'$cmd' must be denied"
    }
  }
  It 'allows writes to the bodies folder and only to worktrees one level under each clone (ruling B)' {
    $w = Real $Ws
    $aw = (Get-ApAgentShellSandboxSettings -Config (SbCfg)).filesystem.allowWrite
    $aw | Should -Contain "$w/.autopilot-bodies/**"
    $aw | Should -Contain "$w/*/.wt/**"
    $aw | Should -Not -Contain "$w/**/.wt/**"
  }
  It 'denies writes to every git config and hook path and the worktree .git file' {
    $w = Real $Ws
    $dw = (Get-ApAgentShellSandboxSettings -Config (SbCfg)).filesystem.denyWrite
    foreach ($p in "$w/*/.git/config", "$w/*/.git/hooks/**", "$w/*/.git/info/**", "$w/*/.git/modules/**",
      "$w/*/.git/worktrees/*/config.worktree", "$w/*/.git/worktrees/*/gitdir", "$w/*/.git/worktrees/*/commondir", "$w/**/.wt/*/.git",
      "$(Real $HOME)/.gitconfig", "$(Real $HOME)/.config/git/**", "$(Real $HOME)/.config/gh/**",
      "$(Real $Data)/**") {
      $dw | Should -Contain $p
    }
  }
  It 'C1: denies writes to the main clone''s .git entry, commondir, HEAD, objects/info and shallow, and keeps objects/** writable' {
    $w = Real $Ws
    $fs = (Get-ApAgentShellSandboxSettings -Config (SbCfg)).filesystem
    foreach ($p in "$w/*/.git", "$w/*/.git/commondir", "$w/*/.git/HEAD", "$w/*/.git/objects/info/**", "$w/*/.git/shallow") {
      $fs.denyWrite | Should -Contain $p
    }
    $fs.allowWrite | Should -Contain "$w/*/.git/objects/**"
  }
  It 'denies writes to refs/replace/** in the sandbox and through the Edit tool, while the rest of refs/** stays writable' {
    $w = Real $Ws
    $fs = (Get-ApAgentShellSandboxSettings -Config (SbCfg)).filesystem
    $fs.denyWrite | Should -Contain "$w/*/.git/refs/replace/**"
    $fs.allowWrite | Should -Contain "$w/*/.git/refs/**"
    Get-ApDenyRules -Config (SbCfg) | Should -Contain "Edit(/$w/*/.git/refs/replace/**)"
  }
  It 'C1: the Edit tool rules mirror every new deny path' {
    $w = Real $Ws
    $rules = Get-ApDenyRules -Config (SbCfg)
    foreach ($p in "$w/*/.git", "$w/*/.git/commondir", "$w/*/.git/HEAD", "$w/*/.git/objects/info/**", "$w/*/.git/shallow", "$w/*__*/[!.]*", "$w/*__*/[!.]*/**") {
      $rules | Should -Contain "Edit(/$p)"
    }
  }
  It 'C1: denies writes to every top-level entry of a clone except .wt and .git (model of the glob matcher, spike M7)' {
    $w = Real $Ws
    $dw = (Get-ApAgentShellSandboxSettings -Config (SbCfg)).filesystem.denyWrite
    # A glob as a regex: `**` any text, `*` and `?` within one segment, [!x] a negated class.   # spike: M7
    $rx = {
      param([string]$g)
      $o = ''
      for ($i = 0; $i -lt $g.Length; $i++) {
        $c = $g[$i]
        if ($c -eq '*' -and $i + 1 -lt $g.Length -and $g[$i + 1] -eq '*') { $o += '.*'; $i++ }
        elseif ($c -eq '*') { $o += '[^/]*' }
        elseif ($c -eq '?') { $o += '[^/]' }
        elseif ($c -eq '[') { $j = $g.IndexOf(']', $i); $o += '[' + ($g.Substring($i + 1, $j - $i - 1) -replace '^!', '^') + ']'; $i = $j }
        else { $o += [regex]::Escape([string]$c) }
      }
      "^$o$"
    }
    $denied = { param([string]$Path) @($dw | Where-Object { $Path -cmatch (& $rx $_) }).Count -gt 0 }
    foreach ($p in 'README.md', 'src', 'src/a.c', '.github/workflows/ci.yml', '.gitignore', '.gitmodules', '.gitattributes', '.autopilot/Dockerfile',
      '.devcontainer/devcontainer.json', '.claude/settings.json', '.g', '.gi', '.w', '.wtx', '.wx/y', '.git2', 'new-file') {
      & $denied "$w/o__a/$p" | Should -BeTrue -Because "$p is in the main checkout"
    }
    foreach ($p in '.wt/agent-issue-1-s1/src/a.c', '.wt/x/README.md', '.git/objects/ab/cdef', '.git/refs/heads/agent/x', '.git/worktrees/x/HEAD',
      '.git/worktrees/x/index', '.git/logs/HEAD') {
      & $denied "$w/o__a/$p" | Should -BeFalse -Because "$p must stay writable"
    }
    & $denied "$w/.autopilot-bodies/b.md" | Should -BeFalse -Because 'the bodies folder must stay writable'
  }
  It 'plans nothing when the block is already in place' {
    $block = Get-ApAgentShellSandboxSettings -Config (SbCfg)
    $json = ConvertTo-Json -Depth 10 -InputObject @{ theme = 'dark'; sandbox = $block }
    @(Get-ApSandboxSettingsChange -SettingsJson $json -Config (SbCfg)).Count | Should -Be 0
  }

  Context 'Invoke-ApChange claude-sandbox' {
    It 'writes the managed keys and leaves every other key alone' {
      [void](New-Item -ItemType Directory -Path (Split-Path $SettingsPath) -Force)
      Set-Content -LiteralPath $SettingsPath -Value '{"theme":"dark","permissions":{"deny":["Mine"]},"sandbox":{"enabled":false,"mine":1,"network":{"httpProxyPort":8080,"allowUnixSockets":["/x.sock"]}}}'
      $change = @(Get-ApSandboxSettingsChange -SettingsJson (Get-Content $SettingsPath -Raw) -Config (SbCfg))[0]
      $r = Invoke-ApChange -Change $change
      $r.Finding | Should -BeNullOrEmpty
      $s = Get-Content $SettingsPath -Raw | ConvertFrom-Json -AsHashtable
      $s.theme | Should -Be 'dark'
      $s.permissions.deny | Should -Be @('Mine')
      $s.sandbox.mine | Should -Be 1
      $s.sandbox.enabled | Should -BeTrue
      $s.sandbox.network.httpProxyPort | Should -Be 8080
      $s.sandbox.network.Contains('allowUnixSockets') | Should -BeFalse
      $s.sandbox.excludedCommands | Should -Contain 'autopilot post *'
      @(Get-ChildItem (Split-Path $SettingsPath)).Count | Should -Be 1   # no temp file left behind
    }
  }

  Context 'Invoke-ApChange claude-deny' {
    It 'rewrites permissions.deny and keeps the user''s rules and other keys' {
      [void](New-Item -ItemType Directory -Path (Split-Path $SettingsPath) -Force)
      Set-Content -LiteralPath $SettingsPath -Value '{"model":"opus","permissions":{"allow":["Read"],"deny":["Mine","Old"]}}'
      $r = Invoke-ApChange -Change @{ Area = 'claude-deny'; Action = 'update'; Add = @('New'); Remove = @('Old'); Managed = @('New') }
      $r.Finding | Should -BeNullOrEmpty
      $r.Result | Should -Be @('New')
      $s = Get-Content $SettingsPath -Raw | ConvertFrom-Json -AsHashtable
      $s.model | Should -Be 'opus'
      $s.permissions.allow | Should -Be @('Read')
      $s.permissions.deny | Should -Be @('Mine', 'New')
    }
    It 'claude-allow rewrites permissions.allow the same way' {
      [void](New-Item -ItemType Directory -Path (Split-Path $SettingsPath) -Force)
      Set-Content -LiteralPath $SettingsPath -Value '{"permissions":{"allow":["Read"],"deny":["X"]}}'
      $r = Invoke-ApChange -Change @{ Area = 'claude-allow'; Action = 'update'; Add = @('Edit(//ws/**)'); Remove = @(); Managed = @('Edit(//ws/**)') }
      $r.Result | Should -Be @('Edit(//ws/**)')
      $s = Get-Content $SettingsPath -Raw | ConvertFrom-Json -AsHashtable
      $s.permissions.allow | Should -Be @('Read', 'Edit(//ws/**)')
      $s.permissions.deny | Should -Be @('X')
    }
    It 'creates a missing settings file' {
      $r = Invoke-ApChange -Change @{ Area = 'claude-deny'; Action = 'update'; Add = @('A'); Remove = @(); Managed = @('A') }
      $r.Finding | Should -BeNullOrEmpty
      (Get-Content $SettingsPath -Raw | ConvertFrom-Json -AsHashtable).permissions.deny | Should -Be @('A')
    }
    It 'does not overwrite a settings file that is not valid JSON' {
      [void](New-Item -ItemType Directory -Path (Split-Path $SettingsPath) -Force)
      Set-Content -LiteralPath $SettingsPath -Value '{ not json'
      $r = Invoke-ApChange -Change @{ Area = 'claude-deny'; Action = 'update'; Add = @('A'); Remove = @(); Managed = @('A') }
      $r.Result | Should -BeNullOrEmpty
      $r.Finding.Level | Should -Be 'error'
      $r.Finding.Message | Should -Match 'not valid JSON'
      (Get-Content $SettingsPath -Raw).Trim() | Should -Be '{ not json'
    }
  }
}

Describe 'Invoke-ApChange ruleset' {
  BeforeAll { $script:Rs = @{ Area = 'ruleset'; Action = 'apply'; Repo = 'o/r'; To = (Get-ApRulesetPayload) } }
  It 'creates the ruleset when none has its name' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      if ($Arguments -contains '--paginate') { Ok '[[{"id":3,"name":"other"}]]' } else { Ok '{"id":9}' }
    }
    $r = Invoke-ApChange -Change $Rs
    $r.Finding | Should -BeNullOrEmpty
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter {
      ($Arguments -join '|') -eq 'api|--method|POST|repos/o/r/rulesets|--input|-' -and ($InputText | ConvertFrom-Json).name -eq 'autopilot: protect main' }
  }
  It 'updates the ruleset with the same name' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      if ($Arguments -contains '--paginate') { Ok '[[{"id":7,"name":"autopilot: protect main"}]]' } else { Ok '{"id":7}' }
    }
    $null = Invoke-ApChange -Change $Rs
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter { ($Arguments -join '|') -eq 'api|--method|PUT|repos/o/r/rulesets/7|--input|-' }
  }
  It 'pre-flight F23: a 403 becomes a warning, not a throw' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      if ($Arguments -contains '--paginate') { Ok '[[]]' } else { Bad 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)' }
    }
    $r = Invoke-ApChange -Change $Rs
    $r.Result | Should -BeNullOrEmpty
    $r.Finding.Level | Should -Be 'warning'
    $r.Finding.Message | Should -Match 'HTTP 403'
  }
  It 'a 422 also becomes a warning' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { Bad 'gh: Validation Failed (HTTP 422)' }
    (Invoke-ApChange -Change $Rs).Finding.Level | Should -Be 'warning'
  }
  It 'any other failure is an error finding with a redacted message' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { Bad 'connection refused ghp_abcdefghijklmnopqrstuvwxyz0123' }
    $r = Invoke-ApChange -Change $Rs
    $r.Finding.Level | Should -Be 'error'
    $r.Finding.Message | Should -Not -Match 'ghp_'
  }
}
