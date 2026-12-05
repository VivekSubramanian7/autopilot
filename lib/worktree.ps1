#Requires -Version 7.4
# Worktree naming. Pure functions: no git, no disk. Task 7B adds the commands that create and remove worktrees.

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
    'story' {
      $prefix = [string](Get-ApRepoConfig -Config $Config -Repo ([string]$Item['Repo']))['jobs']['issues_to_prs']['branch_prefix']
      "${prefix}issue-$($Item['Number'])-$($Item['StoryId'])"
    }
    'pr' {
      if (-not [string]$Item['HeadRef']) { throw (New-ApError -Id 'ApWorktreeError' -Message "PR #$($Item['Number']) has no head ref.") }
      [string]$Item['HeadRef']
    }
    default { "_detached-$RunId-$($Item['Index'])" }
  }
}

# The folder under .wt/ for an item. Only a story (or its PR) owns a branch-named folder; any other PR gets pr-<n>, because
# a fork's head ref can repeat (patch-1) or imitate a story branch. Plan and audit items keep their detached folder name.
function Get-ApItemFolder {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Item,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory)][string]$RunId
  )
  if ($Item['Kind'] -eq 'pr' -and -not [string]$Item['StoryId']) { return "pr-$($Item['Number'])" }
  Get-ApItemBranch -Item $Item -Config $Config -RunId $RunId
}
