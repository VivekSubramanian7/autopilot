#Requires -Version 7.4
# `autopilot sweep [--repo <r>]`: deterministic clean-up at the end of a run.
#  1. An agent:planned issue whose valid plan has every story merged is commented, loses agent:planned and is closed.
#  2. A draft story PR whose story was dropped from, or re-touched in, a newer plan is closed so it stops holding its lane.
# It never removes agent:replan: the planner does that when it posts the new plan.

function Test-ApSameTouch([string[]]$A, [string[]]$B) {
  $x = @($A | Sort-Object -CaseSensitive); $y = @($B | Sort-Object -CaseSensitive)
  $x.Count -eq $y.Count -and (-not (Compare-Object $x $y -CaseSensitive))
}

# Why a draft story PR is stale, or $null. The plan the PR was built from is the newest plan older than the PR.
function Get-ApStalePrReason($Issue, $Plan, $StoryPr) {
  if (-not $StoryPr.CreatedAt) { return $null }
  $prTime = ConvertTo-ApTime $StoryPr.CreatedAt
  if ((ConvertTo-ApTime $Plan.CreatedAt) -le $prTime) { return $null }
  $story = @($Plan.Stories | Where-Object { $_.Id -ceq $StoryPr.StoryId }) | Select-Object -First 1
  if (-not $story) { return "the newest plan no longer has story $($StoryPr.StoryId)" }
  $older = Get-ApPlanFromComments -Comments @(@($Issue.Comments) | Where-Object { (ConvertTo-ApTime $_.CreatedAt) -le $prTime })
  $was = @($older.Stories | Where-Object { $_.Id -ceq $StoryPr.StoryId }) | Select-Object -First 1
  if ($older.Found -and $was -and -not (Test-ApSameTouch $was.Touch $story.Touch)) { return "the newest plan changes the touch set of story $($StoryPr.StoryId)" }
  $null
}

function Invoke-ApSweepRepo($Config, [string]$Repo, [DateTimeOffset]$Now) {
  $rc = Get-ApRepoConfig -Config $Config -Repo $Repo
  $snap = Get-ApCommandSnapshot $Config $Repo $Now
  $registry = Read-ApRegistry -Text $snap.RegistryText
  foreach ($issue in @($snap.Issues)) {
    if (@($issue.Labels) -notcontains 'agent:planned') { continue }
    $plan = Get-ApIssuePlan $issue
    if (-not $plan.Found) { continue }
    $found = Test-ApPlan -Plan $plan -Registry $registry -RepoFiles ([string[]]@($snap.RepoFiles)) -MaxStories ([int]$rc['planning']['max_stories'])
    if (@($plan.Errors).Count + @($found).Count -gt 0) { continue }   # an invalid plan is left alone
    $prs = @(@($snap.StoryPrs) | Where-Object { $_.Issue -eq $issue.Number })
    $merged = @($prs | Where-Object { $_.State -eq 'merged' })

    $mergedPrs = @(foreach ($s in $plan.Stories) {
        @($merged | Where-Object { $_.StoryId -ceq $s.Id } | Sort-Object { $_.Number } | Select-Object -First 1)
      })
    if ($mergedPrs.Count -eq @($plan.Stories).Count) {
      $list = ($mergedPrs | ForEach-Object { "#$($_.Number)" }) -join ', '
      Invoke-GhAction -Arguments @('issue', 'comment', "$($issue.Number)", '--repo', $Repo, '--body', "All stories merged: $list")
      Invoke-GhAction -Arguments @('issue', 'edit', "$($issue.Number)", '--repo', $Repo, '--remove-label', 'agent:planned')
      Invoke-GhAction -Arguments @('issue', 'close', "$($issue.Number)", '--repo', $Repo)
      Write-Host "Closed $Repo#$($issue.Number): all stories merged ($list)."
      continue
    }

    foreach ($pr in @($prs | Where-Object { $_.State -eq 'open' -and $_.IsDraft })) {
      $reason = Get-ApStalePrReason $issue $plan $pr
      if (-not $reason) { continue }
      Invoke-GhAction -Arguments @('pr', 'close', "$($pr.Number)", '--repo', $Repo, '--comment',
        "<!-- autopilot:note story=$($pr.StoryId) result=replanned -->`nClosing this draft PR: $reason, so its lane is free for the re-planned work.")
      Write-Host "Closed draft PR $Repo#$($pr.Number): $reason."
    }
  }
}

function Invoke-ApSweepCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([string]$Repo, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  try {
    $config = Read-ApCommandConfig
    $repos = if ($Repo) { @($Repo) } else { @(@($config['repos']) | ForEach-Object { [string]$_['name'] }) }
    foreach ($r in $repos) { Invoke-ApSweepRepo $config $r $Now }
  } catch {
    Write-Error -Message (Protect-ApText "autopilot sweep: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  0
}
