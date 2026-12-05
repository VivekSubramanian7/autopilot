#Requires -Version 7.4
# `autopilot map <owner/repo> [--refresh]` (Task 19A): Claude drafts the repo's knowledge layer (CLAUDE.md, the registry, the
# cards and, when the repo has no sandbox recipe, .autopilot/Dockerfile) in a worktree of its own; autopilot then checks the
# result deterministically, commits it, pushes the new branch and opens a PR. The main clone only fetches; it is never edited.
# Every host git call is hardened (Get-ApHardHostEnv, clean environment; inside the worktree also Get-WtHardGit), so no repo
# hook or repo-controlled setting runs. Claude gets no GitHub credential.
# Exit 0 mapped (or already mapped), 1 usage, config or a failed check, 2 git or gh failure.

# Inherited variables Claude never gets: GitHub tokens, git's own settings and askpass hooks, the ssh agent.
$script:MapClaudeEnvDeny = '^(GH_|GITHUB_|GIT_)|^(SSH_AUTH_SOCK|SSH_ASKPASS)$'

$script:MapPrBody = @'
<!-- autopilot:map -->
`autopilot map` drafted this repo's knowledge layer: `CLAUDE.md`, the feature registry and one card per feature (and, when the repo had no sandbox recipe, `.autopilot/Dockerfile`). autopilot checked that the registry reads, that every path and card exists and that nothing else changed.

This is a draft for you to correct. Edit anything here before you merge, and edit these files freely afterwards: the owner's edits always win. Agents add to the cards' lessons but never undo your changes.
'@

# The environment of the mapper's claude: this process's environment without the denied names, plus the auth env. Passed
# with -CleanEnvironment, so nothing else is inherited.
function Get-MapClaudeEnv([hashtable]$AuthEnv) {
  $e = @{}
  $vars = [Environment]::GetEnvironmentVariables()
  foreach ($k in $vars.Keys) {
    if ([string]$k -notmatch $script:MapClaudeEnvDeny) { $e[[string]$k] = [string]$vars[$k] }
  }
  foreach ($k in $AuthEnv.Keys) { $e[[string]$k] = [string]$AuthEnv[$k] }
  $e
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

# The deterministic checks after the mapper ran (stages everything first). Returns the list of problems; empty means good.
# Dockerfile is set to $true in $State when an allowed .autopilot/Dockerfile was drafted.
function Test-MapDraft([string[]]$Hard, [string]$Base, [string]$Branch, $RepoConfig, [bool]$DockerAllowed, [hashtable]$State) {
  $errors = [System.Collections.Generic.List[string]]::new()
  $registryPath = [string]$RepoConfig['knowledge']['registry']
  $cardsDir = ([string]$RepoConfig['knowledge']['cards_dir']).TrimEnd('/')

  $head = ([string](Invoke-WtGit ($Hard + @('rev-parse', '--verify', 'HEAD^{commit}'))).StdOut).Trim()
  $ref = Invoke-WtHostGit ($Hard + @('symbolic-ref', '-q', 'HEAD'))
  if ($head -cne $Base -or ([string]$ref.StdOut).Trim() -cne "refs/heads/$Branch") {
    $errors.Add("The mapper moved HEAD or committed; it must only write files (HEAD is $head on '$(([string]$ref.StdOut).Trim())').")
    return $errors
  }

  [void](Invoke-WtGit ($Hard + @('add', '-A')))
  $diff = @('diff', '--cached', '--no-renames', '--ignore-submodules=none', '-z')
  $names = Split-MapZ (Invoke-WtGit ($Hard + $diff + @('--name-only', $Base, '--'))).StdOut
  $raw = Split-MapZ (Invoke-WtGit ($Hard + $diff + @('--raw', $Base, '--'))).StdOut
  if (-not $names.Count) { $errors.Add('The mapper changed nothing.') }

  foreach ($p in $names) {
    $ok = $p -ceq 'CLAUDE.md' -or $p -ceq $registryPath -or ($cardsDir -and $p.StartsWith("$cardsDir/", [StringComparison]::Ordinal)) -or
      ($DockerAllowed -and $p -ceq '.autopilot/Dockerfile')
    if (-not $ok) {
      $why = if ($p -ceq '.autopilot/Dockerfile') { ' (the repo already had .autopilot/Dockerfile or a .devcontainer/ folder)' } else { '' }
      $errors.Add("The mapper changed '$p', which is not a knowledge file$why. It may write only CLAUDE.md, $registryPath, $cardsDir/** and a new .autopilot/Dockerfile.")
    }
  }
  # --raw -z: ':<old mode> <new mode> <old sha> <new sha> <status>' then the path.
  for ($i = 0; $i -lt $raw.Count - 1; $i++) {
    if (-not $raw[$i].StartsWith(':')) { continue }
    $modes = $raw[$i].Substring(1).Split(' ')
    $p = $raw[$i + 1]
    $i++
    if (@($modes[0], $modes[1]) | Where-Object { $_ -in '120000', '160000' }) {
      $errors.Add("'$p' is a symbolic link or a submodule; the knowledge files must be plain files.")
    }
    if ($p -ceq '.autopilot/Dockerfile' -and $DockerAllowed -and $modes[1] -ne '000000') { $State.Dockerfile = $true }
  }
  if ($errors.Count) { return $errors }

  # The registry and the file list come from the index (what the commit will hold), never from the file system.
  $blob = Invoke-WtHostGit ($Hard + @('cat-file', 'blob', ":$registryPath"))
  $text = if ($blob.ExitCode -eq 0) { [string]$blob.StdOut } else { $null }
  $registry = Read-ApRegistry -Text $text
  foreach ($e in @($registry.Errors)) { $errors.Add("${registryPath}: $($e.Path): $($e.Message)") }
  if (-not $registry.Errors.Count -and -not $registry.Features.Count) { $errors.Add("$registryPath lists no features.") }
  $files = Split-MapZ (Invoke-WtGit ($Hard + @('ls-files', '-z'))).StdOut
  foreach ($id in @($registry.Features.Keys | Sort-Object)) {
    $f = $registry.Features[$id]
    if (-not @($f.Paths).Count) { $errors.Add("Feature '$id' has no paths.") }
    foreach ($p in @($f.Paths)) {
      $shape = Get-ApTouchShapeError $p
      if ($shape) { $errors.Add("Feature '$id': $shape"); continue }
      if (-not @($files | Where-Object { Test-ApPathOverlap $p $_ }).Count) { $errors.Add("Feature '$id': the path '$p' matches no file.") }
    }
    $card = if ($f.Card) { [string]$f.Card } else { "$cardsDir/$id.md" }
    if ($files -cnotcontains $card) { $errors.Add("Feature '$id': the card '$card' does not exist.") }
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
  $fail = { param([string]$Msg) Write-Error -Message (Protect-ApText "autopilot map: $Msg") -ErrorAction Continue }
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
    [void](Invoke-WtGit @('-C', $clone, 'fetch', '--prune'))
    $pick = Get-MapBranch $clone $workspace $Repo $prefix $Now
    [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', '-b', $pick.Branch, $pick.Path, "origin/$default"))
    $made = $pick
    $admin = Get-WtAdminDir $clone $pick.Path
    if (-not $admin) { throw (New-ApError -Id 'ApWorktreeError' -Message "The new worktree $($pick.Path) is not registered by the clone.") }
    $hard = [string[]](Get-WtHardGit $admin $pick.Path)
    $base = ([string](Invoke-WtGit ($hard + @('rev-parse', '--verify', 'HEAD^{commit}'))).StdOut).Trim()
    $tracked = Split-MapZ (Invoke-WtGit ($hard + @('ls-tree', '-r', '--name-only', '-z', $base))).StdOut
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
    $errors = @(Test-MapDraft $hard $base $pick.Branch $rc $dockerAllowed $state)
    if (-not $errors.Count -and $state.Dockerfile) {
      try { [void](Invoke-ApSandboxBuild -Repo $Repo -WorktreePath $pick.Path) }
      catch {
        $errors = @(if ($_.FullyQualifiedErrorId -eq 'ApNoSandbox') { "The drafted .autopilot/Dockerfile cannot be checked: there is no sandbox to build it in ($($_.Exception.Message))." }
          else { "The drafted .autopilot/Dockerfile does not build: $($_.Exception.Message)" })
      }
    }
    if ($errors.Count) {
      & $fail "the mapper's draft failed the checks:"
      foreach ($e in $errors) { Write-Host (Protect-ApText "  - $e") }
      & $leftAt
      return 1
    }

    [void](Invoke-WtGit ($hard + @('commit', '--no-verify', '-q', '-m', 'docs: knowledge layer (autopilot map)', '-m', "Autopilot-Run: map-$stamp")))
    # Push a new branch with the push command's fixed settings; never forced (the branch must not exist on origin).
    $push = [string[]]($hard + $script:PushHardConfig)
    $remote = Invoke-WtGit ($push + @('ls-remote', '--heads', 'origin', "refs/heads/$($pick.Branch)"))
    if (([string]$remote.StdOut).Trim()) { throw (New-ApError -Id 'ApExternalError' -Message "origin already has $($pick.Branch); autopilot never force-pushes.") }
    [void](Invoke-WtGit ($push + @('push', '--no-verify', '--no-recurse-submodules', '--porcelain', 'origin', "HEAD:refs/heads/$($pick.Branch)")))
    $made = $null   # pushed: from here a failure is a gh one
    Write-Host "autopilot map: pushed $($pick.Branch)."

    $me = ([string](Invoke-HcGhChecked @('api', 'user', '--jq', '.login')).StdOut).Trim()
    $who = @(@($config['reviewers']) | Where-Object { $_ -and [string]$_ -ine $me } | ForEach-Object { [string]$_ })
    $gh = @('pr', 'create', '--repo', $Repo, '--base', $default, '--head', $pick.Branch, '--title=autopilot: knowledge layer', '--body-file', '-')
    if ($who.Count) { $gh += @('--reviewer', ($who -join ',')) }
    $pr = Invoke-HcGhChecked ([string[]]$gh) $script:MapPrBody
    Write-Host ([string]$pr.StdOut).Trim()
    0
  } catch {
    & $fail $_.Exception.Message
    & $leftAt
    switch ($_.FullyQualifiedErrorId) { 'ApConfigError' { 1 } 'ApAuthError' { 1 } default { 2 } }
  }
}
