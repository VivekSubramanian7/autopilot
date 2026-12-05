#Requires -Version 7.4
# `autopilot post`: the only door for GitHub writes (Task 12 rulings 2 and 3). Agents write a body with their Write tool to the
# bodies folder, <workspace>/.autopilot-bodies/, and name it here. autopilot runs outside the agent-shell sandbox, checks the
# file and the body, and sends it to gh on stdin with a fixed argument list and a clean environment.
#   autopilot post --repo <owner/repo> --kind <kind> [--target <n>] --file <name> [--base --head --title --draft] [--comment-id <id>] [--item <run-id>/<index>]
# I1: a plan comment (<!-- autopilot:plan) may be posted only as an issue-comment, by a plan item (--item, its jobs include
# plan_issue) on its own issue; autopilot first removes plan-ok from the issue, so the owner approves the new plan again.
# M2: pr-create needs --item too: --head must be that item's own branch (a story's branch, or an audit's
# <prefix>knowledge-<yyyyMMdd>) and --base the default branch recorded in the queue.
# Exit 0 posted (the URL or id on stdout), 1 usage or validation error, 2 gh failed.

$script:PostKinds = @('issue-comment', 'pr-comment', 'pr-create', 'review', 'review-reply', 'summary-update')
$script:PostReviewKeys = @('body', 'event', 'comments', 'commit_id')
$script:PostReviewCommentKeys = @('path', 'line', 'side', 'start_line', 'start_side', 'body')
$script:PostSummaryMarker = '<!-- autopilot:summary -->'

function Test-PostMarked([object]$Body) { $Body -is [string] -and $Body -match '^\s*<!-- autopilot:' }
function Test-PostPlanMarker([string]$Body) { $Body -match '^\s*<!--\s*autopilot:plan\b' }

# The queue item named by --item (<run-id>/<index>), or an ApHostCmdError.
function Get-PostItem([string]$Item) {
  if ($Item -cnotmatch '^(?<run>[^/]+)/(?<index>\d+)$') { throw (New-HcError "--item must be <run-id>/<index>, got '$Item'.") }
  try { Get-WtQueueItem -RunId $Matches['run'] -Index ([int]$Matches['index']) }
  catch { throw (New-HcError $_.Exception.Message) }
}

# pr-create may open a pull request only from the item's own branch into its repo's default branch.
function Assert-PostPrItem($Config, [string]$Repo, [string]$Item, [string]$Base, [string]$Head) {
  if (-not $Item) { throw (New-HcError 'pr-create needs --item <run-id>/<index> of the item that made the branch.') }
  $q = Get-PostItem $Item
  if ([string]$q['repo'] -cne $Repo) { throw (New-HcError "Item $Item belongs to $($q['repo']), not $Repo.") }
  $jobs = @($q['jobs'])
  if ($jobs -contains 'implement_story') {
    $want = [string]$q['branch']
    if (-not $want -or $Head -cne $want) { throw (New-HcError "Item $Item may open a pull request only from its branch '$want', not '$Head'.") }
  } elseif ($jobs -contains 'audit_knowledge') {
    $prefix = [string](Get-ApRepoConfig -Config $Config -Repo $Repo)['jobs']['issues_to_prs']['branch_prefix']
    if ($Head -cnotmatch ('^' + [regex]::Escape($prefix) + 'knowledge-\d{8}$')) { throw (New-HcError "A knowledge audit opens a pull request only from ${prefix}knowledge-<yyyyMMdd>, not '$Head'.") }
  } else {
    throw (New-HcError "Item $Item ($($jobs -join ', ')) opens no pull request; only implement_story and audit_knowledge do.")
  }
  $default = [string]$q['defaultBranch']
  if (-not $default -or $Base -cne $default) { throw (New-HcError "A pull request from item $Item must target the default branch '$default', not '$Base'.") }
}

# Checks a review payload and returns @{ Payload; Redacted }, rebuilt from the allowed keys only.
function ConvertTo-PostReview([string]$Text) {
  $r = try { ConvertFrom-Json -InputObject $Text -AsHashtable -Depth 20 } catch { throw (New-HcError "The review file is not valid JSON: $($_.Exception.Message)") }
  if ($r -isnot [System.Collections.IDictionary]) { throw (New-HcError 'The review file must hold one JSON object.') }
  $extra = @($r.Keys | Where-Object { $_ -cnotin $script:PostReviewKeys })
  if ($extra.Count) { throw (New-HcError "The review has keys autopilot does not send: $($extra -join ', '). Allowed: $($script:PostReviewKeys -join ', ').") }
  if ($r['event'] -cne 'COMMENT') { throw (New-HcError "A review's event must be COMMENT, got '$($r['event'])'. autopilot never approves or requests changes.") }
  if (-not (Test-PostMarked $r['body'])) { throw (New-HcError 'The review body must start with <!-- autopilot:.') }
  $redacted = $false
  $comments = @()
  if ($r.Contains('comments')) {
    if ($null -ne $r['comments'] -and $r['comments'] -isnot [System.Collections.IList]) { throw (New-HcError 'The review comments must be a list.') }
    $i = 0
    $comments = @(foreach ($c in @($r['comments'] | Where-Object { $null -ne $_ })) {
        if ($c -isnot [System.Collections.IDictionary]) { throw (New-HcError "Review comment $i must be a JSON object.") }
        $bad = @($c.Keys | Where-Object { $_ -cnotin $script:PostReviewCommentKeys })
        if ($bad.Count) { throw (New-HcError "Review comment $i has keys autopilot does not send: $($bad -join ', '). Allowed: $($script:PostReviewCommentKeys -join ', ').") }
        if (-not (Test-PostMarked $c['body'])) { throw (New-HcError "Review comment $i's body must start with <!-- autopilot:.") }
        $clean = Protect-ApText $c['body']
        if ($clean -cne $c['body']) { $redacted = $true }
        $c['body'] = $clean
        $c
        $i++
      })
  }
  $body = Protect-ApText $r['body']
  if ($body -cne $r['body']) { $redacted = $true }
  $out = [ordered]@{ event = 'COMMENT'; body = $body; comments = $comments }
  if ($r.Contains('commit_id')) { $out['commit_id'] = [string]$r['commit_id'] }
  @{ Payload = $out; Redacted = $redacted }
}

# summary-update may only change autopilot's own summary comment on the named log issue.
function Assert-PostSummaryComment([string]$Repo, [long]$Target, [string]$CommentId) {
  $r = Invoke-HcGhChecked @('api', "repos/$Repo/issues/comments/$CommentId")
  $c = try { [string]$r.StdOut | ConvertFrom-Json } catch { $null }
  if (-not $c -or -not ([string]$c.body).StartsWith($script:PostSummaryMarker, [StringComparison]::Ordinal)) {
    throw (New-HcError "Comment $CommentId is not an autopilot summary comment; summary-update edits only those.")
  }
  if (-not ([string]$c.issue_url).EndsWith("/issues/$Target", [StringComparison]::Ordinal)) {
    throw (New-HcError "Comment $CommentId is not on issue #$Target.")
  }
}

function Invoke-ApPostCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][string]$Kind,
    [string]$Target,
    [Parameter(Mandatory)][string]$File,
    [string]$Base,
    [string]$Head,
    [string]$Title,
    [switch]$Draft,
    [string]$CommentId,
    [string]$Item
  )
  Invoke-HcCommand 'post' {
    if ($Kind -cnotin $script:PostKinds) { throw (New-HcError "--kind must be one of $($script:PostKinds -join ', '), got '$Kind'.") }
    $n = 0
    if ($Kind -eq 'pr-create') {
      if ($Target) { throw (New-HcError 'pr-create takes no --target.') }
      foreach ($need in @(@('base', $Base), @('head', $Head), @('title', $Title))) { if (-not $need[1]) { throw (New-HcError "pr-create needs --$($need[0]).") } }
      if ($Head -cnotmatch '^[A-Za-z0-9._/-]+$' -or $Base -cnotmatch '^[A-Za-z0-9._/-]+$') { throw (New-HcError '--base and --head must be branch names.') }
    } else {
      $n = Assert-HcNumber $Target '--target'
      if ($Base -or $Head -or $Title -or $Draft) { throw (New-HcError '--base, --head, --title and --draft are only for pr-create.') }
    }
    $needsId = $Kind -in 'review-reply', 'summary-update'
    if ($needsId) { $null = Assert-HcNumber $CommentId '--comment-id' }
    elseif ($CommentId) { throw (New-HcError '--comment-id is only for review-reply and summary-update.') }

    $config = Read-ApCommandConfig
    $null = Get-HcRepoConfig $config $Repo
    if ($Kind -eq 'pr-create') { Assert-PostPrItem $config $Repo $Item $Base $Head }
    $path = Resolve-HcBodyPath $config $File
    $text = Read-HcSafeFile $path "Body file '$File'"

    $redacted = $false
    if ($Kind -eq 'review') {
      $review = ConvertTo-PostReview $text
      $redacted = $review.Redacted
      $stdin = ConvertTo-Json -InputObject $review.Payload -Depth 10 -Compress
    } else {
      if (-not (Test-PostMarked $text)) { throw (New-HcError "The body in '$File' must start with an <!-- autopilot: marker.") }
      $body = Protect-ApText $text
      $redacted = $body -cne $text
      $stdin = if ($needsId) { ConvertTo-Json -InputObject @{ body = $body } -Compress } else { $body }
    }
    $isPlan = $Kind -ne 'review' -and (Test-PostPlanMarker $text)
    if ($isPlan) {
      if ($Kind -ne 'issue-comment') { throw (New-HcError 'A plan comment (<!-- autopilot:plan) is posted only as an issue-comment.') }
      if (-not $Item) { throw (New-HcError 'Posting a plan comment needs --item <run-id>/<index> of the plan item.') }
      $q = Get-PostItem $Item
      if (@($q['jobs']) -notcontains 'plan_issue') { throw (New-HcError "Item $Item does not plan; only a plan item may post a plan comment.") }
      if ([string]$q['repo'] -cne $Repo -or [int]$q['number'] -ne $n) { throw (New-HcError "Item $Item plans $($q['repo'])#$($q['number']), not $Repo#$n.") }
    }
    $cleanTitle = Protect-ApText $Title
    if ($cleanTitle -cne $Title) { $redacted = $true }
    if ($Kind -eq 'summary-update') { Assert-PostSummaryComment $Repo $n $CommentId }
    if ($redacted) { Write-Error -Message "autopilot post: warning: text that looked like a secret was redacted from '$File' before posting." -ErrorAction Continue }

    # A new plan withdraws the owner's approval first; if that fails, nothing is posted.
    if ($isPlan) { [void](Invoke-HcGhChecked @('issue', 'edit', "$n", '--repo', $Repo, '--remove-label', 'plan-ok')) }
    $gh = switch ($Kind) {
      'issue-comment' { @('issue', 'comment', "$n", '--repo', $Repo, '--body-file', '-') }
      'pr-comment' { @('pr', 'comment', "$n", '--repo', $Repo, '--body-file', '-') }
      'pr-create' { @('pr', 'create', '--repo', $Repo, '--base', $Base, '--head', $Head, "--title=$cleanTitle", '--body-file', '-') + @(if ($Draft) { '--draft' }) }
      'review' { @('api', '--method', 'POST', "repos/$Repo/pulls/$n/reviews", '--input', '-') }
      'review-reply' { @('api', '--method', 'POST', "repos/$Repo/pulls/$n/comments/$CommentId/replies", '--input', '-') }
      'summary-update' { @('api', '--method', 'PATCH', "repos/$Repo/issues/comments/$CommentId", '--input', '-') }
    }
    $r = Invoke-HcGhChecked ([string[]]$gh) $stdin
    $out = ([string]$r.StdOut).Trim()
    if ($gh[0] -eq 'api') {
      $j = try { $out | ConvertFrom-Json } catch { $null }
      if ($j -and $j.html_url) { $out = [string]$j.html_url } elseif ($j -and $j.id) { $out = [string]$j.id }
    }
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    Write-Host $out
    0
  }
}
