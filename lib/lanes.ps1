#Requires -Version 7.4
# Lanes: which stories may run now. Pure logic over snapshots (no I/O, no gh).

$script:ApPriorityRank = @{ p0 = 0; p1 = 1; p2 = 2 }

function Get-ApIssueStoryNotes {
  # Notes about one story: issue comments plus the comments of that story's PRs.
  param([hashtable]$Issue, [hashtable]$Snapshot, [string]$StoryId)
  $comments = [System.Collections.Generic.List[object]]::new()
  foreach ($c in @($Issue.Comments)) { $comments.Add($c) }
  $prNumbers = @(@($Snapshot.StoryPrs) | Where-Object { $_.Issue -eq $Issue.Number -and $_.StoryId -ceq $StoryId } | ForEach-Object { $_.Number })
  foreach ($pr in @($Snapshot.PullRequests)) {
    if ($pr.Number -in $prNumbers) { foreach ($c in @($pr.Comments)) { $comments.Add($c) } }
  }
  @($comments | Where-Object { $_.NoteAttrs -is [System.Collections.IDictionary] -and $_.NoteAttrs['story'] -ceq $StoryId })
}

function Get-ApStoryWidenPaths {
  param([hashtable]$Issue, [hashtable]$Snapshot, [string]$StoryId)
  foreach ($n in (Get-ApIssueStoryNotes $Issue $Snapshot $StoryId)) {
    if ($n.NoteAttrs.Contains('widen')) {
      foreach ($p in ([string]$n.NoteAttrs['widen']).Split(',')) { if ($p.Trim()) { $p.Trim() } }
    }
  }
}

function Get-ApIssuePlan([hashtable]$Issue) { Get-ApPlanFromComments -Comments @($Issue.Comments) }

function Get-ApInFlight {
  [CmdletBinding()]
  param([Parameter(Mandatory)][hashtable]$Snapshot)
  $repo = [string]$Snapshot.Repo
  $entries = [ordered]@{}   # '<issue>/<story>' (or 'pr#<n>') -> entry
  $add = {
    param($Key, $Issue, $StoryId, $Why, $Paths)
    if (-not $entries.Contains($Key)) {
      $entries[$Key] = @{ Repo = $repo; Issue = $Issue; StoryId = $StoryId; Touch = [System.Collections.Generic.List[string]]::new(); Why = $Why }
    }
    foreach ($p in @($Paths)) { if ($p -and -not $entries[$Key].Touch.Contains([string]$p)) { $entries[$Key].Touch.Add([string]$p) } }
  }

  foreach ($issue in @($Snapshot.Issues)) {
    $plan = Get-ApIssuePlan $issue
    $storyPrs = @(@($Snapshot.StoryPrs) | Where-Object { $_.Issue -eq $issue.Number })
    $working = @($issue.Labels) -contains 'agent:working'
    $storyIds = @(@($plan.Stories | ForEach-Object { $_.Id }) + @($storyPrs | ForEach-Object { $_.StoryId }) | Select-Object -Unique)
    foreach ($id in $storyIds) {
      $prs = @($storyPrs | Where-Object { $_.StoryId -ceq $id })
      $open = @($prs | Where-Object { $_.State -eq 'open' })
      $merged = @($prs | Where-Object { $_.State -eq 'merged' })
      $why = if ($open.Count -gt 0) { 'open-pr' } elseif ($working -and $merged.Count -eq 0) { 'working' } else { $null }
      if (-not $why) { continue }
      $story = @($plan.Stories | Where-Object { $_.Id -ceq $id }) | Select-Object -First 1
      $paths = @(
        if ($story) { $story.Touch }
        Get-ApStoryWidenPaths $issue $Snapshot $id
        foreach ($pr in $open) { $pr.Files }
      )
      & $add "$($issue.Number)/$id" $issue.Number $id $why $paths
    }
  }

  # Open agent PRs the story list may not know about (an issue that lost its queue label still has work on a branch).
  foreach ($pr in @($Snapshot.PullRequests)) {
    $head = if ($pr.ContainsKey('HeadRef')) { [string]$pr.HeadRef } else { [string]$pr.HeadRefName }
    if (-not $head.StartsWith('agent/', [StringComparison]::Ordinal)) { continue }
    $files = @(@($pr.Files) | ForEach-Object { if ($_ -is [System.Collections.IDictionary]) { $_.Path } else { [string]$_ } })
    if ($head -match '^agent/issue-(\d+)-(s\d+)$') { & $add "$([int]$Matches[1])/$($Matches[2])" ([int]$Matches[1]) $Matches[2] 'open-pr' $files }
    else { & $add "pr#$($pr.Number)" 0 '' 'open-pr' $files }
  }

  @($entries.Values | ForEach-Object { $_.Touch = [string[]]$_.Touch.ToArray(); $_ })
}

function Test-ApTouchOverlap([string[]]$A, [string[]]$B) {
  foreach ($x in $A) { foreach ($y in $B) { if (Test-ApPathOverlap $x $y) { return $true } } }
  $false
}

function Select-ApRunnableStories {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][hashtable]$Config,
    [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$Snapshots,
    [Parameter(Mandatory)][DateTimeOffset]$Now
  )
  $runnable = [System.Collections.Generic.List[hashtable]]::new()
  $waiting = [System.Collections.Generic.List[hashtable]]::new()
  $wait = { param($c, $reason, $by) $waiting.Add(@{ Repo = $c.Repo; Issue = $c.Issue; StoryId = $c.StoryId; Reason = $reason; BlockedBy = [string[]]@($by) }) }

  foreach ($snap in $Snapshots) {
    $repoConfig = Get-ApRepoConfig -Config $Config -Repo $snap.Repo
    $needApproval = [bool]$repoConfig['planning']['require_approval']
    $registry = Read-ApRegistry -Text $snap.RegistryText
    $inFlight = @(Get-ApInFlight -Snapshot $snap)
    $busy = [System.Collections.Generic.List[hashtable]]::new()   # in-flight plus accepted: @{ Ref; Touch }
    foreach ($f in $inFlight) { $busy.Add(@{ Ref = "#$($f.Issue)/$($f.StoryId)"; Touch = $f.Touch }) }
    $flightKeys = @($inFlight | ForEach-Object { "$($_.Issue)/$($_.StoryId)" })

    $candidates = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($issue in @($snap.Issues)) {
      if (@($issue.Labels) -notcontains 'agent:planned') { continue }
      $plan = Get-ApIssuePlan $issue
      if (-not $plan.Found) { continue }
      $validation = Test-ApPlan -Plan $plan -Registry $registry -RepoFiles ([string[]]@($snap.RepoFiles)) -MaxStories ([int]$repoConfig['planning']['max_stories'])   # a plan is valid only with no parse errors AND no validation errors
      if (@($plan.Errors).Count + @($validation).Count -gt 0) { continue }
      $prs = @($snap.StoryPrs | Where-Object { $_.Issue -eq $issue.Number })
      foreach ($story in $plan.Stories) {
        if (@($prs | Where-Object { $_.StoryId -ceq $story.Id -and $_.State -in 'open', 'merged' }).Count -gt 0) { continue }
        if ($flightKeys -contains "$($issue.Number)/$($story.Id)") { continue }
        $failures = @(Get-ApIssueStoryNotes $issue $snap $story.Id | Where-Object { $_.NoteAttrs['result'] -ceq 'failed' }).Count
        $candidates.Add(@{
            Repo = $snap.Repo; Issue = $issue.Number; IssueLabels = @($issue.Labels); Story = $story; Failures = $failures
            Created = [datetime]::Parse([string]$issue.CreatedAt, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
            CreatedAt = [string]$issue.CreatedAt
            Merged = @($prs | Where-Object { $_.State -eq 'merged' } | ForEach-Object { $_.StoryId })
            Touch = [string[]]@(@($story.Touch) + @(Get-ApStoryWidenPaths $issue $snap $story.Id))
          })
      }
    }

    $ordered = @($candidates | Sort-Object { $script:ApPriorityRank[$_.Story.Priority] }, { $_.Created }, { $_.Story.Id })
    foreach ($c in $ordered) {
      $s = $c.Story
      $info = @{ Repo = $c.Repo; Issue = $c.Issue; StoryId = $s.Id }
      if ($c.Failures -ge 2) { & $wait $info 'failed-twice' @(); continue }
      if ($needApproval -and $c.IssueLabels -notcontains 'plan-ok') { & $wait $info 'approval' @(); continue }
      $unmet = @(@($s.DependsOn) | Where-Object { $c.Merged -cnotcontains $_ } | ForEach-Object { "#$($c.Issue)/$_" })
      if ($unmet.Count -gt 0) { & $wait $info 'deps' $unmet; continue }
      $blocker = $busy | Where-Object { Test-ApTouchOverlap $c.Touch $_.Touch } | Select-Object -First 1
      if ($blocker) { & $wait $info 'lane' @($blocker.Ref); continue }
      $busy.Add(@{ Ref = "#$($c.Issue)/$($s.Id)"; Touch = $c.Touch })
      $model = if ($s.Size -ceq 'l' -or $c.Failures -ge 1) { [string]$repoConfig['models']['implementer_escalation'] } else { [string]$repoConfig['models']['implementer'] }
      $runnable.Add(@{
          Repo = $c.Repo; Number = $c.Issue; Kind = 'story'; StoryId = $s.Id; Priority = $s.Priority; Size = $s.Size
          Jobs = @('implement_story'); Model = $model; CreatedAt = $c.CreatedAt
        })
    }
  }
  @{ Runnable = @($runnable); Waiting = @($waiting) }
}
