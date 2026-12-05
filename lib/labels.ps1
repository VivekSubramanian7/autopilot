#Requires -Version 7.4
# Label and log-issue planning. Pure functions: they read what exists and say what to change; Invoke-ApChange (change.ps1) applies it.

# The queue labels one repo needs. RepoConfig is the effective config from Get-ApRepoConfig.
function Get-ApRequiredLabels {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$RepoConfig)
  $queue = [string]$RepoConfig['jobs']['issues_to_prs']['label']
  $labels = [System.Collections.Generic.List[object]]::new()
  $add = { param($n, $c, $d) $labels.Add(@{ Name = $n; Color = $c; Description = $d }) }
  & $add $queue '0E8A16' 'Queue: the agent should do this'
  & $add 'agent:working' 'FBCA04' 'The agent is working on it'
  & $add 'agent:done' '5319E7' 'The agent finished'
  & $add 'agent:failed' 'B60205' 'The agent gave up; needs a human'
  & $add 'agent:reviewed' 'C5DEF5' 'The agent has reviewed this PR'
  & $add 'agent:planned' '0052CC' 'The agent posted a plan'
  & $add 'agent:needs-info' 'D876E3' 'The agent needs more information'
  & $add 'agent:replan' 'E99695' 'The agent must plan this again'
  if ($RepoConfig['planning'] -is [System.Collections.IDictionary] -and $RepoConfig['planning']['require_approval'] -eq $true) {
    & $add 'plan-ok' '2EA44F' 'The owner approved the plan'
  }
  $scope = if ($RepoConfig['pr_scope'] -is [System.Collections.IDictionary]) { [string]$RepoConfig['pr_scope']['label'] } else { '' }
  if (-not [string]::IsNullOrWhiteSpace($scope)) { & $add $scope '1D76DB' 'PRs the agent works on' }
  $labels.ToArray()
}

# Existing labels may be gh objects or hashtables with name, color, description. Never plans a delete.
function Get-ApLabelChanges {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Repo,
    [AllowEmptyCollection()][array]$Existing = @(),
    [Parameter(Mandatory)][array]$Required
  )
  foreach ($req in $Required) {
    $have = @($Existing) | Where-Object { [string]$_.name -ieq $req.Name } | Select-Object -First 1
    if (-not $have) {
      @{ Area = 'label'; Action = 'create'; Repo = $Repo; Name = $req.Name; From = $null; To = $req }
      continue
    }
    $from = @{ Name = [string]$have.name; Color = [string]$have.color; Description = [string]$have.description }
    # GitHub names are case-insensitive, so a name that differs only in case is renamed, never duplicated.
    if ($from.Name -cne $req.Name -or $from.Color -ine $req.Color -or $from.Description -cne [string]$req.Description) {
      @{ Area = 'label'; Action = 'update'; Repo = $Repo; Name = $req.Name; From = $from; To = $req }
    }
  }
}

function Get-ApLogIssueChange {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][System.Collections.IDictionary]$State,
    [Parameter(Mandatory)][bool]$PostSummary
  )
  if (-not $PostSummary) { return $null }
  $logs = $State['logIssues']
  if ($logs -is [System.Collections.IDictionary]) {
    foreach ($k in $logs.Keys) { if ([string]$k -ieq $Repo -and $logs[$k]) { return $null } }
  }
  @{ Area = 'log-issue'; Action = 'create'; Repo = $Repo }
}
