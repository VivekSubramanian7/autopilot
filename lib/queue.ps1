#Requires -Version 7.4
# Queue builder: which jobs run on which PR, issue or story. Pure logic over snapshots (no I/O, no gh).

# Work-phase job priority (Global Constraints). plan_issue runs only in the plan phase.
$ApJobOrder = @('merge', 'fix_ci', 'implement_story:p0', 'fix_review_comments', 'update_from_main', 'review_prs', 'implement_story', 'audit_knowledge')

$script:ApHumanPushQuiet = [TimeSpan]::FromMinutes(10)
$script:ApFailingChecks = @('FAILURE', 'ERROR', 'TIMED_OUT', 'CANCELLED')
$script:ApGreenChecks = @('SUCCESS', 'SKIPPED', 'NEUTRAL')

function Get-QueueMax([object[]]$Times) {
  $max = [DateTimeOffset]::MinValue
  foreach ($t in $Times) { if ($t -gt $max) { $max = $t } }
  $max
}

# A comment written by a human: not an autopilot marker comment (note, review, summary, plan) by autopilot's own login (a
# marker comment by anyone else is Untrusted, I1), not empty (a bare APPROVED review has no body), and not by a bot
# (codecov, vercel, github-actions, ...).
function Test-QueueHumanComment($Comment) {
  $body = [string]$Comment.Body
  [bool]($body.Trim() -and (Test-ApHumanMarker $Comment) -and -not (Test-QueueBotLogin ([string]$Comment.Author)))
}

# True for a comment that is not autopilot's own: unmarked, or marked by another login (Untrusted, I1).
function Test-ApHumanMarker($Comment) {
  [bool]([string]$Comment.Body -notmatch '^\s*<!--\s*autopilot:' -or $Comment.Untrusted)
}

# The newest of: an agent note, an agent review, an agent commit. Agent inline review comments carry no marker but
# share the review's time, so a strict "newer than" never mistakes them for human comments.
function Get-QueueAgentLastActivity($Item) {
  Get-QueueMax @(
    foreach ($c in @($Item.Comments)) { if ($c.IsAgentNote -or $c.IsAgentReview) { ConvertTo-ApTime $c.CreatedAt } }
    foreach ($c in @($Item.Commits)) { if ($c.IsAgent) { ConvertTo-ApTime $c.Date } }
  )
}

function Test-QueueHumanCommentSince($Item, [DateTimeOffset]$Since) {
  [bool](@($Item.Comments | Where-Object { (Test-QueueHumanComment $_) -and (ConvertTo-ApTime $_.CreatedAt) -gt $Since }).Count)
}

function Test-QueueStartsWith([string]$Text, [string]$Prefix) { [bool]($Prefix -and $Text.StartsWith($Prefix, [StringComparison]::Ordinal)) }

# dependabot appears as 'dependabot', 'dependabot[bot]' or 'app/dependabot' depending on the API.
function Get-QueueLogin([string]$Login) { ($Login -replace '^app/', '' -replace '\[bot\]$', '') }

# A bot login carries the 'app/' prefix or the '[bot]' suffix that Get-QueueLogin strips.
function Test-QueueBotLogin([string]$Login) { [bool]((Get-QueueLogin $Login) -cne $Login) }

function Get-QueueJobRank([string]$Job) {
  $i = [array]::IndexOf($ApJobOrder, $Job)
  if ($i -lt 0) { $ApJobOrder.Count } else { $i }
}

# Whether a job's switch is on for the repo. merge is gated by merge.allowed inside its own rule.
function Test-QueueJobOn($RepoConfig, [string]$Job) {
  switch ($Job) {
    { $_ -in 'fix_ci', 'fix_review_comments', 'update_from_main', 'review_prs' } { return [bool]$RepoConfig['jobs'][$Job]['on'] }
    { $_ -in 'plan_issue', 'implement_story' } { return [bool]$RepoConfig['jobs']['issues_to_prs']['on'] }
    default { return $true }
  }
}

# Skips shared by PR and issue items. Returns @{ Skip; Stale }.
function Get-QueueSkip($Item, [DateTimeOffset]$Now, [TimeSpan]$StaleAfter) {
  $labels = @($Item.Labels)
  $stale = $false
  if ($labels -contains 'agent:working') {
    if ((ConvertTo-ApTime $Item.UpdatedAt) -gt $Now - $StaleAfter) { return @{ Skip = $true; Stale = $false } }
    $stale = $true
  }
  $humanCommits = @(@($Item.Commits) | Where-Object { -not $_.IsAgent } | ForEach-Object { ConvertTo-ApTime $_.Date })
  $lastHumanPush = Get-QueueMax $humanCommits
  if ($lastHumanPush -gt $Now - $script:ApHumanPushQuiet) { return @{ Skip = $true; Stale = $stale } }
  if ($labels -contains 'agent:failed') {
    $last = Get-QueueAgentLastActivity $Item
    if (-not (Test-QueueHumanCommentSince $Item $last) -and -not ($lastHumanPush -gt $last)) { return @{ Skip = $true; Stale = $stale } }
  }
  @{ Skip = $false; Stale = $stale }
}

function Test-QueuePrInScope($Pr, $RepoConfig) {
  $scope = $RepoConfig['pr_scope']
  if ([string]$Pr.BaseRef -notin @($scope['base_branches'])) { return $false }
  if ([string]$scope['label'] -and @($Pr.Labels) -notcontains [string]$scope['label']) { return $false }
  if ($scope['skip_drafts'] -and $Pr.IsDraft) { return $false }
  $author = Get-QueueLogin ([string]$Pr.Author)
  if (@(@($scope['skip_authors']) | Where-Object { (Get-QueueLogin ([string]$_)) -ieq $author }).Count) { return $false }
  $true
}

function Get-QueuePrJob($Pr, $Snapshot, $RepoConfig) {
  $prefix = [string]$RepoConfig['jobs']['issues_to_prs']['branch_prefix']
  $isAgentBranch = Test-QueueStartsWith ([string]$Pr.HeadRef) $prefix
  $conclusions = @(@($Pr.Checks) | ForEach-Object { [string]$_.Conclusion })
  $jobs = [System.Collections.Generic.List[string]]::new()

  if ($Snapshot.HasWorkflows -and @($conclusions | Where-Object { $_ -in $script:ApFailingChecks }).Count) { $jobs.Add('fix_ci') }
  if (Test-QueueHumanCommentSince $Pr (Get-QueueAgentLastActivity $Pr)) { $jobs.Add('fix_review_comments') }
  if ([int]$Pr.BehindBy -gt 0) { $jobs.Add('update_from_main') }
  if (-not $isAgentBranch) {
    $newestCommit = Get-QueueMax @(@($Pr.Commits) | ForEach-Object { ConvertTo-ApTime $_.Date })
    $reviewed = @(@($Pr.Comments) | Where-Object { $_.IsAgentReview -and (ConvertTo-ApTime $_.CreatedAt) -gt $newestCommit }).Count
    if (-not $reviewed) { $jobs.Add('review_prs') }
  }

  $m = $RepoConfig['merge']
  $labels = @($Pr.Labels)
  # An agent PR is an agent-branch PR the worker finished (agent:done). Unfinished work (open comments, red CI, a worker
  # still on it or failed) is never merged.
  $finished = $labels -notcontains 'agent:working' -and $labels -notcontains 'agent:failed' -and
    $jobs -notcontains 'fix_ci' -and $jobs -notcontains 'fix_review_comments'
  # Green: every check passed. A repo with workflows must also have reported at least one check (CI not started yet is not green).
  $green = -not @($conclusions | Where-Object { $_ -notin $script:ApGreenChecks }).Count -and -not ($Snapshot.HasWorkflows -and $conclusions.Count -eq 0)
  if ($m['allowed'] -and -not $Pr.IsDraft -and $finished -and
    (-not $m['only_agent_prs'] -or ($isAgentBranch -and $labels -contains 'agent:done')) -and
    (-not [string]$m['require_label'] -or $labels -contains [string]$m['require_label']) -and
    (-not $m['require_green_ci'] -or $green)) { $jobs.Add('merge') }

  if ($Pr.IsCrossRepository) { return @($jobs | Where-Object { $_ -eq 'review_prs' }) }   # the agent cannot push to a fork
  @($jobs)
}

function Get-QueuePlanJob($Issue, $Snapshot, $RepoConfig) {
  $labels = @($Issue.Labels)
  $plan = Get-ApPlanFromComments -Comments @($Issue.Comments)
  $errors = @()
  if ($plan.Found) {
    $registry = Read-ApRegistry -Text $Snapshot.RegistryText
    $validation = Test-ApPlan -Plan $plan -Registry $registry -RepoFiles ([string[]]@($Snapshot.RepoFiles)) -MaxStories ([int]$RepoConfig['planning']['max_stories'])
    $errors = @(@($plan.Errors) + @($validation))   # valid only with no parse errors AND no validation errors
  }
  $result = @{ Plan = $true; PlanErrors = $errors }
  if ($labels -contains 'agent:replan') { return $result }
  if ($labels -contains 'agent:needs-info') {
    if (Test-QueueHumanCommentSince $Issue (Get-QueueAgentLastActivity $Issue)) { return $result }
    return @{ Plan = $false }
  }
  if (-not $plan.Found) { return @{ Plan = ($labels -notcontains 'agent:failed') } }
  if ($errors.Count) {
    # Re-plan an invalid plan once: a plan=invalid note since the newest plan comment means it already failed twice.
    $planAt = ConvertTo-ApTime $plan.CreatedAt
    $flagged = @(@($Issue.Comments) | Where-Object { $_.IsAgentNote -and $_.NoteAttrs['plan'] -ceq 'invalid' -and (ConvertTo-ApTime $_.CreatedAt) -ge $planAt }).Count
    return $(if ($flagged) { @{ Plan = $false } } else { $result })
  }
  @{ Plan = $false }
}

function Get-QueueModel($RepoConfig, [string[]]$Jobs) {
  $models = $RepoConfig['models']
  if ($Jobs -contains 'plan_issue') { return [string]$models['planner'] }
  if ($Jobs -contains 'audit_knowledge') { return [string]$models['knowledge'] }
  if ($Jobs.Count -eq 1 -and $Jobs[0] -eq 'review_prs') { return [string]$models['reviewer'] }
  [string]$models['implementer']
}

# IsFork: the PR's head is on a fork ($false for issues and stories). StoryIssue: the issue whose story StoryId names.
function New-QueueItem([string]$Repo, [int]$Number, [string]$Kind, [string[]]$Jobs, $StoryId, [string]$Model, $PlanErrors, [bool]$Stale, $CreatedAt,
  [bool]$IsFork = $false, $StoryIssue = $null) {
  @{ Repo = $Repo; Number = $Number; Kind = $Kind; Jobs = $Jobs; StoryId = $StoryId; Model = $Model
     PlanErrors = @($PlanErrors); Stale = $Stale; CreatedAt = $CreatedAt; IsFork = $IsFork; StoryIssue = $StoryIssue }
}

# The story a PR works on, trusted only when the PR is from this repo (not a fork) and its head ref is exactly the story's
# branch <branch_prefix>issue-<n>-<id>, with <n> and <id> from the same Autopilot-Story line. Anyone can write that line in a
# PR body; only autopilot's own story PR sits on the story's branch. Returns @{ Issue; StoryId } or $null.
function Get-QueuePrStory($Pr, $RepoConfig) {
  if ($Pr.IsCrossRepository) { return $null }
  if ([string]$Pr.Body -notmatch '(?m)^Autopilot-Story:\s*#(\d+)/(\S+)') { return $null }
  $issue = 0
  if (-not [int]::TryParse($Matches[1], [ref]$issue) -or $issue -le 0) { return $null }
  $id = $Matches[2]
  $prefix = [string]$RepoConfig['jobs']['issues_to_prs']['branch_prefix']
  $head = if ($null -ne $Pr.HeadRef) { [string]$Pr.HeadRef } else { [string]$Pr.HeadRefName }
  if ($head -cne "${prefix}issue-$issue-$id") { return $null }
  @{ Issue = $issue; StoryId = $id }
}

function Build-ApQueue {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][hashtable[]]$Snapshots,
    [Parameter(Mandatory, Position = 2)][System.Collections.IDictionary]$State,
    [Parameter(Mandatory, Position = 3)][DateTimeOffset]$Now,
    [Parameter(Mandatory)][ValidateSet('plan', 'work')][string]$Phase
  )
  if (Test-ApPaused -Schedule $Config['schedule'] -Now $Now) { return }
  $staleAfter = ConvertFrom-ApDuration ([string]$Config['stale_after'])
  $repoOrder = @(@($Config['repos']) | ForEach-Object { ([string]$_['name']).ToLowerInvariant() })
  $lastAudit = if ($State['lastAudit'] -is [System.Collections.IDictionary]) { $State['lastAudit'] } else { @{} }
  $items = [System.Collections.Generic.List[hashtable]]::new()
  $rank = @{}   # item -> rank of its first job ($ApJobOrder index; p0 stories rank as implement_story:p0)

  $add = {
    param($Item, $RepoConfig, [string]$RankJob)
    $Item.Jobs = [string[]]@($Item.Jobs | Where-Object { Test-QueueJobOn $RepoConfig $_ } | Sort-Object { Get-QueueJobRank $_ })
    if ($Item.Jobs.Count -eq 0) { return }
    $items.Add($Item)
    $rank[$Item] = Get-QueueJobRank $(if ($RankJob) { $RankJob } else { $Item.Jobs[0] })
  }

  foreach ($snap in $Snapshots) {
    $rc = Get-ApRepoConfig -Config $Config -Repo $snap.Repo
    if ($Phase -eq 'plan') {
      if (-not $rc['jobs']['issues_to_prs']['on'] -or $null -eq $snap.RegistryText) { continue }
      foreach ($issue in @($snap.Issues)) {
        $skip = Get-QueueSkip $issue $Now $staleAfter
        if ($skip.Skip) { continue }
        $p = Get-QueuePlanJob $issue $snap $rc
        if (-not $p.Plan) { continue }
        & $add (New-QueueItem $snap.Repo $issue.Number 'issue' @('plan_issue') $null (Get-QueueModel $rc @('plan_issue')) $p.PlanErrors $skip.Stale $issue.CreatedAt) $rc
      }
      continue
    }

    foreach ($pr in @($snap.PullRequests)) {
      if (-not (Test-QueuePrInScope $pr $rc)) { continue }
      $skip = Get-QueueSkip $pr $Now $staleAfter
      if ($skip.Skip) { continue }
      $jobs = [string[]]@(Get-QueuePrJob $pr $snap $rc | Where-Object { Test-QueueJobOn $rc $_ })
      $story = Get-QueuePrStory $pr $rc
      $storyId = if ($story) { $story.StoryId } else { $null }
      $storyIssue = if ($story) { $story.Issue } else { $null }
      & $add (New-QueueItem $snap.Repo $pr.Number 'pr' $jobs $storyId (Get-QueueModel $rc $jobs) @() $skip.Stale $pr.CreatedAt ([bool]$pr.IsCrossRepository) $storyIssue) $rc
    }

    $since = if ($lastAudit.Contains($snap.Repo)) { ConvertTo-ApTime $lastAudit[$snap.Repo] } else { $null }
    if ($null -eq $since -or $Now - $since -ge (ConvertFrom-ApDuration ([string]$rc['knowledge']['audit_every']))) {
      $prefix = [string]$rc['jobs']['issues_to_prs']['branch_prefix']
      $human = @(@($snap.MergedSince) | Where-Object {
          -not (Test-QueueStartsWith ([string]$_.HeadRef) $prefix) -and ($null -eq $since -or (ConvertTo-ApTime $_.MergedAt) -gt $since)
        } | Sort-Object { ConvertTo-ApTime $_.MergedAt })
      if ($human.Count) {
        & $add (New-QueueItem $snap.Repo 0 'issue' @('audit_knowledge') $null (Get-QueueModel $rc @('audit_knowledge')) @() $false $human[0].MergedAt) $rc
      }
    }
  }

  if ($Phase -eq 'work') {
    $lanes = Select-ApRunnableStories -Config $Config -Snapshots $Snapshots -Now $Now
    foreach ($s in $lanes.Runnable) {
      $rc = Get-ApRepoConfig -Config $Config -Repo $s.Repo
      $item = New-QueueItem $s.Repo $s.Number 'story' @('implement_story') $s.StoryId $s.Model @() $false $s.CreatedAt $false $s.Number
      & $add $item $rc $(if ($s.Priority -ceq 'p0') { 'implement_story:p0' } else { 'implement_story' })
    }
  }

  $ordered = @($items | Sort-Object -Stable `
    @{ Expression = { $_.Stale }; Descending = $true },
    @{ Expression = { $rank[$_] } },
    @{ Expression = { ConvertTo-ApTime $_.CreatedAt } },
    @{ Expression = { [array]::IndexOf($repoOrder, ([string]$_.Repo).ToLowerInvariant()) } })
  $max = [int]$Config['run']['max_tasks']
  if ($ordered.Count -gt $max) { $ordered = $ordered[0..($max - 1)] }
  if ($ordered.Count) { , [object[]]$ordered }
}
