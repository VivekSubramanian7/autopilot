#Requires -Version 7.4
# `autopilot post`: the only door for GitHub writes (Task 12, controller ruling C). Agents write a body with their Write tool
# to the bodies folder, <workspace>/.autopilot-bodies/, and name it here. autopilot runs outside the agent-shell sandbox
# (excluded command `autopilot *`), checks the file and the body, and sends it to gh on stdin.
#   autopilot post --repo <owner/repo> --kind <kind> [--target <n>] --file <name> [--base --head --title --draft] [--comment-id <id>]
# Exit 0 posted (the URL or id on stdout), 1 usage or validation error, 2 gh failed.

$script:PostKinds = @('issue-comment', 'pr-comment', 'pr-create', 'review', 'review-reply', 'summary-update')
$script:PostMaxBytes = 1MB
$script:PostReviewKeys = @('body', 'event', 'comments', 'commit_id')
$script:PostReviewCommentKeys = @('path', 'line', 'side', 'start_line', 'start_side', 'body')

function Test-PostMarked([object]$Body) { $Body -is [string] -and $Body -match '^\s*<!-- autopilot:' }

# Throws ApPostError for anything the caller got wrong; the message is the stderr line.
function New-PostError([string]$Message) { New-ApError -Id 'ApPostError' -Message $Message }

# The body file, checked: a bare name, inside the real bodies folder (itself not a link), a regular file with one link, <= 1 MB.
function Get-PostBodyFile([string]$BodiesDir, [string]$Name) {
  if ($Name -cnotmatch '^[A-Za-z0-9._-]{1,80}$' -or $Name.Contains('..') -or $Name -eq '.') {
    throw (New-PostError "--file must be a bare file name in the bodies folder (letters, digits, '.', '_', '-'; at most 80), got '$Name'.")
  }
  $dir = Get-Item -LiteralPath $BodiesDir -Force -ErrorAction SilentlyContinue
  if (-not $dir -or -not $dir.PSIsContainer -or $dir.LinkTarget) { throw (New-PostError "The bodies folder $BodiesDir is missing or is not a plain folder.") }
  $realDir = (Resolve-ApPathManual $BodiesDir).TrimEnd('/', '\')
  $path = Join-Path $realDir $Name
  $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
  if (-not $item) { throw (New-PostError "Body file '$Name' does not exist in $realDir.") }
  # UnixStat is lstat: S_IFMT 0x8000 is a regular file. It is $null on Windows, where links show as LinkTarget.
  $stat = $item.UnixStat
  if ($item.PSIsContainer -or $item.LinkTarget -or ($null -ne $stat -and (($stat.Mode -band 0xF000) -ne 0x8000 -or $stat.HardlinkCount -ne 1))) {
    throw (New-PostError "Body file '$Name' must be a regular file (not a link, hard link, folder, FIFO or device).")
  }
  if ((Split-Path -Parent $item.FullName).TrimEnd('/', '\') -cne $realDir) { throw (New-PostError "Body file '$Name' is not inside $realDir.") }
  if ($item.Length -gt $script:PostMaxBytes) { throw (New-PostError "Body file '$Name' is larger than 1 MB.") }
  $item.FullName
}

# Checks a review payload and returns it rebuilt from the allowed keys only.
function ConvertTo-PostReview([string]$Text) {
  $r = try { ConvertFrom-Json -InputObject $Text -AsHashtable -Depth 20 } catch { throw (New-PostError "The review file is not valid JSON: $($_.Exception.Message)") }
  if ($r -isnot [System.Collections.IDictionary]) { throw (New-PostError 'The review file must hold one JSON object.') }
  $extra = @($r.Keys | Where-Object { $_ -cnotin $script:PostReviewKeys })
  if ($extra.Count) { throw (New-PostError "The review has keys autopilot does not send: $($extra -join ', '). Allowed: $($script:PostReviewKeys -join ', ').") }
  if ($r['event'] -cne 'COMMENT') { throw (New-PostError "A review's event must be COMMENT, got '$($r['event'])'. autopilot never approves or requests changes.") }
  if (-not (Test-PostMarked $r['body'])) { throw (New-PostError 'The review body must start with <!-- autopilot:.') }
  $comments = @()
  if ($r.Contains('comments')) {
    if ($null -ne $r['comments'] -and $r['comments'] -isnot [System.Collections.IList]) { throw (New-PostError 'The review comments must be a list.') }
    $i = 0
    $comments = @(foreach ($c in @($r['comments'] | Where-Object { $null -ne $_ })) {
        if ($c -isnot [System.Collections.IDictionary]) { throw (New-PostError "Review comment $i must be a JSON object.") }
        $bad = @($c.Keys | Where-Object { $_ -cnotin $script:PostReviewCommentKeys })
        if ($bad.Count) { throw (New-PostError "Review comment $i has keys autopilot does not send: $($bad -join ', '). Allowed: $($script:PostReviewCommentKeys -join ', ').") }
        if (-not (Test-PostMarked $c['body'])) { throw (New-PostError "Review comment $i's body must start with <!-- autopilot:.") }
        $c['body'] = Protect-ApText $c['body']
        $c
        $i++
      })
  }
  $out = [ordered]@{ event = 'COMMENT'; body = (Protect-ApText $r['body']); comments = $comments }
  if ($r.Contains('commit_id')) { $out['commit_id'] = [string]$r['commit_id'] }
  $out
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
    [string]$CommentId
  )
  try {
    if ($Kind -cnotin $script:PostKinds) { throw (New-PostError "--kind must be one of $($script:PostKinds -join ', '), got '$Kind'.") }
    if ($Kind -eq 'pr-create') {
      if ($Target) { throw (New-PostError 'pr-create takes no --target.') }
      foreach ($need in @(@('base', $Base), @('head', $Head), @('title', $Title))) { if (-not $need[1]) { throw (New-PostError "pr-create needs --$($need[0]).") } }
      if ($Head -cnotmatch '^[A-Za-z0-9._/-]+$' -or $Base -cnotmatch '^[A-Za-z0-9._/-]+$') { throw (New-PostError '--base and --head must be branch names.') }
    } else {
      if ($Target -cnotmatch '^[1-9][0-9]{0,9}$') { throw (New-PostError "--target must be an issue or PR number, got '$Target'.") }
      if ($Base -or $Head -or $Title -or $Draft) { throw (New-PostError '--base, --head, --title and --draft are only for pr-create.') }
    }
    $needsId = $Kind -in 'review-reply', 'summary-update'
    if ($needsId -and $CommentId -cnotmatch '^[1-9][0-9]{0,19}$') { throw (New-PostError "$Kind needs --comment-id <number>.") }
    if (-not $needsId -and $CommentId) { throw (New-PostError "--comment-id is only for review-reply and summary-update.") }

    $config = Read-ApCommandConfig
    $null = Get-ApRepoConfig -Config $config -Repo $Repo   # only configured repos
    $path = Get-PostBodyFile (Get-ApBodiesDir -Config $config) $File
    $text = [IO.File]::ReadAllText($path)

    if ($Kind -eq 'review') {
      $payload = ConvertTo-PostReview $text
      $input_ = ConvertTo-Json -InputObject $payload -Depth 10 -Compress
    } else {
      if (-not (Test-PostMarked $text)) { throw (New-PostError "The body in '$File' must start with an <!-- autopilot: marker.") }
      $body = Protect-ApText $text
      $input_ = if ($Kind -in 'review-reply', 'summary-update') { ConvertTo-Json -InputObject @{ body = $body } -Compress } else { $body }
    }
  } catch {
    Write-Error -Message (Protect-ApText "autopilot post: $($_.Exception.Message)") -ErrorAction Continue
    return 1
  }
  if ($text -cne (Protect-ApText $text)) { Write-Error -Message "autopilot post: warning: text that looked like a secret was redacted from '$File' before posting." -ErrorAction Continue }

  $gh = switch ($Kind) {
    'issue-comment' { @('issue', 'comment', $Target, '--repo', $Repo, '--body-file', '-') }
    'pr-comment' { @('pr', 'comment', $Target, '--repo', $Repo, '--body-file', '-') }
    'pr-create' { @('pr', 'create', '--repo', $Repo, '--base', $Base, '--head', $Head, '--title', $Title, '--body-file', '-') + @(if ($Draft) { '--draft' }) }
    'review' { @('api', '--method', 'POST', "repos/$Repo/pulls/$Target/reviews", '--input', '-') }
    'review-reply' { @('api', '--method', 'POST', "repos/$Repo/pulls/$Target/comments/$CommentId/replies", '--input', '-') }
    'summary-update' { @('api', '--method', 'PATCH', "repos/$Repo/issues/comments/$CommentId", '--input', '-') }
  }
  try {
    $r = Invoke-ApExternal -Name 'gh' -Arguments ([string[]]$gh) -InputText $input_
  } catch {
    Write-Error -Message (Protect-ApText "autopilot post: gh could not start: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  if ($r.ExitCode -ne 0) {
    Write-Error -Message (Protect-ApText "autopilot post: gh $($gh[0]) $($gh[1]) exited $($r.ExitCode): $(([string]$r.StdErr).Trim())") -ErrorAction Continue
    return 2
  }
  $out = ([string]$r.StdOut).Trim()
  if ($gh[0] -eq 'api') {
    $j = try { $out | ConvertFrom-Json } catch { $null }
    if ($j -and $j.html_url) { $out = [string]$j.html_url } elseif ($j -and $j.id) { $out = [string]$j.id }
  }
  Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
  Write-Host $out
  0
}
