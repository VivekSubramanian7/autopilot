#Requires -Version 7.4
# `autopilot push --item <run-id>/<index>`: the only way the agent pushes (Task 12 ruling 3). Raw `git push` never runs outside
# the sandbox: a repo the agent made itself (`git init evil`, a hostile .git/config, then `cd evil`) would turn it into code
# execution on the host. autopilot resolves the item's worktree exactly as `autopilot sandbox run` does, finds the admin dir from
# the clone's side (never the worktree's own .git), and pushes HEAD to the item's own branch with fixed, hardened arguments and
# a clean environment. It never forces.
# Exit 0 pushed, 1 usage or unknown item, 2 git failure, 5 refused (unsafe worktree, HEAD not on the item's branch, wrong
# branch, non-fast-forward, fork).

# Settings for every host git call here: no exotic transports, no hooks, no agent-chosen ssh or credential helper, no submodules.
# I3: no signing (push.gpgSign, commit.gpgSign) and no gpg program (a non-existent absolute path), no askpass program.
$script:PushHardConfig = @(   # spike: M7 (credential helper: gh's, as `gh auth setup-git` configures it)
  '-c', 'protocol.allow=never', '-c', 'protocol.https.allow=always', '-c', 'protocol.ssh.allow=always',
  '-c', 'core.sshCommand=ssh', '-c', 'credential.helper=', '-c', 'credential.helper=!gh auth git-credential',
  '-c', 'push.recurseSubmodules=no', '-c', 'push.gpgSign=false', '-c', 'commit.gpgSign=false',
  '-c', 'gpg.program=/var/empty/autopilot-no-gpg', '-c', 'core.askPass='
)

# I3: the hardened clean environment, without the system and user config files (GIT_CONFIG_NOSYSTEM, GIT_CONFIG_GLOBAL), so
# no url.*.insteadOf, include.path or other setting from a config the caller may have planted reaches the push. Only the
# clone's own config (denyWrite for the sandbox) and the fixed settings above remain.
function Get-PushGitEnv {
  $e = Get-WtHardEnv   # push runs inside the worktree like the rest: no attributes from it either
  $e['GIT_CONFIG_NOSYSTEM'] = '1'
  $e['GIT_CONFIG_GLOBAL'] = '/dev/null'
  $e
}

function New-PushRefusal([string]$Message) { New-ApError -Id 'ApPushRefused' -Message $Message }

# I2: the jobs that change code on the item's branch. Any other item (review_prs alone, plan_issue, merge) never pushes, so a
# review of a human's PR can never write to that human's branch.
$script:PushJobs = @('implement_story', 'fix_ci', 'fix_review_comments', 'update_from_main', 'audit_knowledge')

function Invoke-PushGit([string[]]$Hard, [string[]]$GitArgs) {
  Invoke-ApExternal -Name 'git' -Arguments ([string[]]($Hard + $GitArgs)) -Environment (Get-PushGitEnv) -CleanEnvironment
}

function Invoke-PushGitChecked([string[]]$Hard, [string[]]$GitArgs) {
  $r = Invoke-PushGit $Hard $GitArgs
  if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git $($GitArgs -join ' ') exited $($r.ExitCode): $(([string]$r.StdErr).Trim())")) }
  $r
}

# The branch this item may push to. Stories and same-repo PRs: their own branch. A knowledge audit: the branch the worker made,
# which must be <prefix>knowledge-<yyyyMMdd>. Plans and fork PRs never push.
function Get-PushBranch($Q, $Full, $Config, [string]$RunId, [string[]]$Hard) {
  $jobs = @($Q['jobs'])
  if ($Full.Kind -eq 'pr' -and $Q['crossRepository']) { throw (New-PushRefusal 'This is a pull request from a fork; autopilot never pushes to forks.') }
  if (-not @($jobs | Where-Object { $_ -cin $script:PushJobs }).Count) {
    throw (New-PushRefusal "This item's jobs ($(@($jobs) -join ', ')) change no code (a review or a plan); only $($script:PushJobs -join ', ') push.")
  }
  if ($Full.Kind -in 'story', 'pr') { return (Get-ApItemBranch -Item $Full -Config $Config -RunId $RunId) }
  if ($jobs -contains 'audit_knowledge') {
    $prefix = [string](Get-ApRepoConfig -Config $Config -Repo $Full.Repo)['jobs']['issues_to_prs']['branch_prefix']
    $cur = ([string](Invoke-PushGitChecked $Hard @('symbolic-ref', '--short', '-q', 'HEAD')).StdOut).Trim()
    if ($cur -cnotmatch ('^' + [regex]::Escape($prefix) + 'knowledge-\d{8}$')) {
      throw (New-PushRefusal "A knowledge audit pushes only its ${prefix}knowledge-<yyyyMMdd> branch; HEAD is on '$cur'.")
    }
    return $cur
  }
  throw (New-PushRefusal 'This item has nothing to push (plan items never push).')
}

# The base sha `autopilot worktree prepare` recorded for this item (Write-WtPrepared). Missing or malformed: refused. For a
# branch item the recorded branch must be the one being pushed.
function Get-PushPreparedBase([string]$RunId, [int]$Index, [string]$Branch) {
  $file = Get-WtPreparedFile $RunId $Index
  $f = Get-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
  if (-not $f -or $f.PSIsContainer -or $f.LinkTarget -or $f.Length -gt 4096) {
    throw (New-PushRefusal "Item $RunId/$Index was not prepared by autopilot worktree prepare in this run; refusing to push.")
  }
  $rec = try { Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable } catch { $null }
  $base = if ($rec -is [System.Collections.IDictionary]) { [string]$rec['base'] } else { '' }
  if ($base -cnotmatch '^[0-9a-f]{40,64}$') { throw (New-PushRefusal "The prepare record of item $RunId/$Index has no valid base commit; refusing to push.") }
  if ($Branch -and [string]$rec['branch'] -cne $Branch) { throw (New-PushRefusal "Item $RunId/$Index was prepared for '$([string]$rec['branch'])', not '$Branch'; refusing to push.") }
  $base
}

function Invoke-ApPushCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][string]$Item)
  $fail = { param([string]$Msg) Write-Error (Protect-ApText "autopilot push: $Msg") -ErrorAction Continue }
  try {
    if ($Item -cnotmatch '^(?<run>[^/]+)/(?<index>\d+)$') { & $fail "--item must be <run-id>/<index>, got '$Item'."; return 1 }
    $runId = $Matches['run']
    $index = [int]$Matches['index']
    $q = try { Get-WtQueueItem -RunId $runId -Index $index } catch [System.Management.Automation.RuntimeException] {
      if ($_.FullyQualifiedErrorId -ne 'ApStateError') { throw }
      & $fail $_.Exception.Message
      return 1
    }
    $config = Read-ApCommandConfig
    $repo = [string]$q['repo']
    $rc = Get-ApRepoConfig -Config $config -Repo $repo
    $workspace = [string]$config['workspace']
    $full = ConvertFrom-WtQueueEntry $q $runId
    if ($full.Kind -eq 'pr' -and $q['crossRepository']) { throw (New-PushRefusal 'This is a pull request from a fork; autopilot never pushes to forks.') }

    # The same worktree checks as `autopilot sandbox run`, then the admin dir from the clone's back-pointer.
    $expected = Get-ApWorktreePath -Workspace $workspace -Repo $repo -Branch (Get-ApItemFolder -Item $full -Config $config -RunId $runId)
    $worktree = Test-ApSandboxWorktree -Workspace $workspace -Repo $repo -Worktree ([string]$q['worktree']) -Expected $expected
    $clone = Join-Path (Resolve-ApPathManual $workspace) ($repo -replace '/', '__')
    $admin = Get-WtAdminDir $clone $worktree
    if (-not $admin) { throw (New-PushRefusal "$worktree is not a worktree registered by the clone.") }
    $hard = [string[]](@(Get-WtHardGit $admin $worktree) + $script:PushHardConfig)

    $branch = Get-PushBranch $q $full $config $runId $hard
    $protected = @(@($rc['pr_scope']['base_branches']) + @([string]$q['defaultBranch']) | Where-Object { $_ })
    if ($branch -cin $protected) { throw (New-PushRefusal "Refusing to push to '$branch': it is a base or default branch.") }
    if ($branch -cnotmatch '^[A-Za-z0-9._/-]+$' -or $branch.Contains('..') -or $branch.StartsWith('-')) { throw (New-PushRefusal "Refusing the branch name '$branch'.") }

    # The worktree must be on the item's own branch. A folder another item left (a detached fork checkout, or another
    # branch) is never pushed to this branch: HEAD:refs/heads/<branch> would publish whatever that folder holds.
    $sym = Invoke-PushGit $hard @('symbolic-ref', '-q', 'HEAD')
    $headRef = ([string]$sym.StdOut).Trim()
    if ($sym.ExitCode -eq 1) { throw (New-PushRefusal "The worktree's HEAD is detached, not on $branch; refusing to push.") }
    if ($sym.ExitCode -ne 0 -or -not $headRef) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git symbolic-ref HEAD exited $($sym.ExitCode): $(([string]$sym.StdErr).Trim())")) }
    if ($headRef -cne "refs/heads/$branch") { throw (New-PushRefusal "The worktree's HEAD is on '$headRef', not refs/heads/$branch; refusing to push.") }

    $head = Invoke-PushGit $hard @('rev-parse', '--verify', '-q', 'HEAD^{commit}')
    if ($head.ExitCode -ne 0 -or -not ([string]$head.StdOut).Trim()) { throw (New-PushRefusal 'HEAD has no commit to push.') }

    # HEAD must build on the commit `autopilot worktree prepare` left this item at (recorded in the run folder, which the
    # sandbox cannot write). An agent can move branch refs in the shared clone; a branch moved to an unrelated commit, or
    # rewritten below that base, is refused. Residual: commits stacked ON TOP of the base are not caught, e.g. by a background
    # shell an earlier worker of the same run left running, or another lane once parallel_lanes > 1, committing into this
    # item's worktree between prepare and push.
    $base = Get-PushPreparedBase $runId $index $(if ($full.Kind -in 'story', 'pr') { $branch } else { '' })
    $anc0 = Invoke-PushGit $hard @('merge-base', '--is-ancestor', $base, 'HEAD')
    if ($anc0.ExitCode -eq 1) { throw (New-PushRefusal "HEAD does not contain $base, the commit autopilot worktree prepare started this item from; refusing to push.") }
    if ($anc0.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git merge-base exited $($anc0.ExitCode): $(([string]$anc0.StdErr).Trim())")) }

    # Never force: an existing remote branch must be an ancestor of HEAD.
    $remote = Invoke-PushGitChecked $hard @('ls-remote', '--heads', 'origin', "refs/heads/$branch")
    $remoteSha = ((([string]$remote.StdOut) -split "`n" | Where-Object { $_ -match "\srefs/heads/$([regex]::Escape($branch))\s*$" } | Select-Object -First 1) -split '\s')[0]
    if ($remoteSha) {
      if ((Invoke-PushGit $hard @('cat-file', '-e', "$remoteSha^{commit}")).ExitCode -ne 0) {
        [void](Invoke-PushGitChecked $hard @('fetch', '--no-recurse-submodules', 'origin', "refs/heads/$branch"))
      }
      $anc = Invoke-PushGit $hard @('merge-base', '--is-ancestor', $remoteSha, 'HEAD')
      if ($anc.ExitCode -eq 1) { throw (New-PushRefusal "origin/$branch has commits HEAD does not have; this would not be a fast-forward. autopilot never force-pushes.") }
      if ($anc.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git merge-base exited $($anc.ExitCode): $(([string]$anc.StdErr).Trim())")) }
    }

    [void](Invoke-PushGitChecked $hard @('push', '--no-verify', '--no-recurse-submodules', '--porcelain', 'origin', "HEAD:refs/heads/$branch"))
    Write-Host "pushed $branch"
    0
  } catch {
    $msg = $_.Exception.Message   # inside switch, $_ is the switch value
    & $fail $msg
    switch ($_.FullyQualifiedErrorId) {
      { $_ -in 'ApPushRefused', 'ApSandboxUnsafe', 'ApWorktreeError' } { return 5 }
      'ApConfigError' { return 1 }
      default { return 2 }
    }
  }
}
