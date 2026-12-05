#Requires -Version 7.4
# `autopilot worktree prepare --item <run-id>/<index>`: one checkout per work item, then print its path.
# Exit 0 ok, 1 usage or unknown item, 2 git failure, 5 an existing worktree has uncommitted changes (the run lead marks the item agent:failed).

function Invoke-WtGit([string[]]$GitArgs) {
  $r = Invoke-ApExternal -Name 'git' -Arguments $GitArgs
  if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git $($GitArgs -join ' ') exited $($r.ExitCode): $($r.StdErr.Trim())")) }
  $r
}

function Test-WtRef([string]$Clone, [string]$Ref) {
  (Invoke-ApExternal -Name 'git' -Arguments @('-C', $Clone, 'rev-parse', '--verify', '--quiet', $Ref)).ExitCode -eq 0
}

# Host git calls that run inside a worktree. The sandbox can write the worktree's .git, so never let its config run code.
function Get-WtHardGit([string]$Path) { @('-C', $Path, '-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null') }

# Why an existing worktree folder must not be reused, or $null when it is the clone's own registered worktree. Nothing here runs git
# inside the worktree. Paths are compared by real path (git prints real paths; /var is a symlink on macOS).
function Get-WtUntrustedReason([string]$Clone, [string]$Path) {
  $real = try { Resolve-ApPathManual $Path } catch { return "$Path cannot be resolved" }
  $list = Invoke-WtGit @('-C', $Clone, 'worktree', 'list', '--porcelain')
  $listed = @(([string]$list.StdOut -split '\r?\n') | Where-Object { $_ -cmatch '^worktree ' } | ForEach-Object { $_.Substring(9) } |
      ForEach-Object { try { Resolve-ApPathManual $_ } catch { $null } })
  if ($listed -cnotcontains $real) { return "$Path is not a worktree registered by the clone" }
  $dotGit = Join-Path $Path '.git'
  $info = Get-Item -LiteralPath $dotGit -Force -ErrorAction SilentlyContinue
  if (-not $info -or $info.PSIsContainer -or $info.LinkTarget) { return "$dotGit is not a regular file" }
  if ((Get-Content -LiteralPath $dotGit -Raw) -cnotmatch '^gitdir:\s*(.+?)\s*$') { return "$dotGit has no gitdir line" }
  $gitDir = $Matches[1]
  try {
    $expected = Resolve-ApPathManual (Join-Path $Clone ".git/worktrees/$(Split-Path -Leaf $gitDir)")
    if ((Resolve-ApPathManual $gitDir) -cne $expected) { return "$dotGit points to '$gitDir', not into the clone's .git/worktrees" }
  } catch { return "$dotGit points to '$gitDir', which cannot be resolved inside the clone" }
  $null
}

# Brings a worktree on a branch up to origin/<branch> without losing work. Returns 0, or 5 when local and origin have diverged.
# No origin/<branch> (never pushed): keep as is. Behind: fast-forward. Ahead: keep.
function Update-WtBranch([string]$Clone, [string]$Path, [string]$Branch) {
  if (-not (Test-WtRef $Clone "origin/$Branch")) { return 0 }
  $hard = Get-WtHardGit $Path
  $behind = Invoke-ApExternal -Name 'git' -Arguments ($hard + @('merge-base', '--is-ancestor', 'HEAD', "origin/$Branch"))
  if ($behind.ExitCode -eq 0) { [void](Invoke-WtGit ($hard + @('reset', '--hard', "origin/$Branch"))); return 0 }
  if ($behind.ExitCode -ne 1) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git merge-base exited $($behind.ExitCode): $($behind.StdErr.Trim())")) }
  $ahead = Invoke-ApExternal -Name 'git' -Arguments ($hard + @('merge-base', '--is-ancestor', "origin/$Branch", 'HEAD'))
  if ($ahead.ExitCode -eq 0) { return 0 }
  if ($ahead.ExitCode -ne 1) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git merge-base exited $($ahead.ExitCode): $($ahead.StdErr.Trim())")) }
  Write-Error "autopilot worktree: $Path has diverged from origin/$Branch; leaving it alone." -ErrorAction Continue
  5
}

function Invoke-ApWorktreePrepareCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][string]$Item)
  try {
    if ($Item -cnotmatch '^(?<run>[^/]+)/(?<index>\d+)$') {
      Write-Error "autopilot worktree: --item must be <run-id>/<index>, got '$Item'." -ErrorAction Continue
      return 1
    }
    $runId = $Matches['run']
    $q = try { Get-WtQueueItem -RunId $runId -Index ([int]$Matches['index']) } catch [System.Management.Automation.RuntimeException] {
      if ($_.FullyQualifiedErrorId -ne 'ApStateError') { throw }
      Write-Error (Protect-ApText "autopilot worktree: $($_.Exception.Message)") -ErrorAction Continue
      return 1
    }
    $config = Read-ApCommandConfig
    $repo = [string]$q['repo']
    $clone = Join-Path ([string]$config['workspace']) ($repo -replace '/', '__')
    if (-not (Test-Path -LiteralPath $clone -PathType Container)) { throw (New-ApError -Id 'ApWorktreeError' -Message "The clone of $repo is missing: $clone.") }

    $full = @{ Repo = $repo; Kind = [string]$q['kind']; Number = [int]$q['number']; StoryId = $q['storyId']; Index = [int]$q['index']; HeadRef = [string]$q['branch'] }
    $branch = Get-ApItemBranch -Item $full -Config $config -RunId $runId   # the real head ref for a PR
    $path = Get-ApWorktreePath -Workspace ([string]$config['workspace']) -Repo $repo -Branch (Get-ApItemFolder -Item $full -Config $config -RunId $runId)
    $default = [string]$q['defaultBranch']
    $mode = if ($full.Kind -eq 'story') { 'branch' }
    elseif ($full.Kind -eq 'pr') { if ($q['crossRepository']) { 'fork' } else { 'branch' } }
    else { 'detached' }
    foreach ($ref in $default, $(if ($mode -eq 'branch') { $branch })) {
      if ($ref -and $ref -cmatch '^-|[\s\x00-\x1f]|\.\.') { throw (New-ApError -Id 'ApWorktreeError' -Message "Refusing the ref name '$ref'.") }
    }

    [void](Invoke-WtGit @('-C', $clone, 'fetch', '--prune'))
    if (Test-Path -LiteralPath $path) {
      $untrusted = Get-WtUntrustedReason $clone $path
      if ($untrusted) {
        Write-Error "autopilot worktree: $untrusted; leaving it alone." -ErrorAction Continue
        return 5
      }
      $status = Invoke-WtGit ((Get-WtHardGit $path) + @('status', '--porcelain'))
      if (([string]$status.StdOut).Trim()) {
        Write-Error "autopilot worktree: $path has uncommitted changes; leaving it alone." -ErrorAction Continue
        return 5
      }
      switch ($mode) {
        'fork' {
          [void](Invoke-WtGit @('-C', $clone, 'fetch', 'origin', "pull/$($full.Number)/head"))
          $sha = ([string](Invoke-WtGit @('-C', $clone, 'rev-parse', 'FETCH_HEAD')).StdOut).Trim()   # FETCH_HEAD is per clone, so pin it
          [void](Invoke-WtGit ((Get-WtHardGit $path) + @('reset', '--hard', $sha)))
        }
        # Fast-forward only; a never-pushed branch or local commits ahead of origin are kept (F26).
        'branch' { $code = Update-WtBranch $clone $path $branch; if ($code) { return $code } }
      }
    } else {
      switch ($mode) {
        'fork' {
          [void](Invoke-WtGit @('-C', $clone, 'fetch', 'origin', "pull/$($full.Number)/head"))
          [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', '--detach', $path, 'FETCH_HEAD'))
        }
        'detached' { [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', '--detach', $path, "origin/$default")) }
        default {
          if ($full.Kind -eq 'pr' -or (Test-WtRef $clone "refs/heads/$branch")) {
            [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', $path, $branch))
            $code = Update-WtBranch $clone $path $branch   # an existing local branch may be stale
            if ($code) { return $code }
          }
          elseif (Test-WtRef $clone "origin/$branch") { [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', '-b', $branch, $path, "origin/$branch")) }
          else { [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', '-b', $branch, $path, "origin/$default")) }
        }
      }
    }
  } catch {
    Write-Error -Message (Protect-ApText "autopilot worktree: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  Write-Host $path
  0
}
