#Requires -Version 7.4
# Worktrees: naming (pure functions, no git, no disk), then resolving and clean-up (Task 7B). cmd-worktree.ps1 prepares them.

function Get-ApWorktreePath {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][string]$Workspace,
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][AllowEmptyString()][string]$Branch
  )
  if ([string]::IsNullOrWhiteSpace($Branch)) {
    throw (New-ApError -Id 'ApWorktreeError' -Message 'A worktree needs a branch name; got an empty one.')
  }
  if ([IO.Path]::IsPathRooted($Branch) -or $Branch -match '^[\\/]|^[A-Za-z]:') {
    throw (New-ApError -Id 'ApWorktreeError' -Message "Branch name '$Branch' is an absolute path.")
  }
  if ($Branch.Contains('..')) {
    throw (New-ApError -Id 'ApWorktreeError' -Message "Branch name '$Branch' contains '..'.")
  }
  $folder = $Branch -replace '[\\/]', '-'
  Join-Path (Join-Path (Join-Path $Workspace ($Repo -replace '/', '__')) '.wt') $folder
}

# The branch of story <id> of issue #<n>: <branch_prefix>issue-<n>-<id>. The only branch a story (or its PR) may own.
function Get-ApStoryBranch {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][int]$Issue,
    [Parameter(Mandatory)][string]$StoryId
  )
  $prefix = [string](Get-ApRepoConfig -Config $Config -Repo $Repo)['jobs']['issues_to_prs']['branch_prefix']
  "${prefix}issue-$Issue-$StoryId"
}

# A story gets its own branch; a PR uses its head ref. A plan or audit item has no branch: its worktree is detached on the
# default branch, so the "branch" is only a folder name (pre-flight F18, F19).
function Get-ApItemBranch {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Item,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory)][string]$RunId
  )
  switch ($Item['Kind']) {
    'story' { Get-ApStoryBranch -Config $Config -Repo ([string]$Item['Repo']) -Issue ([int]$Item['Number']) -StoryId ([string]$Item['StoryId']) }
    'pr' {
      if (-not [string]$Item['HeadRef']) { throw (New-ApError -Id 'ApWorktreeError' -Message "PR #$($Item['Number']) has no head ref.") }
      [string]$Item['HeadRef']
    }
    default { "_detached-$RunId-$($Item['Index'])" }
  }
}

# The folder under .wt/ for an item. Only a story (or its PR) owns a branch-named folder; any other PR gets pr-<n>, because
# a fork's head ref can repeat (patch-1) or imitate a story branch. Plan and audit items keep their detached folder name.
# A PR item gets its story's folder only when it is known not to be a fork (IsFork present and false), carries StoryId and
# StoryIssue, and its head ref is exactly that story's branch. A fork PR always gets fork-pr-<n>, a namespace no branch-named
# folder can reach (a story branch starts with <prefix>issue-). Anything missing (an older queue file) falls back to pr-<n>.
function Get-ApItemFolder {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Item,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory)][string]$RunId
  )
  if ($Item['Kind'] -eq 'pr') {
    $n = [int]$Item['Number']
    if (-not $Item.Contains('IsFork') -or $null -eq $Item['IsFork']) { return "pr-$n" }
    if ([bool]$Item['IsFork']) { return "fork-pr-$n" }
    $id = [string]$Item['StoryId']
    $issue = 0
    if (-not $id -or -not [int]::TryParse([string]$Item['StoryIssue'], [ref]$issue) -or $issue -le 0) { return "pr-$n" }
    $head = [string]$Item['HeadRef']
    if ($head -cne (Get-ApStoryBranch -Config $Config -Repo ([string]$Item['Repo']) -Issue $issue -StoryId $id)) { return "pr-$n" }
    return $head
  }
  Get-ApItemBranch -Item $Item -Config $Config -RunId $RunId
}

# The item of a queue-file entry (cmd-queue's JSON), as Get-ApItemBranch and Get-ApItemFolder take it. IsFork and StoryIssue
# are copied only when the entry has them, so an older queue file without them gives a PR the safe pr-<n> folder.
function ConvertFrom-WtQueueEntry([System.Collections.IDictionary]$Q, [string]$RunId) {
  $item = @{ Repo = [string]$Q['repo']; Kind = [string]$Q['kind']; Number = [int]$Q['number']; StoryId = $Q['storyId']
             Index = [int]$Q['index']; HeadRef = [string]$Q['branch'] }
  if ($Q.Contains('crossRepository') -and $null -ne $Q['crossRepository']) { $item.IsFork = [bool]$Q['crossRepository'] }
  if ($Q.Contains('storyIssue') -and $null -ne $Q['storyIssue']) { $item.StoryIssue = $Q['storyIssue'] }
  $item
}

# ---- Task 7B: resolving, preparing and removing the worktrees themselves ----

# The queue file of the run that holds an item: queue-work.json first, then queue-plan.json. Returns the item as a hashtable.
function Get-WtQueueItem([string]$RunId, [int]$Index) {
  Assert-QcRunId $RunId
  $dir = Join-Path (Get-ApPaths).Runs $RunId
  foreach ($phase in 'work', 'plan') {
    $file = Join-Path $dir "queue-$phase.json"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
    $queue = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
    $hit = @(@($queue['items']) | Where-Object { [int]$_['index'] -eq $Index }) | Select-Object -First 1
    if ($hit) { return $hit }
  }
  throw (New-ApError -Id 'ApStateError' -Message "Run $RunId has no queue item $Index.")
}

# Resolves symlinks one path component at a time (the fallback where /bin/realpath is absent). Throws if a component is missing.
function Resolve-ApPathManual([string]$Path, [int]$Depth = 0) {
  if ($Depth -gt 32) { throw (New-ApError -Id 'ApWorktreeError' -Message "Too many symbolic links resolving '$Path'.") }
  $full = [IO.Path]::GetFullPath($Path)
  $root = [IO.Path]::GetPathRoot($full)
  $current = $root
  foreach ($part in $full.Substring($root.Length).Split([IO.Path]::DirectorySeparatorChar, [StringSplitOptions]::RemoveEmptyEntries)) {
    $next = Join-Path $current $part
    $info = Get-Item -LiteralPath $next -Force -ErrorAction Stop
    $target = if ($info.LinkTarget) { $info.ResolveLinkTarget($true) }
    $current = if ($target) { Resolve-ApPathManual $target.FullName ($Depth + 1) } else { $next }
  }
  $current
}

# The real path of an existing file or folder. /bin/realpath (macOS 13+) when present, else component by component.
function Resolve-ApRealPath([string]$Path) {
  if (Test-Path -LiteralPath '/bin/realpath' -PathType Leaf) {
    # Host commands run in a fixed folder (exec.ps1), so a relative path is made absolute against the current location first.
    $r = Invoke-ApExternal -Name '/bin/realpath' -Arguments @([IO.Path]::GetFullPath($Path, (Get-Location).ProviderPath))
    if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApWorktreeError' -Message (Protect-ApText "Cannot resolve '$Path': $($r.StdErr.Trim())")) }
    return ([string]$r.StdOut).Trim()
  }
  try { Resolve-ApPathManual $Path } catch [System.Management.Automation.ItemNotFoundException] {
    throw (New-ApError -Id 'ApWorktreeError' -Message "Cannot resolve '$Path': it does not exist.")
  }
}

# The worktree path of a queue item, as a real path that is verified to lie strictly inside <workspace>. Both sides are
# resolved first, because on macOS /var and /tmp are symlinks and a link inside the workspace may point anywhere.
function Resolve-ApItemWorktree {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][int]$Index)
  $item = Get-WtQueueItem -RunId $RunId -Index $Index
  $workspace = Resolve-ApRealPath ([string](Read-ApCommandConfig)['workspace'])
  $worktree = Resolve-ApRealPath ([string]$item['worktree'])
  $sep = [string][IO.Path]::DirectorySeparatorChar
  $cmp = if ($sep -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  $prefix = $workspace.TrimEnd('/', '\') + $sep
  if (-not $worktree.StartsWith($prefix, $cmp)) {
    throw (New-ApError -Id 'ApWorktreeError' -Message "The worktree of item $RunId/$Index resolves to '$worktree', which is not inside the workspace '$workspace'.")
  }
  $worktree
}

# ---- trusting a worktree ----
# The sandbox can write a worktree's own .git, so host git never reads it. The admin dir is found from the clone's side:
# <clone>/.git/worktrees/<name>/gitdir (written by git, outside the sandbox) names the worktree's .git file. Returns $null when
# no admin dir belongs to the path.
function Get-WtAdminDir([string]$Clone, [string]$Path) {
  $root = Join-Path $Clone '.git/worktrees'
  if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $null }
  $real = try { Resolve-ApPathManual $Path } catch { return $null }
  $found = [System.Collections.Generic.List[string]]::new()
  foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -Force)) {
    if ($d.LinkTarget) { continue }
    $f = Get-Item -LiteralPath (Join-Path $d.FullName 'gitdir') -Force -ErrorAction SilentlyContinue
    if (-not $f -or $f.PSIsContainer -or $f.LinkTarget -or $f.Length -gt 4096) { continue }
    $line = [string](Get-Content -LiteralPath $f.FullName -TotalCount 1)
    if (-not $line) { continue }
    # git 2.48+ with worktree.useRelativePaths writes a path relative to the admin dir.
    if (-not [IO.Path]::IsPathRooted($line)) { $line = Join-Path $d.FullName $line }
    $target = try { Resolve-ApPathManual (Split-Path -Parent $line) } catch { continue }
    if ($target -ceq $real) { $found.Add($d.FullName) }
  }
  if ($found.Count -ne 1) { return $null }   # none or several: not verifiable
  if (-not (Test-WtAdminCommonDir $Clone $found[0])) { return $null }
  $cw = Get-Item -LiteralPath (Join-Path $found[0] 'config.worktree') -Force -ErrorAction SilentlyContinue
  if ($cw -and $cw.LinkTarget) { return $null }   # belt and braces: a linked config.worktree would redirect git's config
  $found[0]
}

# git reads <admin>/commondir to find the common dir (config, hooks, objects): the whole file, with only trailing CR/LF
# stripped, used verbatim (no trimming). The host parses it the same way and accepts exactly two forms: `../..` (what git
# writes) or the clone's own absolute .git path. The sandbox is denied writing the file too, so the gap between this check
# and git's later read is accepted.
function Test-WtAdminCommonDir([string]$Clone, [string]$Admin) {
  $f = Get-Item -LiteralPath (Join-Path $Admin 'commondir') -Force -ErrorAction SilentlyContinue
  if (-not $f -or $f.PSIsContainer -or $f.LinkTarget -or $f.Length -gt 4096) { return $false }
  $bytes = try { [IO.File]::ReadAllBytes($f.FullName) } catch { return $false }
  if ($bytes.Length -gt 4096) { return $false }
  $text = [Text.Encoding]::UTF8.GetString($bytes).TrimEnd("`r", "`n")
  if (-not $text -or $text -cmatch '[\r\n\x00]' -or $text -cne $text.Trim()) { return $false }
  $dotGit = Join-Path $Clone '.git'
  if ($text -cne '../..') {
    $resolvedDotGit = try { Resolve-ApPathManual $dotGit } catch { return $false }
    if ($text -cne $dotGit -and $text -cne $resolvedDotGit) { return $false }
  }
  $target = if ([IO.Path]::IsPathRooted($text)) { $text } else { Join-Path $Admin $text }
  try { (Resolve-ApPathManual $target) -ceq (Resolve-ApPathManual $dotGit) } catch { $false }
}

# C1: the git prefix for a host command on the main clone: --git-dir=<clone>/.git, never `-C <clone>`, so git never searches
# upwards or follows a `gitdir:` file. The clone folder and its .git must be real folders (not links, not a file), and .git
# must hold no commondir file: a planted one would point git at a config (credential helper, hooks) the sandbox wrote.
# The sandbox is also denied writing these (enforcement.ps1); this check is the host-side half. Throws ApWorktreeError.
function Get-ApCloneGit([string]$Clone) {
  $c = Get-Item -LiteralPath $Clone -Force -ErrorAction SilentlyContinue
  if (-not $c -or -not $c.PSIsContainer -or $c.LinkTarget) { throw (New-ApError -Id 'ApWorktreeError' -Message "The clone $Clone is missing or is not a plain folder.") }
  $dotGit = Join-Path $Clone '.git'
  $g = Get-Item -LiteralPath $dotGit -Force -ErrorAction SilentlyContinue
  if (-not $g -or -not $g.PSIsContainer -or $g.LinkTarget) {
    throw (New-ApError -Id 'ApWorktreeError' -Message "Refusing to run git in ${Clone}: its .git is not a plain folder (a file or a link redirects git).")
  }
  if (Test-Path -LiteralPath (Join-Path $dotGit 'commondir')) {
    throw (New-ApError -Id 'ApWorktreeError' -Message "Refusing to run git in ${Clone}: .git/commondir exists, so git would read another folder's config.")
  }
  , [string[]]@("--git-dir=$dotGit")   # one array object, so `(Get-ApCloneGit $c) + @(...)` concatenates arrays
}

# Hardened host git on the main clone (Get-ApCloneGit, clean environment with Get-ApHardHostEnv). Returns the result.
function Invoke-WtCloneGit([string]$Clone, [string[]]$GitArgs) {
  Invoke-ApExternal -Name 'git' -Arguments ([string[]]((Get-ApCloneGit $Clone) + $GitArgs)) -Environment (Get-ApHardHostEnv) -CleanEnvironment
}

# The git prefix for a host command inside a worktree: explicit admin dir and work tree, never `-C <path>`, no fsmonitor, no hooks.
function Get-WtHardGit([string]$Admin, [string]$Path) {
  @("--git-dir=$Admin", "--work-tree=$Path", '-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null',
    '-c', 'submodule.recurse=false', '-c', 'diff.ignoreSubmodules=all')   # a submodule's own .git is sandbox-written too
}

# The empty tree: with GIT_ATTR_SOURCE pointing at it, host git reads no .gitattributes the sandbox wrote (git 2.40+), so no
# filter, diff or merge driver the attributes name can run.
$script:WtEmptyTree = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'

# The environment of every host git that checks out or inspects a worktree: Get-ApHardHostEnv, no user config (so no filter,
# LFS or diff driver can exist: GIT_CONFIG_GLOBAL=/dev/null, core.attributesFile=/dev/null through GIT_CONFIG_COUNT), and
# GIT_ATTR_SOURCE pointing at a tree the host resolved itself (never the sandbox-written worktree or index). Built-in
# conversions (eol, text, ident, working-tree-encoding) then apply consistently and run no code. LFS files arrive as
# pointer files. The default source is the empty tree: no attributes at all (used where conversions don't matter, and by map).
function Get-WtHardEnv {
  [OutputType([hashtable])]
  param([string]$AttrSource = $script:WtEmptyTree)
  if (-not $AttrSource) { $AttrSource = $script:WtEmptyTree }
  $e = Get-ApHardHostEnv
  $e['GIT_CONFIG_GLOBAL'] = '/dev/null'
  $n = [int]$e['GIT_CONFIG_COUNT']
  $e["GIT_CONFIG_KEY_$n"] = 'core.attributesFile'
  $e["GIT_CONFIG_VALUE_$n"] = '/dev/null'
  $e['GIT_CONFIG_COUNT'] = "$($n + 1)"
  $e['GIT_ATTR_SOURCE'] = $AttrSource
  $e
}

# The commit the host itself resolves HEAD to in a worktree (through the hardened admin-dir git), used as the attribute source
# for status. HEAD is sandbox-writable, so a worker can choose which commit's attributes govern sweep's status. No code can
# run (no drivers exist outside the clone's config); at worst a worker hides its own changes from sweep. Accepted.
# Falls back to the empty tree when git gives nothing (the commit is then simply not found, never trusted).
function Get-WtHeadSha([string[]]$Hard) {
  $r = Invoke-ApExternal -Name 'git' -Arguments ([string[]]($Hard + @('rev-parse', '--verify', '-q', 'HEAD^{commit}'))) -Environment (Get-WtHardEnv) -CleanEnvironment
  $sha = ([string]$r.StdOut).Trim()
  if ($r.ExitCode -eq 0 -and $sha -cmatch '^[0-9a-f]{40,64}$') { $sha } else { $script:WtEmptyTree }
}

# The ref the worktree's HEAD names (`refs/heads/<branch>`), or '' when HEAD is detached, read by the host through the hardened
# admin-dir git (`symbolic-ref -q HEAD`: exit 1 means detached). Any other failure, or an empty answer, throws.
function Get-WtHeadRef([string[]]$Hard) {
  $r = Invoke-ApExternal -Name 'git' -Arguments ([string[]]($Hard + @('symbolic-ref', '-q', 'HEAD'))) -Environment (Get-WtHardEnv) -CleanEnvironment
  if ($r.ExitCode -eq 1) { return '' }
  $ref = ([string]$r.StdOut).Trim()
  if ($r.ExitCode -ne 0 -or -not $ref) {
    throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git symbolic-ref HEAD exited $($r.ExitCode): $(([string]$r.StdErr).Trim())"))
  }
  $ref
}

# ---- clean-up ----

# The newest sign of use: the folder, and the worktree's own HEAD and index files.
function Get-WtLastTouch([string]$Path) {
  $times = [System.Collections.Generic.List[datetime]]::new()
  $times.Add((Get-Item -LiteralPath $Path).LastWriteTimeUtc)
  $dotGit = Join-Path $Path '.git'
  if (Test-Path -LiteralPath $dotGit -PathType Leaf) {
    $gitDir = ((Get-Content -LiteralPath $dotGit -Raw) -replace '^gitdir:\s*', '').Trim()
    foreach ($n in 'HEAD', 'index') {
      $f = Join-Path $gitDir $n
      if (Test-Path -LiteralPath $f -PathType Leaf) { $times.Add((Get-Item -LiteralPath $f).LastWriteTimeUtc) }
    }
  }
  ($times | Measure-Object -Maximum).Maximum
}

# Worktrees of the clone that live under .wt/: @{ Path; Folder; Branch } (Branch is $null when detached).
function Get-WtWorktrees([string]$Clone) {
  $r = Invoke-WtCloneGit $Clone @('worktree', 'list', '--porcelain')
  if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "git worktree list exited $($r.ExitCode): $($r.StdErr.Trim())")) }
  foreach ($block in ([string]$r.StdOut -split '(?:\r?\n){2,}')) {
    if ($block -cnotmatch '(?m)^worktree (.+?)\r?$') { continue }
    $path = $Matches[1]
    if ((Split-Path -Leaf (Split-Path -Parent $path)) -cne '.wt') { continue }
    $branch = if ($block -cmatch '(?m)^branch refs/heads/(.+?)\r?$') { $Matches[1] }
    @{ Path = $path; Folder = Split-Path -Leaf $path; Branch = $branch }
  }
}

# Removes the worktrees (and their containers) that are finished: PR merged or closed, detached for over a day, or untouched
# for over a week. Returns the removed paths. A failure on one worktree does not stop the others; the failures are thrown together
# at the end. A worktree whose containers cannot be listed or removed is kept, so the next sweep can find them again.
function Remove-ApWorktrees {
  [CmdletBinding()]
  [OutputType([string[]])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Snapshot,
    [Parameter(Mandatory)][DateTimeOffset]$Now,
    [string]$Workspace
  )
  if (-not $Workspace) { $Workspace = [string](Read-ApCommandConfig)['workspace'] }
  $repo = [string]$Snapshot['Repo']
  $clone = Join-Path $Workspace ($repo -replace '/', '__')
  if (-not (Test-Path -LiteralPath $clone -PathType Container)) { return @() }
  [void](Get-ApCloneGit $clone)   # C1: refuse a tampered clone before any git runs

  $open = @(@($Snapshot['PullRequests']) | Where-Object { $_ })
  $done = @(@(@($Snapshot['StoryPrs']) | Where-Object { $_ -and $_['State'] -in 'merged', 'closed' }) + @(@($Snapshot['MergedSince']) | Where-Object { $_ }))
  $removed = [System.Collections.Generic.List[string]]::new()
  $failures = [System.Collections.Generic.List[string]]::new()

  foreach ($wt in @(Get-WtWorktrees $clone)) {
    try {
      $isOpen = $wt.Branch -and @($open | Where-Object { -not $_['IsCrossRepository'] -and $_['HeadRef'] -ceq $wt.Branch }).Count
      # A branch worktree is finished only by a same-repo PR on that branch: a fork can name its branch like a story's.
      $finished = -not $isOpen -and (
        ($wt.Branch -and @($done | Where-Object { -not $_['IsCrossRepository'] -and $_['HeadRef'] -ceq $wt.Branch }).Count) -or
        ($wt.Folder -cmatch '^(?:fork-)?pr-(\d+)$' -and @($done | Where-Object { [int]$_['Number'] -eq [int]$Matches[1] }).Count))
      $remove = $finished
      if (-not $remove -and (Test-Path -LiteralPath $wt.Path -PathType Container)) {
        $age = $Now.UtcDateTime - (Get-WtLastTouch $wt.Path)
        $remove = $age -gt [timespan]::FromDays(7) -or (-not $wt.Branch -and $age -gt [timespan]::FromDays(1))
        if ($remove) {
          # Idle is not finished: a dirty worktree may be the evidence an agent:failed note points to. Keep it.
          $admin = Get-WtAdminDir $clone $wt.Path
          if (-not $admin) {
            Write-Error "autopilot sweep: kept idle worktree $($wt.Path): it cannot be verified as the clone's own worktree." -ErrorAction Continue
            $remove = $false
          } else {
            $hardGit = Get-WtHardGit $admin $wt.Path
            $st = Invoke-ApExternal -Name 'git' -Arguments ($hardGit + @('status', '--porcelain', '--ignore-submodules=all')) -Environment (Get-WtHardEnv (Get-WtHeadSha $hardGit)) -CleanEnvironment
            if ($st.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message "git status exited $($st.ExitCode): $($st.StdErr.Trim())") }
            if (([string]$st.StdOut).Trim()) {
              Write-Error "autopilot sweep: kept idle worktree $($wt.Path): it has uncommitted changes." -ErrorAction Continue
              $remove = $false
            }
          }
        }
      }
      if (-not $remove) { continue }

      $env_ = (Get-ApDockerContext).Env
      $ps = Invoke-ApExternal -Name 'docker' -Arguments @('ps', '-aq', '--filter', "label=autopilot.worktree=$($wt.Folder)") -Environment $env_
      if ($ps.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message "docker ps exited $($ps.ExitCode): $($ps.StdErr.Trim())") }
      $ids = [string[]]@(([string]$ps.StdOut) -split '\s+' | Where-Object { $_ })
      if ($ids.Count) {
        $rm = Invoke-ApExternal -Name 'docker' -Arguments (@('rm', '-f') + $ids) -Environment $env_
        if ($rm.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message "docker rm exited $($rm.ExitCode): $($rm.StdErr.Trim())") }
      }
      $r = Invoke-WtCloneGit $clone @('worktree', 'remove', '--force', $wt.Path)
      if ($r.ExitCode -ne 0) { throw (New-ApError -Id 'ApExternalError' -Message "git worktree remove exited $($r.ExitCode): $($r.StdErr.Trim())") }
      $removed.Add($wt.Path)
    } catch { $failures.Add((Protect-ApText "$($wt.Folder): $($_.Exception.Message)")) }
  }
  $prune = Invoke-WtCloneGit $clone @('worktree', 'prune')
  if ($prune.ExitCode -ne 0) { $failures.Add((Protect-ApText "git worktree prune exited $($prune.ExitCode): $($prune.StdErr.Trim())")) }
  if ($failures.Count) { throw (New-ApError -Id 'ApWorktreeError' -Message "Worktree clean-up of ${repo}: $($failures -join '; ')") }
  [string[]]$removed
}
