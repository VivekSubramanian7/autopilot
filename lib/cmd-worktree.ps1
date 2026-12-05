#Requires -Version 7.4
# `autopilot worktree prepare --item <run-id>/<index>`: one checkout per work item, then print its path.
# Exit 0 ok, 1 usage or unknown item, 2 git failure, 5 an existing worktree has uncommitted changes, is not the clone's, or
# belongs to another item (its HEAD is not what this item needs) (the run lead marks the item agent:failed).

# Host git here runs outside the agent's sandbox (Task 12 ruling 3, item 8): a clean environment (no GIT_* from the caller) and
# the fixed settings of Get-ApGitHardEnv, so the argument lists stay as they are. It runs in the safe folder (exec.ps1).
function Get-WtHostGitEnv([switch]$Hardened, [string]$AttrSource) { if ($Hardened) { Get-WtHardEnv $AttrSource } else { Get-ApHardHostEnv } }

# -AttrSource: the command checks out or inspects a worktree: no user config, attributes only from that host-resolved tree (Get-WtHardEnv).
function Invoke-WtHostGit([string[]]$GitArgs, [string]$AttrSource) {
  Invoke-ApExternal -Name 'git' -Arguments $GitArgs -Environment (Get-WtHostGitEnv -Hardened:$PSBoundParameters.ContainsKey('AttrSource') -AttrSource $AttrSource) -CleanEnvironment
}

function Invoke-WtGit([string[]]$GitArgs, [string]$AttrSource) {
  $r = if ($PSBoundParameters.ContainsKey('AttrSource')) { Invoke-WtHostGit $GitArgs -AttrSource $AttrSource } else { Invoke-WtHostGit $GitArgs }
  if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git $($GitArgs -join ' ') exited $($r.ExitCode): $($r.StdErr.Trim())")) }
  $r
}

# The commit a ref names, resolved by the host on the clone ('' when git gives nothing, e.g. under a mock; Get-WtHardEnv then uses the empty tree: no attributes at all).
function Resolve-WtSha([string]$Clone, [string]$Ref) {
  $r = Invoke-WtHostGit ((Get-ApCloneGit $Clone) + @('rev-parse', '--verify', '--quiet', "$Ref^{commit}"))
  $sha = ([string]$r.StdOut).Trim()
  if ($r.ExitCode -eq 0 -and $sha -cmatch '^[0-9a-f]{40,64}$') { $sha } else { '' }
}

function Test-WtRef([string]$Clone, [string]$Ref) {
  (Invoke-WtHostGit ((Get-ApCloneGit $Clone) + @('rev-parse', '--verify', '--quiet', $Ref))).ExitCode -eq 0
}

# Brings a worktree on a branch up to origin/<branch> without losing work. Returns 0, or 5 when local and origin have diverged.
# No origin/<branch> (never pushed): keep as is. Behind: fast-forward. Ahead: keep.
function Update-WtBranch([string]$Clone, [string]$Path, [string]$Branch, [string[]]$Hard) {
  if (-not (Test-WtRef $Clone "origin/$Branch")) { return 0 }
  $hard = $Hard
  $behind = Invoke-WtHostGit ($hard + @('merge-base', '--is-ancestor', 'HEAD', "origin/$Branch")) -AttrSource $script:WtEmptyTree
  if ($behind.ExitCode -eq 0) { [void](Invoke-WtGit ($hard + @('reset', '--hard', "origin/$Branch")) -AttrSource (Resolve-WtSha $Clone "origin/$Branch")); return 0 }
  if ($behind.ExitCode -ne 1) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git merge-base exited $($behind.ExitCode): $($behind.StdErr.Trim())")) }
  $ahead = Invoke-WtHostGit ($hard + @('merge-base', '--is-ancestor', "origin/$Branch", 'HEAD')) -AttrSource $script:WtEmptyTree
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

    $full = ConvertFrom-WtQueueEntry $q $runId
    $branch = Get-ApItemBranch -Item $full -Config $config -RunId $runId   # the real head ref for a PR
    $path = Get-ApWorktreePath -Workspace ([string]$config['workspace']) -Repo $repo -Branch (Get-ApItemFolder -Item $full -Config $config -RunId $runId)
    $default = [string]$q['defaultBranch']
    $mode = if ($full.Kind -eq 'story') { 'branch' }
    elseif ($full.Kind -eq 'pr') { if ($q['crossRepository']) { 'fork' } else { 'branch' } }
    else { 'detached' }
    foreach ($ref in $default, $(if ($mode -eq 'branch') { $branch })) {
      if ($ref -and $ref -cmatch '^-|[\s\x00-\x1f]|\.\.') { throw (New-ApError -Id 'ApWorktreeError' -Message "Refusing the ref name '$ref'.") }
    }

    [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('fetch', '--prune')))
    if (Test-Path -LiteralPath $path) {
      # Host git never reads the worktree's own .git (the sandbox can write it): the admin dir comes from the clone's back-pointer.
      $admin = Get-WtAdminDir $clone $path
      if (-not $admin) {
        Write-Error "autopilot worktree: $path is not a worktree registered by the clone; leaving it alone." -ErrorAction Continue
        return 5
      }
      $hard = Get-WtHardGit $admin $path
      # The folder must belong to this item before anything resets or fast-forwards it: a branch item's HEAD is on its own
      # branch, a fork or detached item's HEAD is detached. Otherwise a fork PR could reuse (and move) a story's checkout.
      $headRef = Get-WtHeadRef $hard
      $want = if ($mode -eq 'branch') { "refs/heads/$branch" } else { '' }
      if ($headRef -cne $want) {
        $is = if ($headRef) { "on $headRef" } else { 'detached' }
        $should = if ($want) { "on $want" } else { 'detached' }
        Write-Error (Protect-ApText "autopilot worktree: $path is $is, but this item needs it $should; it belongs to another item, leaving it alone.") -ErrorAction Continue
        return 5
      }
      $status = Invoke-WtGit ($hard + @('status', '--porcelain', '--ignore-submodules=all')) -AttrSource (Get-WtHeadSha $hard)
      if (([string]$status.StdOut).Trim()) {
        Write-Error "autopilot worktree: $path has uncommitted changes; leaving it alone." -ErrorAction Continue
        return 5
      }
      switch ($mode) {
        'fork' {
          [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('fetch', 'origin', "pull/$($full.Number)/head")))
          $sha = ([string](Invoke-WtGit ((Get-ApCloneGit $clone) + @('rev-parse', 'FETCH_HEAD'))).StdOut).Trim()   # FETCH_HEAD is per clone, so pin it
          [void](Invoke-WtGit ($hard + @('reset', '--hard', $sha)) -AttrSource $sha)
        }
        # Fast-forward only; a never-pushed branch or local commits ahead of origin are kept (F26).
        'branch' { $code = Update-WtBranch $clone $path $branch $hard; if ($code) { return $code } }
      }
    } else {
      switch ($mode) {
        'fork' {
          [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('fetch', 'origin', "pull/$($full.Number)/head")))
          $fh = Resolve-WtSha $clone 'FETCH_HEAD'   # FETCH_HEAD is per clone: resolve once, use for both
          [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '--detach', $path, $(if ($fh -cmatch '^[0-9a-f]{40,64}$') { $fh } else { 'FETCH_HEAD' }))) -AttrSource $fh)
        }
        'detached' { [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '--detach', $path, "origin/$default")) -AttrSource (Resolve-WtSha $clone "origin/$default")) }
        default {
          if ($full.Kind -eq 'pr' -or (Test-WtRef $clone "refs/heads/$branch")) {
            [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', $path, $branch)) -AttrSource (Resolve-WtSha $clone "refs/heads/$branch"))
            $admin = Get-WtAdminDir $clone $path
            if (-not $admin) { throw (New-ApError -Id 'ApWorktreeError' -Message "The new worktree $path is not registered by the clone.") }
            $code = Update-WtBranch $clone $path $branch (Get-WtHardGit $admin $path)   # an existing local branch may be stale
            if ($code) { return $code }
          }
          elseif (Test-WtRef $clone "origin/$branch") { [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '-b', $branch, $path, "origin/$branch")) -AttrSource (Resolve-WtSha $clone "origin/$branch")) }
          else { [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '-b', $branch, $path, "origin/$default")) -AttrSource (Resolve-WtSha $clone "origin/$default")) }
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
