#Requires -Version 7.4
# `autopilot worktree prepare --item <run-id>/<index>`: one checkout per work item, then print its path.
# Exit 0 ok, 1 usage or unknown item, 2 git failure, 5 an existing worktree has uncommitted changes, is not the clone's, or
# belongs to another item (its HEAD is not what this item needs) (the run lead marks the item agent:failed).
# A branch item's worktree is always set to the commit the host resolves from origin (Get-WtBranchBase), never to local state.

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

# Branch items (a story, a same-repo PR): the host never trusts local branch state between items. Every agent can write the
# clone's shared git data (refs/**, packed-refs, objects: enforcement.ps1), so any agent, say one prompt-injected while
# reviewing a fork PR, could move or pre-create refs/heads/<branch> at a commit of its own, and `autopilot push` would then
# publish it. So prepare sets the branch to a commit the host resolves itself right after its `fetch --prune` (which rewrites
# refs/remotes/origin/*): origin/<branch> when it exists, else (a story never pushed) origin/<default>. Full ref names, so a
# planted refs/tags/origin/... or refs/heads/origin/... cannot shadow them. Unpushed commits of an earlier attempt are
# discarded; the worker prompt says so. -MustExist: a PR's branch must be on origin. Returns the sha.
function Get-WtBranchBase([string]$Clone, [string]$Branch, [string]$Default, [switch]$MustExist) {
  $sha = Resolve-WtSha $Clone "refs/remotes/origin/$Branch"
  if ($sha) { return $sha }
  if ($MustExist) { throw (New-ApError -Id 'ApWorktreeError' -Message "origin/$Branch does not exist after the fetch; a pull request's branch must be on origin.") }
  $sha = Resolve-WtSha $Clone "refs/remotes/origin/$Default"
  if (-not $sha) { throw (New-ApError -Id 'ApWorktreeError' -Message "Cannot resolve origin/$Default after the fetch.") }
  $sha
}

# Replace refs (refs/replace/<sha>) make git read another object in place of <sha>. Host git ignores them
# (GIT_NO_REPLACE_OBJECTS in Get-ApGitHardEnv), but the agent's own git in the sandbox would honour one planted in the shared
# clone (packed-refs is sandbox-writable, so the denyWrite on refs/replace/** is not enough). Prepare deletes them all.
function Remove-WtReplaceRefs([string]$Clone) {
  $r = Invoke-WtGit ((Get-ApCloneGit $Clone) + @('for-each-ref', '--format=%(refname)', 'refs/replace/'))
  foreach ($ref in @(([string]$r.StdOut) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
    [void](Invoke-WtGit ((Get-ApCloneGit $Clone) + @('update-ref', '--no-deref', '-d', $ref)))
    Write-Warning (Protect-ApText "autopilot worktree: removed the replace ref $ref from $Clone (replace refs are never honoured).")
  }
}

# A remote-tracking ref must be a plain ref the fetch wrote. A symbolic ref planted at refs/remotes/origin/<name> (refs/** is
# sandbox-writable) would make the fetch write through it and could make prepare resolve another branch. Returns $true when
# it is a symref (refused). origin/HEAD is git's own symref and is never asked about.
function Test-WtRemoteSymref([string]$Clone, [string]$Name) {
  $r = Invoke-WtHostGit ((Get-ApCloneGit $Clone) + @('symbolic-ref', '-q', "refs/remotes/origin/$Name"))
  $r.ExitCode -eq 0
}

function Get-WtDefaultBase([string]$Clone, [string]$Default) {
  $sha = Resolve-WtSha $Clone "refs/remotes/origin/$Default"
  if (-not $sha) { throw (New-ApError -Id 'ApWorktreeError' -Message "Cannot resolve origin/$Default after the fetch.") }
  $sha
}

# The commit prepare left the item's worktree at, kept host-side in the run folder (the sandbox cannot write it).
# `autopilot push` requires it to be an ancestor of what it pushes.
function Get-WtPreparedFile([string]$RunId, [int]$Index) { Join-Path (Join-Path (Get-ApPaths).Runs $RunId) "prepared-$Index.json" }
function Write-WtPrepared([string]$RunId, [int]$Index, [string]$Branch, [string]$Base) {
  $text = ConvertTo-Json -InputObject ([ordered]@{ branch = $Branch; base = $Base }) -Compress
  Set-Content -LiteralPath (Get-WtPreparedFile $RunId $Index) -Value $text -NoNewline -Encoding utf8NoBOM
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
    Remove-WtReplaceRefs $clone
    if ($mode -ne 'fork') {
      foreach ($name in @($default) + @(if ($mode -eq 'branch') { $branch })) {
        if ($name -and $name -cne 'HEAD' -and (Test-WtRemoteSymref $clone $name)) {
          Write-Error (Protect-ApText "autopilot worktree: refs/remotes/origin/$name is a symbolic ref, which git never makes there; refusing to use it.") -ErrorAction Continue
          return 5
        }
      }
    }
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
        # Always to the host-resolved origin commit, whether local was behind, equal or ahead (Get-WtBranchBase).
        'branch' {
          $base = Get-WtBranchBase $clone $branch $default -MustExist:($full.Kind -eq 'pr')
          [void](Invoke-WtGit ($hard + @('reset', '--hard', $base)) -AttrSource $base)
        }
        'detached' { $base = Get-WtDefaultBase $clone $default }   # a reused plan/audit checkout is left as it is
      }
    } else {
      switch ($mode) {
        'fork' {
          [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('fetch', 'origin', "pull/$($full.Number)/head")))
          $fh = Resolve-WtSha $clone 'FETCH_HEAD'   # FETCH_HEAD is per clone: resolve once, use for both
          [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '--detach', $path, $(if ($fh -cmatch '^[0-9a-f]{40,64}$') { $fh } else { 'FETCH_HEAD' }))) -AttrSource $fh)
        }
        'detached' {
          $base = Get-WtDefaultBase $clone $default
          [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '--detach', $path, $base)) -AttrSource $base)
        }
        default {
          # -B: a local branch of that name (possibly moved or pre-created by an agent) is forced to the host-resolved base.
          $base = Get-WtBranchBase $clone $branch $default -MustExist:($full.Kind -eq 'pr')
          [void](Invoke-WtGit ((Get-ApCloneGit $clone) + @('worktree', 'add', '-B', $branch, $path, $base)) -AttrSource $base)
        }
      }
    }
    if ($mode -ne 'fork') { Write-WtPrepared $runId $full.Index $(if ($mode -eq 'branch') { $branch } else { '' }) $base }
  } catch {
    Write-Error -Message (Protect-ApText "autopilot worktree: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  Write-Host $path
  0
}
