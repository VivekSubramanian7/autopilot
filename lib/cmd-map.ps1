#Requires -Version 7.4
# `autopilot map <owner/repo> [--refresh]` (Task 19A): Claude drafts the repo's knowledge layer (CLAUDE.md, the registry, the
# cards and, when the repo has no sandbox recipe, .autopilot/Dockerfile) in a worktree of its own; autopilot then checks the
# result deterministically, commits it, pushes the new branch and opens a PR. The main clone only fetches; it is never edited.
# Every host git call is hardened (Get-ApHardHostEnv, clean environment; inside the worktree also Get-WtHardGit), so no repo
# hook or repo-controlled setting runs. Claude gets no GitHub credential.
# Exit 0 mapped (or already mapped), 1 usage, config or a failed check, 2 git or gh failure.

# The only inherited variables Claude gets (an allowlist): enough to find its tools, its home and the Keychain login, and
# the locale. Never a token (GH_TOKEN, HOMEBREW_GITHUB_API_TOKEN, NPM_TOKEN, cloud keys) and never the ssh agent.
$script:MapClaudeEnvAllow = '^(HOME|USER|LOGNAME|SHELL|TERM|LANG|LC_[A-Z_]+|TMPDIR|PATH)$'

# The empty tree: with GIT_ATTR_SOURCE pointing at it, host git reads no .gitattributes the mapper wrote (git 2.40+), so no
# filter, diff or merge driver the attributes name can run.
$script:MapEmptyTree = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'

$script:MapPrBody = @'
<!-- autopilot:map -->
`autopilot map` drafted this repo's knowledge layer: `CLAUDE.md`, the feature registry and one card per feature (and, when the repo had no sandbox recipe, `.autopilot/Dockerfile`). autopilot checked that the registry reads, that every path and card exists and that nothing else changed.

This is a draft for you to correct. Edit anything here before you merge, and edit these files freely afterwards: the owner's edits always win. Agents add to the cards' lessons but never undo your changes.
'@

# The environment of the mapper's claude: Get-ApHostEnv without the ssh agent, the allowlisted names, then the auth env.
# Passed with -CleanEnvironment, so nothing else is inherited.
function Get-MapClaudeEnv([hashtable]$AuthEnv) {
  $e = Get-ApHostEnv
  $e.Remove('SSH_AUTH_SOCK')
  $vars = [Environment]::GetEnvironmentVariables()
  foreach ($k in $vars.Keys) {
    if ([string]$k -cmatch $script:MapClaudeEnvAllow -and $vars[$k]) { $e[[string]$k] = [string]$vars[$k] }
  }
  foreach ($k in $AuthEnv.Keys) { $e[[string]$k] = [string]$AuthEnv[$k] }
  $e
}

# Host git for the map flow: the hardened clean environment, plus no attributes from the worktree (GIT_ATTR_SOURCE) and no
# global attributes file. Returns the result; Invoke-MapGit throws on a non-zero exit.
function Invoke-MapGitRaw([string[]]$GitArgs) {
  $e = Get-ApHardHostEnv
  $n = [int]$e['GIT_CONFIG_COUNT']
  $e["GIT_CONFIG_KEY_$n"] = 'core.attributesFile'
  $e["GIT_CONFIG_VALUE_$n"] = '/dev/null'
  $e['GIT_CONFIG_COUNT'] = "$($n + 1)"
  $e['GIT_ATTR_SOURCE'] = $script:MapEmptyTree
  Invoke-ApExternal -Name 'git' -Arguments $GitArgs -Environment $e -CleanEnvironment
}

function Invoke-MapGit([string[]]$GitArgs) {
  $r = Invoke-MapGitRaw $GitArgs
  if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git $($GitArgs -join ' ') exited $($r.ExitCode): $(([string]$r.StdErr).Trim())")) }
  $r
}

# Splits git's -z output into its fields.
function Split-MapZ([string]$Text) { [string[]]@(([string]$Text).Split([char]0) | Where-Object { $_ -ne '' }) }

# The first free branch: <prefix>knowledge-map, then -<yyyyMMdd>, then -<yyyyMMdd>-2, -3, ... A name is taken when the local
# branch, origin's branch (after the fetch) or its worktree folder exists. Returns @{ Branch; Path }.
function Get-MapBranch([string]$Clone, [string]$Workspace, [string]$Repo, [string]$Prefix, [DateTimeOffset]$Now) {
  $base = "${Prefix}knowledge-map"
  $day = $Now.ToUniversalTime().ToString('yyyyMMdd', [cultureinfo]::InvariantCulture)
  $names = @($base, "$base-$day") + @(2..99 | ForEach-Object { "$base-$day-$_" })
  foreach ($b in $names) {
    $path = Get-ApWorktreePath -Workspace $Workspace -Repo $Repo -Branch $b
    if (Test-Path -LiteralPath $path) { continue }
    if (Test-WtRef $Clone "refs/heads/$b") { continue }
    if (Test-WtRef $Clone "refs/remotes/origin/$b") { continue }
    return @{ Branch = $b; Path = $path }
  }
  throw (New-ApError -Id 'ApWorktreeError' -Message "Every branch name from $base to $base-$day-99 is taken.")
}

# Stages the mapper's work and writes it as a tree. Everything later (the checks, the commit, the push) uses that tree id
# only, never HEAD, the index or the work tree again: a leftover process may still change those. Returns @{ Tree; Errors }.
function New-MapTree([string[]]$Hard, [string]$Base, [string]$Branch) {
  $head = ([string](Invoke-MapGit ($Hard + @('rev-parse', '--verify', 'HEAD^{commit}'))).StdOut).Trim()
  $ref = ([string](Invoke-MapGitRaw ($Hard + @('symbolic-ref', '-q', 'HEAD'))).StdOut).Trim()
  if ($head -cne $Base -or $ref -cne "refs/heads/$Branch") {
    return @{ Tree = $null; Errors = @("The mapper moved HEAD or committed; it must only write files (HEAD is $head on '$ref').") }
  }
  [void](Invoke-MapGit ($Hard + @('add', '-A')))
  $tree = ([string](Invoke-MapGit ($Hard + @('write-tree'))).StdOut).Trim()
  if ($tree -cnotmatch '^[0-9a-f]{40}([0-9a-f]{24})?$') { throw (New-ApError -Id 'ApExternalError' -Message "git write-tree returned '$tree'.") }
  @{ Tree = $tree; Errors = @() }
}

# The deterministic checks of one tree against the base commit. Returns the list of problems; empty means good. Sets
# $State.Dockerfile when an allowed .autopilot/Dockerfile was drafted. $Secrets: values no knowledge file may contain.
function Test-MapTree([string[]]$Hard, [string]$Base, [string]$Tree, $RepoConfig, [bool]$DockerAllowed, [hashtable]$State, [string[]]$Secrets) {
  $errors = [System.Collections.Generic.List[string]]::new()
  $registryPath = [string]$RepoConfig['knowledge']['registry']
  $cardsDir = ([string]$RepoConfig['knowledge']['cards_dir']).TrimEnd('/')

  # --raw -z: ':<old mode> <new mode> <old sha> <new sha> <status>' then the path, NUL-separated (no name can spoof it).
  $raw = Split-MapZ (Invoke-MapGit ($Hard + @('diff-tree', '-r', '--raw', '-z', '--no-renames', '--ignore-submodules=none', '--no-abbrev', $Base, $Tree, '--'))).StdOut
  $changed = [System.Collections.Generic.List[hashtable]]::new()
  for ($i = 0; $i -lt $raw.Count - 1; $i++) {
    if (-not $raw[$i].StartsWith(':')) { continue }
    $f = $raw[$i].Substring(1).Split(' ')
    $changed.Add(@{ OldMode = $f[0]; NewMode = $f[1]; NewSha = $f[3]; Path = $raw[$i + 1] })
    $i++
  }
  if (-not $changed.Count) { $errors.Add('The mapper changed nothing.') }
  foreach ($c in $changed) {
    $p = $c.Path
    $ok = $p -ceq 'CLAUDE.md' -or $p -ceq $registryPath -or ($cardsDir -and $p.StartsWith("$cardsDir/", [StringComparison]::Ordinal)) -or
      ($DockerAllowed -and $p -ceq '.autopilot/Dockerfile')
    if (-not $ok) {
      $why = if ($p -ceq '.autopilot/Dockerfile') { ' (the repo already had .autopilot/Dockerfile or a .devcontainer/ folder)' } else { '' }
      $errors.Add("The mapper changed '$p', which is not a knowledge file$why. It may write only CLAUDE.md, $registryPath, $cardsDir/** and a new .autopilot/Dockerfile.")
    }
    if (@($c.OldMode, $c.NewMode) | Where-Object { $_ -in '120000', '160000' }) {
      $errors.Add("'$p' is a symbolic link or a submodule; the knowledge files must be plain files.")
      continue
    }
    if ($c.NewMode -eq '000000') { continue }
    if ($p -ceq '.autopilot/Dockerfile' -and $DockerAllowed) { $State.Dockerfile = $true }
    # No secret in what would be pushed: the project's patterns and the values of Claude's own auth env. The value is never shown.
    $text = [string](Invoke-MapGit ($Hard + @('cat-file', 'blob', $c.NewSha))).StdOut
    if ((Test-ApContainsSecret $text) -or @($Secrets | Where-Object { $_ -and $_.Length -ge 8 -and $text.Contains($_) }).Count) {
      $errors.Add("'$p' appears to contain a secret or token; autopilot never commits one.")
    }
  }
  if ($errors.Count) { return $errors }

  # The registry and the file list come from the tree itself, never from the file system.
  $blob = Invoke-MapGitRaw ($Hard + @('cat-file', 'blob', "${Tree}:$registryPath"))
  $text = if ($blob.ExitCode -eq 0) { [string]$blob.StdOut } else { $null }
  $registry = Read-ApRegistry -Text $text
  foreach ($e in @($registry.Errors)) { $errors.Add("${registryPath}: $($e.Path): $($e.Message)") }
  if (-not $registry.Errors.Count -and -not $registry.Features.Count) { $errors.Add("$registryPath lists no features.") }
  $files = Split-MapZ (Invoke-MapGit ($Hard + @('ls-tree', '-r', '--name-only', '-z', $Tree))).StdOut
  foreach ($id in @($registry.Features.Keys | Sort-Object)) {
    $f = $registry.Features[$id]
    if (-not @($f.Paths).Count) { $errors.Add("Feature '$id' has no paths.") }
    foreach ($p in @($f.Paths)) {
      $shape = Get-ApTouchShapeError $p
      if ($shape) { $errors.Add("Feature '$id': $shape"); continue }
      if (-not @($files | Where-Object { Test-ApPathOverlap $p $_ }).Count) { $errors.Add("Feature '$id': the path '$p' matches no file.") }
    }
    $card = if ($f.Card) { [string]$f.Card } else { "$cardsDir/$id.md" }
    if (-not $card.StartsWith("$cardsDir/", [StringComparison]::Ordinal) -or $card.Contains('..')) {
      $errors.Add("Feature '$id': the card '$card' must be under $cardsDir/.")
    } elseif ($files -cnotcontains $card) { $errors.Add("Feature '$id': the card '$card' does not exist.") }
  }
  $errors
}

function Invoke-ApMap {
  [CmdletBinding()]
  [OutputType([int])]
  param(
    [Parameter(Mandatory)][string]$Repo,
    [switch]$Refresh,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
  )
  $fail = { param([string]$Msg) Write-Error -Message (Protect-ApText (ConvertTo-ApPrintable "autopilot map: $Msg")) -ErrorAction Continue }
  $made = $null   # @{ Branch; Path } once the worktree exists
  $leftAt = { if ($made) { Write-Host "autopilot map: left for inspection: branch $($made.Branch), worktree $($made.Path). Nothing was pushed." } }
  try {
    if ($Repo -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { & $fail "the repo must be <owner>/<repo>, got '$Repo'."; return 1 }
    $config = Read-ApCommandConfig
    $rc = Get-ApRepoConfig -Config $config -Repo $Repo
    $workspace = [string]$config['workspace']
    $clone = Join-Path $workspace ($Repo -replace '/', '__')
    if (-not (Test-Path -LiteralPath $clone -PathType Container)) { & $fail "the clone of $Repo is missing: $clone. Run ``autopilot apply`` first."; return 1 }

    $snap = Get-ApCommandSnapshot $config $Repo $Now
    if ($null -ne $snap.RegistryText -and -not $Refresh) {
      Write-Host "autopilot map: $Repo is already mapped; use --refresh to propose updates."
      return 0
    }
    $default = [string]$snap.DefaultBranch
    $prefix = [string]$rc['jobs']['issues_to_prs']['branch_prefix']
    foreach ($ref in $default, $prefix) {
      if ($ref -cmatch '^-|[\s\x00-\x1f]|\.\.') { throw (New-ApError -Id 'ApWorktreeError' -Message "Refusing the ref name '$ref'.") }
    }
    $stamp = $Now.ToUniversalTime().ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
    $authEnv = Get-ApClaudeAuthEnv

    # The main clone only fetches; the work happens in a new worktree on a new branch cut from origin/<default>.
    [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('fetch', '--prune')))
    $pick = Get-MapBranch $clone $workspace $Repo $prefix $Now
    [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '-b', $pick.Branch, $pick.Path, "origin/$default")))
    $made = $pick
    $admin = Get-WtAdminDir $clone $pick.Path
    if (-not $admin) { throw (New-ApError -Id 'ApWorktreeError' -Message "The new worktree $($pick.Path) is not registered by the clone.") }
    $hard = [string[]](Get-WtHardGit $admin $pick.Path)
    $base = ([string](Invoke-MapGit ($hard + @('rev-parse', '--verify', 'HEAD^{commit}'))).StdOut).Trim()
    $tracked = Split-MapZ (Invoke-MapGit ($hard + @('ls-tree', '-r', '--name-only', '-z', $base))).StdOut
    $dockerAllowed = -not @($tracked | Where-Object { $_ -ceq '.autopilot/Dockerfile' -or $_.StartsWith('.devcontainer/', [StringComparison]::Ordinal) }).Count

    # Claude, headless, in the worktree; same process-group handling as `autopilot run`.
    $prompt = (New-ApPrompts -Config $config).Mapper
    $log = Join-Path (Get-ApPaths).Logs "map-$($Repo -replace '/', '__')-$stamp.log"
    $command = [string[]](@(Get-ApProcessGroupWrapper) + @('claude', '-p', $prompt, '--model', [string]$config['models']['mapper']) + $ApClaudeHeadlessArgs)
    $timeout = ConvertFrom-ApDuration ([string]$config['run']['task_timeout'])
    $started = @{ Id = 0; Reaped = $false }
    try {
      $result = Invoke-ApExternalStreaming -Name $command[0] -Arguments @($command | Select-Object -Skip 1) -WorkingDirectory $pick.Path `
        -Environment (Get-MapClaudeEnv $authEnv) -CleanEnvironment -Timeout $timeout -LogPath $log `
        -OnStarted { param($ProcessId) $started.Id = $ProcessId }.GetNewClosure() `
        -OnExited { if ($started.Id -gt 1) { Stop-ApProcessGroup -Id $started.Id; $started.Reaped = $true } }
    } finally {
      if ($started.Id -gt 1 -and -not $started.Reaped) { Stop-ApProcessGroup -Id $started.Id }   # backstop: timeout, or an exception
    }
    if ($result.ExitCode -ne 0) {
      $why = if ($result.TimedOut) { "timed out after $timeout" } else { "exited $($result.ExitCode)" }
      & $fail "claude $why; see $log."
      & $leftAt
      return 1
    }

    $state = @{ Dockerfile = $false }
    $nt = New-MapTree $hard $base $pick.Branch
    $errors = @($nt.Errors)
    $tree = $nt.Tree
    if (-not $errors.Count) { $errors = @(Test-MapTree $hard $base $tree $rc $dockerAllowed $state ([string[]]@($authEnv.Values))) }
    $image = [string]$rc['sandbox']['image']
    if (-not $errors.Count -and $state.Dockerfile) {
      try { [void](Invoke-ApSandboxBuild -Repo $Repo -WorktreePath $pick.Path) }
      catch {
        $errors = @(if ($_.FullyQualifiedErrorId -eq 'ApNoSandbox') {
            "The drafted .autopilot/Dockerfile cannot be build-tested: there is no sandbox ($($_.Exception.Message)). Enable or install the sandbox as ``autopilot doctor`` describes and run ``autopilot map`` again, or add a Dockerfile or a .devcontainer/ to the repo first."
          } else { "The drafted .autopilot/Dockerfile does not build: $($_.Exception.Message)" })
      }
    }
    if ($errors.Count) {
      & $fail "the mapper's draft failed the checks:"
      foreach ($e in $errors) { Write-Host (Protect-ApText (ConvertTo-ApPrintable "  - $e")) }
      & $leftAt
      return 1
    }

    # The commit is built from the verified tree id alone, with the base as its only parent; HEAD and the index play no part.
    $msg = "docs: knowledge layer (autopilot map)`n`nAutopilot-Run: map-$stamp`n"
    $sha = ([string](Invoke-MapGit ($hard + @('commit-tree', $tree, '-p', $base, '-m', $msg.TrimEnd()))).StdOut).Trim()
    $check = ([string](Invoke-MapGit ($hard + @('rev-parse', '--verify', "$sha^{tree}"))).StdOut).Trim()
    if ($sha -cnotmatch '^[0-9a-f]{40}([0-9a-f]{24})?$' -or $check -cne $tree) { throw (New-ApError -Id 'ApExternalError' -Message "git commit-tree returned '$sha', which does not hold the verified tree.") }
    # Push that commit to a new branch with the push command's fixed settings; never forced (the branch must not exist on origin).
    $push = [string[]]($hard + $script:PushHardConfig)
    $remote = Invoke-MapGit ($push + @('ls-remote', '--heads', 'origin', "refs/heads/$($pick.Branch)"))
    if (([string]$remote.StdOut).Trim()) { throw (New-ApError -Id 'ApExternalError' -Message "origin already has $($pick.Branch); autopilot never force-pushes.") }
    [void](Invoke-MapGit ($push + @('push', '--no-verify', '--no-recurse-submodules', '--porcelain', 'origin', "${sha}:refs/heads/$($pick.Branch)")))
    $made = $null   # pushed: from here a failure is a gh one
    # The local branch follows, for inspection only; a failure here changes nothing that was pushed.
    [void](Invoke-MapGitRaw ($hard + @('update-ref', "refs/heads/$($pick.Branch)", $sha, $base)))
    Write-Host "autopilot map: pushed $($pick.Branch) ($sha)."

    $me = ([string](Invoke-HcGhChecked @('api', 'user', '--jq', '.login')).StdOut).Trim()
    $who = @(@($config['reviewers']) | Where-Object { $_ -and [string]$_ -ine $me } | ForEach-Object { [string]$_ })
    $gh = @('pr', 'create', '--repo', $Repo, '--base', $default, '--head', $pick.Branch, '--title=autopilot: knowledge layer', '--body-file', '-')
    if ($who.Count) { $gh += @('--reviewer', ($who -join ',')) }
    $body = $script:MapPrBody
    if ($state.Dockerfile -and $image -cne 'auto') {
      $body += "`nNote: ``sandbox.image`` is set to ``$image``, so the drafted ``.autopilot/Dockerfile`` was not build-tested; the sandbox uses that image instead.`n"
    }
    $pr = Invoke-HcGhChecked ([string[]]$gh) $body
    Write-Host ([string]$pr.StdOut).Trim()
    0
  } catch {
    & $fail $_.Exception.Message
    & $leftAt
    switch ($_.FullyQualifiedErrorId) { 'ApConfigError' { 1 } 'ApAuthError' { 1 } default { 2 } }
  }
}
