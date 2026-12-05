#Requires -Version 7.4
# `autopilot test [--repo <r>]`: files a tiny issue and watches the scheduled agent plan it, open a story PR and report done.
# Exit 0 when the agent reported done, 1 otherwise (no registry, bad config, failure or timeout).

# A seam for tests: the poll loop sleeps through this.
function Start-ApTestSleep([TimeSpan]$Duration) { Start-Sleep -Seconds ([int][math]::Ceiling($Duration.TotalSeconds)) }

function Get-ApTestIssueState($Repo, [int]$Number, [string]$AgentLogin) {
  $view = Invoke-GhJson -Arguments @('issue', 'view', "$Number", '--repo', $Repo, '--json', 'labels,comments')
  @{
    Labels   = [string[]]@(@($view.labels) | ForEach-Object { $_.name })
    Comments = @(@($view.comments) | ForEach-Object { ConvertTo-GhComment (Get-GhLogin $_.author) $_.body $_.createdAt 'comment' ([string]$_.url) $AgentLogin })
  }
}

# One cleanup action: never throws, reports a failure.
function Invoke-ApTestCleanupStep([string]$What, [string[]]$GhArguments) {
  try { Invoke-GhAction -Arguments $GhArguments; Write-Host "Cleaned up: $What." }
  catch { Write-Host (Protect-ApText "Could not clean up ${What}: $($_.Exception.Message)") }
}

function Invoke-ApTestCleanup([string]$Repo, [int]$Issue, [int[]]$Prs, [string[]]$Branches) {
  foreach ($n in $Prs) {
    Invoke-ApTestCleanupStep "PR #$n closed" @('pr', 'close', "$n", '--repo', $Repo)
  }
  Invoke-ApTestCleanupStep "issue #$Issue closed" @('issue', 'close', "$Issue", '--repo', $Repo)
  foreach ($b in $Branches) {
    Invoke-ApTestCleanupStep "branch $b deleted" @('api', '-X', 'DELETE', "repos/$Repo/git/refs/heads/$b")
  }
}

function Invoke-ApTest {
  [CmdletBinding()]
  [OutputType([int])]
  param([string]$Repo, [TimeSpan]$Timeout, [TimeSpan]$PollInterval = [TimeSpan]::FromSeconds(60))
  try {
    $config = Read-ApCommandConfig
    if (-not $Repo) { $Repo = [string]@(@($config['repos']) | ForEach-Object { [string]$_['name'] } | Where-Object { $_ })[0] }
    if (-not $Repo) { Write-Error 'autopilot test: no repo is configured.' -ErrorAction Continue; return 1 }
    $rc = Get-ApRepoConfig -Config $config -Repo $Repo
    $label = [string]$rc['jobs']['issues_to_prs']['label']
    $prefix = [string]$rc['jobs']['issues_to_prs']['branch_prefix']

    $reg = Invoke-GhJsonOr404 -Arguments @('api', "repos/$Repo/contents/$($rc['knowledge']['registry'])")
    if (-not ($reg.Found -and $reg.Value.content)) {
      Write-Host "$Repo has no feature registry yet: run ``autopilot map $Repo`` first."
      return 1
    }

    if (-not $PSBoundParameters.ContainsKey('Timeout')) {
      $gap = Get-ApNextRunGap -Schedule $config['schedule'] -Now ([DateTimeOffset]::UtcNow)
      $Timeout = [TimeSpan]::FromTicks(2 * $gap.Ticks) + (ConvertFrom-ApDuration ([string]$config['run']['task_timeout']))
    }

    $stamp = (Get-Date).ToString('yyyyMMdd-HHmm', [cultureinfo]::InvariantCulture)
    $title = "autopilot test $stamp"
    $body = "This issue was filed by ``autopilot test``. Please add one file, ``autopilot-test.md``, containing the text `"hello from autopilot`"."
    $made = Invoke-ApExternal -Name 'gh' -Arguments @('issue', 'create', '--repo', $Repo, '--title', $title, '--body', $body, '--label', $label) -Environment (Get-ApGitHardEnv)
    if ($made.ExitCode -ne 0 -or $made.StdOut -notmatch '/issues/(\d+)') {
      Write-Error (Protect-ApText "autopilot test: could not create the test issue: $($made.StdErr.Trim())") -ErrorAction Continue
      return 1
    }
    $n = [int]$Matches[1]
    $branch = "${prefix}issue-$n-s1"
    Write-Host "Filed $Repo#$n ($title). Waiting up to $([int]$Timeout.TotalMinutes) min for the agent."

    $agentLogin = [string](Invoke-GhJson -Arguments @('api', 'user')).login   # I1: only its marker comments are the agent's
    $seen = @{}; $prNumbers = [System.Collections.Generic.List[int]]::new(); $elapsed = [TimeSpan]::Zero   # deliberately the sum of poll intervals, not wall clock, so a mocked sleep is deterministic
    $outcome = $null; $plan = $null; $comments = @()
    while ($true) {
      $issue = Get-ApTestIssueState $Repo $n $agentLogin
      $comments = $issue.Comments
      $plan = Get-ApPlanFromComments -Comments $comments
      $prs = @(Invoke-GhJson -Arguments @('pr', 'list', '--repo', $Repo, '--head', $branch, '--state', 'all', '--json', 'number,state,headRefName'))
      foreach ($p in $prs) { if (-not $prNumbers.Contains([int]$p.number)) { $prNumbers.Add([int]$p.number) } }
      $done = @($comments | Where-Object { $_.IsAgentNote -and $_.NoteAttrs['result'] -eq 'done' }).Count -gt 0
      $states = [ordered]@{
        plan    = $plan.Found
        planned = ($issue.Labels -contains 'agent:planned')
        pr      = ($prs.Count -gt 0)
        done    = $done
      }
      $text = @{ plan = 'The agent posted a plan.'; planned = 'The issue is labelled agent:planned.'; pr = "A story PR is open on $branch."; done = 'The agent reported the story done.' }
      foreach ($k in $states.Keys) {
        if ($states[$k] -and -not $seen[$k]) { $seen[$k] = $true; Write-Host $text[$k] }
      }
      if ($done) { $outcome = 'done'; break }
      if (@($comments | Where-Object { $_.IsAgentNote -and $_.NoteAttrs['result'] -eq 'failed' }).Count -gt 0) { $outcome = 'failed-note'; break }
      foreach ($l in 'agent:failed', 'agent:needs-info') {
        if ($issue.Labels -contains $l -and -not $seen[$l]) { $seen[$l] = $true; Write-Host "The issue is labelled $l."; $outcome = $l }
      }
      if ($outcome) { break }
      if ($elapsed -ge $Timeout) { $outcome = 'timeout'; break }
      Start-ApTestSleep $PollInterval
      $elapsed += $PollInterval
    }

    $code = 0
    if ($outcome -eq 'done') {
      Write-Host 'Success: the agent planned the issue, opened a story PR and reported done.'
      $planComment = @($comments | Where-Object { [string]$_.Body -match '^\s*<!--\s*autopilot:plan\s*-->' } | Select-Object -Last 1)
      if ($planComment.Count) { Write-Host (Protect-ApText ([string]$planComment[0].Body)) }
    } else {
      $code = 1
      $why = if ($outcome -eq 'timeout') { "Timed out after $([int]$Timeout.TotalMinutes) min without a done note." } elseif ($outcome -eq 'failed-note') { 'The agent reported the story failed.' } else { "The agent stopped: the issue got $outcome." }
      Write-Host $why
      $note = @($comments | Where-Object { $_.IsAgentNote } | Select-Object -Last 1)
      if ($note.Count) { Write-Host 'Last handoff note:'; Write-Host (Protect-ApText ([string]$note[0].Body)) }
      else { Write-Host 'The agent left no handoff note.' }
    }

    $choice = Read-ApChoice -Options @('Clean up (close the PR and issue, delete the branch)', 'Leave them') -Prompt 'Clean up the test'
    if ($choice -like 'Clean up*') { Invoke-ApTestCleanup -Repo $Repo -Issue $n -Prs $prNumbers.ToArray() -Branches @($branch) }
    else { Write-Host "Left $Repo#$n and branch $branch in place." }
    return $code
  } catch {
    Write-Error (Protect-ApText "autopilot test: $($_.Exception.Message)") -ErrorAction Continue
    return 1
  }
}
