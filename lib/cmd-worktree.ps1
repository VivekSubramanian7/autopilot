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
      $status = Invoke-WtGit @('-C', $path, 'status', '--porcelain')
      if (([string]$status.StdOut).Trim()) {
        Write-Error "autopilot worktree: $path has uncommitted changes; leaving it alone." -ErrorAction Continue
        return 5
      }
      switch ($mode) {
        'fork' {
          [void](Invoke-WtGit @('-C', $clone, 'fetch', 'origin', "pull/$($full.Number)/head"))
          $sha = ([string](Invoke-WtGit @('-C', $clone, 'rev-parse', 'FETCH_HEAD')).StdOut).Trim()   # FETCH_HEAD is per clone, so pin it
          [void](Invoke-WtGit @('-C', $path, 'reset', '--hard', $sha))
        }
        # A story branch that was never pushed has no origin/<branch>: keep the local commits.
        'branch' { if (Test-WtRef $clone "origin/$branch") { [void](Invoke-WtGit @('-C', $path, 'reset', '--hard', "origin/$branch")) } }
      }
    } else {
      switch ($mode) {
        'fork' {
          [void](Invoke-WtGit @('-C', $clone, 'fetch', 'origin', "pull/$($full.Number)/head"))
          [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', '--detach', $path, 'FETCH_HEAD'))
        }
        'detached' { [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', '--detach', $path, "origin/$default")) }
        default {
          if ($full.Kind -eq 'pr' -or (Test-WtRef $clone "refs/heads/$branch")) { [void](Invoke-WtGit @('-C', $clone, 'worktree', 'add', $path, $branch)) }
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
