#Requires -Version 7.4
# Brief files: the full context a worker starts from. Pure rendering (no I/O): the same input gives the same bytes.
# The brief is the last thing in a worker's prompt, so section order never varies and absent sections are omitted.

function Get-BrfItemKind($Item) {
  if ($Item.Jobs -contains 'plan_issue') { 'plan' }
  elseif ($Item.Jobs -contains 'audit_knowledge') { 'audit' }
  elseif ($Item.Kind -eq 'story') { 'story' }
  else { 'pr' }
}

function Format-BrfComment($Comment) {
  $body = ([string]$Comment.Body).Trim()
  if (-not $body) { $body = '(no text)' }
  "### $($Comment.Author) ($($Comment.Kind)) at $($Comment.CreatedAt)`n`n$body"
}

function Format-BrfList([string[]]$Lines) { ($Lines | ForEach-Object { "- $_" }) -join "`n" }

# Card paths come from the registry; a feature the registry doesn't list still gets the conventional path.
function Get-BrfCardPath([string]$Id, $Registry, $RepoConfig) {
  $card = if ($Registry.Features.ContainsKey($Id)) { [string]$Registry.Features[$Id].Card } else { '' }
  if ($card) { $card } else { "$($RepoConfig['knowledge']['cards_dir'])/$Id.md" }
}

function ConvertTo-ApBrief {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Item,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Snapshot,
    [Parameter(Mandatory)][AllowEmptyString()][string]$CiLog,
    [Parameter(Mandatory)][string]$WorkspacePath,
    [System.Collections.IDictionary]$RepoConfig = (Get-ApDefaultConfig)
  )
  $kind = Get-BrfItemKind $Item
  $repo = [string]$Item.Repo
  $n = [int]$Item.Number
  $prefix = [string]$RepoConfig['jobs']['issues_to_prs']['branch_prefix']
  $isStoryItem = $kind -eq 'story'

  # The thing the item is about: a PR, an issue (plan and story items), or nothing (audit).
  $pr = if ($kind -eq 'pr') { @($Snapshot.PullRequests) | Where-Object { $_.Number -eq $n } | Select-Object -First 1 }
  $issue = if ($kind -in 'plan', 'story') { @($Snapshot.Issues) | Where-Object { $_.Number -eq $n } | Select-Object -First 1 }
  $storyId = [string]$Item.StoryId
  $linkedIssue = $null   # a story PR's issue
  if ($pr -and $storyId -and [string]$pr.Body -match '(?m)^Autopilot-Story:\s*#(\d+)/') {
    $linkedIssue = @($Snapshot.Issues) | Where-Object { $_.Number -eq [int]$Matches[1] } | Select-Object -First 1
  }
  $story = $null
  $storyIssue = if ($isStoryItem) { $issue } else { $linkedIssue }
  if ($storyIssue -and $storyId) {
    $story = @((Get-ApIssuePlan $storyIssue).Stories) | Where-Object { $_.Id -ceq $storyId } | Select-Object -First 1
  }
  $subject = if ($pr) { $pr } else { $issue }

  $sections = [System.Collections.Generic.List[string]]::new()

  # 1. Title
  $title = switch ($kind) {
    'audit' { 'Knowledge audit' }
    'story' { if ($story) { "$($story.Title)" } else { [string]$issue.Title } }
    default { [string]$subject.Title }
  }
  $heading = if ($isStoryItem) { "$repo#$n/${storyId}" } else { "$repo#$n" }
  $sections.Add("# ${heading}: $title")

  # 2. Jobs
  $sections.Add("## Jobs`n`n$(Format-BrfList ([string[]]@($Item.Jobs)))`n`nModel: $($Item.Model)")

  # 3. Story
  if ($isStoryItem -and $story) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("- priority: $($story.Priority)")
    $lines.Add("- size: $($story.Size)")
    if (@($story.Features).Count) { $lines.Add("- features: $(@($story.Features) -join ', ')") }
    $lines.Add('- touch:')
    foreach ($t in @($story.Touch)) { $lines.Add("  - $t") }
    if (@($story.DependsOn).Count) { $lines.Add("- depends_on: $(@($story.DependsOn) -join ', ')") }
    foreach ($f in @(@('root_cause', 'RootCause'), @('approach', 'Approach'), @('test', 'Test'), @('done_when', 'DoneWhen'))) {
      if ($story[$f[1]]) { $lines.Add("- $($f[0]): $($story[$f[1]])") }
    }
    $sections.Add("## Story`n`n$($lines -join "`n")")
  }

  # 4. Plan errors
  if ($kind -eq 'plan' -and @($Item.PlanErrors).Count) {
    $sections.Add("## Plan errors`n`n$(Format-BrfList ([string[]]@($Item.PlanErrors | ForEach-Object { "$($_.Path): $($_.Message)" })))")
  }

  # 5. Description
  if ($subject -and ([string]$subject.Body).Trim()) { $sections.Add("## Description`n`n$(([string]$subject.Body).Trim())") }

  # 6. Linked issue (story PRs)
  if ($linkedIssue) {
    $plan = Get-ApIssuePlan $linkedIssue
    $sections.Add("## Linked issue`n`n$repo#$($linkedIssue.Number): $($linkedIssue.Title)`n" +
      "https://github.com/$repo/issues/$($linkedIssue.Number)`n`n" +
      "Plan comment: $(if ($plan.Url) { $plan.Url } else { "the newest comment on that issue that starts with <!-- autopilot:plan -->" }) (by $($plan.CommentAuthor) at $($plan.CreatedAt)).")
  }

  # 7. Conversation: everything said on the item except agent notes, which have their own section. A story brief already
  # carries its story from the plan, so the plan comment (which holds every sibling story too) is left out of it.
  $byTime = { ConvertTo-ApTime $_.CreatedAt }
  $talk = @(@($subject.Comments) | Where-Object { -not $_.IsAgentNote -and -not ($isStoryItem -and -not $_.Untrusted -and [string]$_.Body -match '^\s*<!--\s*autopilot:plan\s*-->') } | Sort-Object -Stable $byTime)
  if ($talk.Count) { $sections.Add("## Conversation`n`n$(($talk | ForEach-Object { Format-BrfComment $_ }) -join "`n`n")") }

  # 8. Earlier agent notes
  $notes = if ($isStoryItem) { @(Get-ApIssueStoryNotes $issue $Snapshot $storyId) }
  else {
    $own = @(@($subject.Comments) | Where-Object { $_.IsAgentNote })
    $more = if ($linkedIssue) { @(Get-ApIssueStoryNotes $linkedIssue $Snapshot $storyId | Where-Object { $own -notcontains $_ }) } else { @() }
    @($own) + @($more)
  }
  $notes = @($notes | Sort-Object -Stable $byTime)
  if ($notes.Count) { $sections.Add("## Earlier agent notes`n`n$(($notes | ForEach-Object { Format-BrfComment $_ }) -join "`n`n")") }

  # 9. Changed files
  if ($pr -and @($pr.Files).Count) {
    $sections.Add("## Changed files`n`n$(Format-BrfList ([string[]]@($pr.Files | ForEach-Object { "$($_.Path) (+$($_.Additions) -$($_.Deletions))" })))")
  }

  # 10. Failing CI
  if ($Item.Jobs -contains 'fix_ci') {
    $failing = @(@($pr.Checks) | Where-Object { $_.Conclusion -in 'FAILURE', 'ERROR', 'TIMED_OUT', 'CANCELLED' } | ForEach-Object { $_.Name })
    $text = "## Failing CI`n"
    if ($failing.Count) { $text += "`nFailing checks: $($failing -join ', ')`n" }
    $log = ([string]$CiLog).TrimEnd()
    $logLines = if ($log) { @($log -split '\r?\n') } else { @() }
    if ($logLines.Count) {
      $fence = '````'
      $text += "`nLast $([Math]::Min(200, $logLines.Count)) lines of the failed log:`n`n${fence}text`n$((@($logLines | Select-Object -Last 200)) -join "`n")`n$fence"
    } else {
      $text += "`nNo log excerpt is available.$(if ($Item['CiLogNote']) { " $($Item['CiLogNote'])" })"
    }
    $sections.Add($text.TrimEnd())
  }

  # 11. Workspace
  $ws = "## Workspace`n`nWorktree: $WorkspacePath"
  $sb = $RepoConfig['sandbox']
  if ([string]$sb['image'] -ceq 'none') {
    $ws += "`n`nNo sandbox: don't run code locally, rely on CI."
  } else {
    $runs = @(foreach ($step in 'setup', 'test', 'build') {
        if ([string]$sb[$step]) { "autopilot sandbox run --item $($Item.RunId)/$($Item.Index) -- $step" }
      })
    $ws += if ($runs.Count) { "`n`nRun code only through the sandbox:`n`n$(Format-BrfList $runs)" }
    else { "`n`nNo sandbox commands are configured for this repo: don't run code locally, rely on CI." }
  }
  $sections.Add($ws)

  # 12. Knowledge: paths, not contents.
  $registry = Read-ApRegistry -Text $Snapshot.RegistryText
  $paths = [System.Collections.Generic.List[string]]::new()
  foreach ($doc in 'CLAUDE.md', 'README.md') { if (@($Snapshot.RepoFiles) -ccontains $doc) { $paths.Add($doc) } }
  $registryPath = [string]$RepoConfig['knowledge']['registry']
  $extra = ''
  switch ($kind) {
    'plan' { if ($null -ne $Snapshot.RegistryText) { $paths.Add($registryPath) } }
    'audit' {
      if ($null -ne $Snapshot.RegistryText) { $paths.Add($registryPath) }
      foreach ($id in @($registry.Features.Keys | Sort-Object)) { $paths.Add((Get-BrfCardPath $id $registry $RepoConfig)) }
      $human = @(@($Snapshot.MergedSince) | Where-Object { -not ($prefix -and ([string]$_.HeadRef).StartsWith($prefix, [StringComparison]::Ordinal)) } |
          Sort-Object -Stable { ConvertTo-ApTime $_.MergedAt })
      if ($human.Count) {
        $extra = "`n`nPRs merged since the last audit that the agent did not make:`n`n$(Format-BrfList ([string[]]@($human | ForEach-Object { "#$($_.Number) merged at $($_.MergedAt) ($($_.HeadRef))" })))"
      }
    }
    default {
      if ($story) { foreach ($id in @($story.Features)) { $paths.Add((Get-BrfCardPath $id $registry $RepoConfig)) } }
    }
  }
  if ($paths.Count -or $extra) {
    $sections.Add("## Knowledge`n`nPaths are relative to the worktree. Read only what you need.`n`n$(Format-BrfList ([string[]]$paths))$extra")
  }

  Protect-ApText (($sections -join "`n`n") + "`n")
}
