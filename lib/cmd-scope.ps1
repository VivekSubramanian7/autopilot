#Requires -Version 7.4
# `autopilot scope --repo <r> --pr <n>`: compare a story PR's changed files with its story's touch set.
# Exit 0 ok or widened (a note is posted), 4 clash (PR back to draft, issue gets agent:replan), 1 not a story PR, 2 gh/config failure.

function Invoke-ApScopeCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][int]$Pr,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
  )
  try {
    $config = Read-ApCommandConfig
    $rc = Get-ApRepoConfig -Config $config -Repo $Repo
    $snap = Get-ApCommandSnapshot $config $Repo $Now
    $pull = @($snap.PullRequests) | Where-Object { $_.Number -eq $Pr } | Select-Object -First 1
    if (-not $pull) { throw (New-ApError -Id 'ApStateError' -Message "PR #$Pr is not an open PR in scope for $Repo.") }
    $prefix = [string]$rc['jobs']['issues_to_prs']['branch_prefix']
    $claim = Get-ApPrStory -Pr $pull -BranchPrefix $prefix
    if (-not $claim) {
      Write-Error -Message "autopilot scope: PR #$Pr is not a story PR (it needs an Autopilot-Story line, from this repo, on that story's branch $($prefix)issue-<n>-<id>)." -ErrorAction Continue
      return 1
    }
    $issueNumber = [int]$claim.Issue; $storyId = $claim.StoryId
    $issue = @($snap.Issues) | Where-Object { $_.Number -eq $issueNumber } | Select-Object -First 1
    $story = if ($issue) { @((Get-ApIssuePlan $issue).Stories) | Where-Object { $_.Id -ceq $storyId } | Select-Object -First 1 }
    if (-not $story) {
      Write-Error -Message "autopilot scope: story $storyId is not in the plan of issue #$issueNumber." -ErrorAction Continue
      return 1
    }

    $touch = [string[]]@(@($story.Touch) + @(Get-ApStoryWidenPaths $issue $snap $storyId))
    $inFlight = @(Get-ApInFlight -Snapshot $snap -BranchPrefix $prefix)   # same-repo, trusted claims only
    $files = [string[]]@(@($pull.Files) | ForEach-Object { if ($_ -is [System.Collections.IDictionary]) { $_.Path } else { [string]$_ } })
    $scope = Test-ApScope -ChangedFiles $files -Touch $touch -AllowedExtra ([string[]]@($rc['planning']['allowed_extra_paths'])) -InFlight $inFlight -StoryKey "$issueNumber/$storyId"

    switch ($scope.Result) {
      'ok' { Write-Host "PR #$Pr is inside the touch set of $storyId." }
      'widen' {
        $paths = $scope.Outside -join ','
        Invoke-GhAction -Arguments @('pr', 'comment', "$Pr", '--repo', $Repo, '--body',
          "<!-- autopilot:note story=$storyId widen=$paths -->`nThe touch set of $storyId is widened by files nobody else is working on: $($scope.Outside -join ', ').")
        Write-Host "PR #$Pr widened the touch set of $storyId by $($scope.Outside.Count) file(s)."
      }
      'clash' {
        $other = $scope.ClashWith[0]
        $ref = "$($other.Issue)/$($other.StoryId)"
        # Order matters: the issue must carry agent:replan and the note before the PR leaves ready, or a failure here
        # would leave a draft holding its lane with nobody re-planning. Every step is safe to repeat.
        Invoke-GhAction -Arguments @('issue', 'edit', "$issueNumber", '--repo', $Repo, '--add-label', 'agent:replan')
        $noted = @(@($issue.Comments) | Where-Object { $_.NoteAttrs -is [System.Collections.IDictionary] -and $_.NoteAttrs['story'] -ceq $storyId -and $_.NoteAttrs['clash'] -ceq $ref })
        if (-not $noted) {
          Invoke-GhAction -Arguments @('issue', 'comment', "$issueNumber", '--repo', $Repo, '--body',
            "<!-- autopilot:note story=$storyId clash=$ref -->`nPR #$Pr for story $storyId changes files that story #$ref is working on: $($scope.Outside -join ', '). The PR is back to draft; please re-plan.")
        }
        if (-not $pull.IsDraft) { Invoke-GhAction -Arguments @('pr', 'ready', '--undo', "$Pr", '--repo', $Repo) }
        Write-Error -Message "autopilot scope: PR #$Pr clashes with #$ref." -ErrorAction Continue
        return 4
      }
    }
  } catch {
    Write-Error -Message (Protect-ApText "autopilot scope: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  0
}
