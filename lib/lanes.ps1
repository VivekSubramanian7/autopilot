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

function ConvertTo-ApTime($Text) {
  $t = [DateTimeOffset]::MinValue
  if ([DateTimeOffset]::TryParse([string]$Text, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)) { $t } else { [DateTimeOffset]::MinValue }
}

# Failed notes about the story, and whether it is stopped: 2+ failures with the newest one newer than the newest human issue comment.
# A human comment is any issue comment that is not an autopilot marker comment (plan, note, summary, review) by autopilot's login.
function Get-ApStoryFailureState {
  param([hashtable]$Issue, [hashtable]$Snapshot, [string]$StoryId)
  $failed = @(Get-ApIssueStoryNotes $Issue $Snapshot $StoryId | Where-Object { $_.NoteAttrs['result'] -ceq 'failed' })
  $human = @(@($Issue.Comments) | Where-Object { Test-ApHumanMarker $_ } | ForEach-Object { ConvertTo-ApTime $_.CreatedAt })
  $h = if ($human.Count -gt 0) { ($human | Measure-Object -Maximum).Maximum } else { [DateTimeOffset]::MinValue }
  $newest = if ($failed.Count -gt 0) { (@($failed | ForEach-Object { ConvertTo-ApTime $_.CreatedAt }) | Measure-Object -Maximum).Maximum } else { [DateTimeOffset]::MinValue }
  @{ Failures = $failed.Count; Stopped = [bool]($failed.Count -ge 2 -and $newest -gt $h) }
}

# I1: the owner approved this plan: the plan-ok label is on the issue and was added after the plan comment was posted. A label
# whose time is unknown (PlanOkAt missing) is not approval; `autopilot post` also removes plan-ok whenever a plan is posted.
function Test-ApPlanApproved([hashtable]$Issue, [hashtable]$Plan) {
  if (@($Issue.Labels) -notcontains 'plan-ok' -or -not $Issue.PlanOkAt -or -not $Plan.Found) { return $false }
  (ConvertTo-ApTime $Issue.PlanOkAt) -gt (ConvertTo-ApTime $Plan.CreatedAt)
}

# The story a PR claims, trusted only when the PR is from this repo (not a fork) and its head ref is exactly the story's branch
# <BranchPrefix>issue-<n>-<id>, with <n> and <id> from the same `Autopilot-Story: #<n>/<id>` body line. Anyone can write that
# line in a PR body; only autopilot's own story PR sits on the story's branch. -Issue: only a line naming that issue counts.
# Takes a snapshot PR (Body, HeadRef, IsCrossRepository) or a gh row (body, headRefName, isCrossRepository).
# Returns @{ Issue; StoryId } or $null.
function Get-ApPrStory {
  [CmdletBinding()]
  param([Parameter(Mandatory)]$Pr, [AllowEmptyString()][string]$BranchPrefix = 'agent/', [int]$Issue = 0)
  if ($Pr.IsCrossRepository) { return $null }
  $issueRx = if ($Issue -gt 0) { "$Issue" } else { '\d+' }
  if ([string]$Pr.Body -notmatch "(?m)^Autopilot-Story:\s*#($issueRx)/(\S+)") { return $null }
  $n = 0
  if (-not [int]::TryParse($Matches[1], [ref]$n) -or $n -le 0) { return $null }
  $id = $Matches[2]
  $head = if ($null -ne $Pr.HeadRef) { [string]$Pr.HeadRef } else { [string]$Pr.HeadRefName }
  if ($head -cne "${BranchPrefix}issue-$n-$id") { return $null }
  @{ Issue = $n; StoryId = $id }
}

function Get-ApInFlight {
  [CmdletBinding()]
  param([Parameter(Mandatory)][hashtable]$Snapshot, [string]$BranchPrefix = 'agent/')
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

  # Open story PRs the story list may not know about (an issue that lost its queue label still has work on a branch).
  # Only same-repo PRs count: a fork can name its branch anything and write any body. A story is claimed by the trusted
  # Autopilot-Story line (Get-ApPrStory: the line and the head ref agree); an agent-prefixed head is a second net.
  foreach ($pr in @($Snapshot.PullRequests)) {
    if ($pr.IsCrossRepository) { continue }
    $head = if ($pr.ContainsKey('HeadRef')) { [string]$pr.HeadRef } else { [string]$pr.HeadRefName }
    $claim = Get-ApPrStory -Pr $pr -BranchPrefix $BranchPrefix
    $byHead = $BranchPrefix -and $head.StartsWith($BranchPrefix, [StringComparison]::Ordinal)
    if (-not $claim -and -not $byHead) { continue }
    $files = @(@($pr.Files) | ForEach-Object { if ($_ -is [System.Collections.IDictionary]) { $_.Path } else { [string]$_ } })
    if ($claim) { & $add "$($claim.Issue)/$($claim.StoryId)" $claim.Issue $claim.StoryId 'open-pr' $files }
    elseif ($head -match ('^' + [regex]::Escape($BranchPrefix) + 'issue-(\d+)-(\S+)$')) { & $add "$([int]$Matches[1])/$($Matches[2])" ([int]$Matches[1]) $Matches[2] 'open-pr' $files }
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
    $inFlight = @(Get-ApInFlight -Snapshot $snap -BranchPrefix ([string]$repoConfig['jobs']['issues_to_prs']['branch_prefix']))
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
        $fs = Get-ApStoryFailureState $issue $snap $story.Id
        $candidates.Add(@{
            Repo = $snap.Repo; Issue = $issue.Number; IssueLabels = @($issue.Labels); Story = $story; Failures = $fs.Failures; Stopped = $fs.Stopped
            Approved = (Test-ApPlanApproved $issue $plan)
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
      if ($c.Stopped) { & $wait $info 'failed-twice' @(); continue }
      if ($needApproval -and -not $c.Approved) { & $wait $info 'approval' @(); continue }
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
