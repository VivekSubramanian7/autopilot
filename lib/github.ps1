#Requires -Version 7.4
# GitHub snapshot gatherer: every read goes through Invoke-ApExternalJson (gh), so a gh failure throws ApExternalError.
# gh starts git itself, so its calls carry host git's hardening (Get-ApGitHardEnv) and run in the safe folder (exec.ps1). The
# owner's own environment is kept (gh may authenticate from it).

function Invoke-GhJson {
  param([Parameter(Mandatory)][string[]]$Arguments)
  Invoke-ApExternalJson -Name 'gh' -Arguments $Arguments -Environment (Get-ApGitHardEnv)
}

# Runs a gh call that changes something (comment, label, close). Any failure throws ApExternalError.
function Invoke-GhAction {
  param([Parameter(Mandatory)][string[]]$Arguments)
  $r = Invoke-ApExternal -Name 'gh' -Arguments $Arguments -Environment (Get-ApGitHardEnv)
  if ($r.ExitCode -ne 0) {
    throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "gh $($Arguments -join ' ') exited $($r.ExitCode): $($r.StdErr.Trim())"))
  }
}

# Runs a gh call that may legitimately 404. Returns @{ Found; Value }; any other failure is rethrown.
function Invoke-GhJsonOr404 {
  param([Parameter(Mandatory)][string[]]$Arguments)
  try { @{ Found = $true; Value = (Invoke-GhJson -Arguments $Arguments) } }
  catch {
    if ($_.FullyQualifiedErrorId -eq 'ApExternalError' -and $_.Exception.Message -match 'HTTP 404|Not Found') { return @{ Found = $false; Value = $null } }
    throw
  }
}

# Flattens nested arrays (the pages from `gh api --paginate --slurp`) into one list.
function Expand-GhPage($Pages) {
  foreach ($p in @($Pages)) {
    if ($p -is [System.Collections.IList]) { Expand-GhPage $p } elseif ($null -ne $p) { $p }
  }
}

function Get-GhLogin($Person) { if ($Person -and $Person.login) { [string]$Person.login } else { '' } }

function ConvertTo-GhNoteAttr([string]$Body) {
  $attrs = @{}
  if ($Body -match '^\s*<!--\s*autopilot:note\b([^>]*?)-->') {
    foreach ($m in [regex]::Matches($Matches[1], '([A-Za-z_][\w-]*)=(\S+)')) { $attrs[$m.Groups[1].Value] = $m.Groups[2].Value }
  }
  $attrs
}

# I1: a marker comment is the agent's only when its author is the authenticated gh login (GitHub logins are case-insensitive).
# A marked comment from anyone else is Untrusted: no note, review, summary or plan, and it counts as a human comment.
function ConvertTo-GhComment {
  param($Author, [string]$Body, $CreatedAt, [ValidateSet('comment', 'review', 'inline')][string]$Kind, [string]$Url = '', [string]$AgentLogin = '')
  $Body = [string]$Body
  $marked = $Body -match '^\s*<!--\s*autopilot:'
  $trusted = -not $marked -or ([string]$AgentLogin -and [string]$Author -ieq $AgentLogin)
  @{
    Author        = $Author
    Body          = $Body
    CreatedAt     = [string]$CreatedAt
    Url           = $Url
    Kind          = $Kind
    Untrusted     = [bool](-not $trusted)
    IsAgentNote   = [bool]($trusted -and $Body -match '^\s*<!--\s*autopilot:note\b')
    NoteAttrs     = $(if ($trusted) { ConvertTo-GhNoteAttr $Body } else { @{} })
    IsAgentReview = [bool]($trusted -and $Kind -eq 'review' -and $Body -match '^\s*<!--\s*autopilot:review\s*-->')
    IsSummary     = [bool]($trusted -and $Body -match '^\s*<!--\s*autopilot:summary\s*-->')
  }
}

# I1: when the plan-ok label was last added to an issue (the newest `labeled` event for it), or $null.
function Get-GhPlanOkAt([string]$Repo, [int]$Number) {
  $events = @(Expand-GhPage (Invoke-GhJson -Arguments @('api', '--paginate', '--slurp', "repos/$Repo/issues/$Number/events")))
  $at = @($events | Where-Object { [string]$_.event -ceq 'labeled' -and $_.label -and [string]$_.label.name -ceq 'plan-ok' } | ForEach-Object { [string]$_.created_at } |
      Sort-Object { ConvertTo-ApTime $_ }) | Select-Object -Last 1
  if ($at) { $at } else { $null }
}

function ConvertTo-GhCheck($Item) {
  if ($Item.PSObject.Properties['context']) {
    return @{ Name = [string]$Item.context; Conclusion = ([string]$Item.state).ToUpperInvariant(); DetailsUrl = [string]$Item.targetUrl }
  }
  $c = if ($Item.conclusion) { ([string]$Item.conclusion).ToUpperInvariant() } else { 'PENDING' }
  @{ Name = [string]$Item.name; Conclusion = $c; DetailsUrl = [string]$Item.detailsUrl }
}

function Get-GhPullRequest {
  param([string]$Repo, [int]$Number, [string]$AgentLogin = '')
  $fields = 'number,title,body,author,baseRefName,headRefName,isDraft,isCrossRepository,headRepositoryOwner,labels,createdAt,updatedAt,statusCheckRollup,commits,comments,reviews,files,closingIssuesReferences'
  $pr = Invoke-GhJson -Arguments @('pr', 'view', "$Number", '--repo', $Repo, '--json', $fields)
  $author = Get-GhLogin $pr.author
  $inline = Invoke-GhJson -Arguments @('api', '--paginate', '--slurp', "repos/$Repo/pulls/$Number/comments")
  # Same-repo PRs use the strict call (any failure throws). A fork's compare may 404 (deleted fork), which is a lasting
  # state, so it gives BehindBy 0; a fork with no head owner skips the compare.
  $behind = 0
  if (-not $pr.isCrossRepository) {
    $cmp = Invoke-GhJson -Arguments @('api', "repos/$Repo/compare/$($pr.baseRefName)...$($pr.headRefName)")
    if ($cmp) { $behind = [int]$cmp.behind_by }
  } else {
    $owner = Get-GhLogin $pr.headRepositoryOwner
    if ($owner) {
      $cmp = Invoke-GhJsonOr404 -Arguments @('api', "repos/$Repo/compare/$($pr.baseRefName)...${owner}:$($pr.headRefName)")
      if ($cmp.Found -and $cmp.Value) { $behind = [int]$cmp.Value.behind_by }
    }
  }

  $comments = [System.Collections.Generic.List[object]]::new()
  foreach ($c in @($pr.comments)) { $comments.Add((ConvertTo-GhComment (Get-GhLogin $c.author) $c.body $c.createdAt 'comment' ([string]$c.url) $AgentLogin)) }
  foreach ($r in @($pr.reviews)) { $comments.Add((ConvertTo-GhComment (Get-GhLogin $r.author) $r.body $r.submittedAt 'review' ([string]$r.url) $AgentLogin)) }
  foreach ($c in @(Expand-GhPage $inline)) { $comments.Add((ConvertTo-GhComment (Get-GhLogin $c.user) $c.body $c.created_at 'inline' ([string]$c.html_url) $AgentLogin)) }

  @{
    Number            = [int]$pr.number
    Title             = [string]$pr.title
    Body              = [string]$pr.body
    Author            = $author
    BaseRef           = [string]$pr.baseRefName
    HeadRef           = [string]$pr.headRefName
    IsDraft           = [bool]$pr.isDraft
    IsCrossRepository = [bool]$pr.isCrossRepository
    Labels            = [string[]]@(@($pr.labels) | ForEach-Object { $_.name })
    CreatedAt         = [string]$pr.createdAt
    UpdatedAt         = [string]$pr.updatedAt
    BehindBy          = $behind
    Checks            = @(@($pr.statusCheckRollup) | Where-Object { $_ } | ForEach-Object { ConvertTo-GhCheck $_ })
    Commits           = @(@($pr.commits) | ForEach-Object {
        @{ Oid = [string]$_.oid; Date = [string]$_.committedDate
           IsAgent = [bool](("$($_.messageHeadline)`n$($_.messageBody)") -match '(?m)^Autopilot-Run:') } })
    Comments          = @($comments)
    Files             = @(@($pr.files) | ForEach-Object { @{ Path = [string]$_.path; Additions = [int]$_.additions; Deletions = [int]$_.deletions } })
    LinkedIssues      = [int[]]@(@($pr.closingIssuesReferences) | ForEach-Object { $_.number })
  }
}

# Story PRs of an issue, any state. Only PRs that pass the story trust rule (Get-ApPrStory: same repo, head ref exactly the
# story's branch) count: a fork author can edit an old fork PR's body, and sweep closes issues from merged story PRs.
function Get-GhStoryPr {
  param([string]$Repo, [int]$Issue, [string]$BranchPrefix = 'agent/')
  # No date filter: an old merged story PR must still count as merged.
  $search = "`"Autopilot-Story: #$Issue/`" in:body"
  $prs = Invoke-GhJson -Arguments @('pr', 'list', '--repo', $Repo, '--state', 'all', '--search', $search, '--limit', '200', '--json', 'number,state,isDraft,headRefName,isCrossRepository,body,files,createdAt')
  foreach ($p in @($prs)) {
    # The search is fuzzy: keep only PRs whose body really has the line for this issue, on that story's own branch.
    $claim = Get-ApPrStory -Pr $p -BranchPrefix $BranchPrefix -Issue $Issue
    if (-not $claim) { continue }
    @{ Number = [int]$p.number; Issue = $Issue; StoryId = $claim.StoryId; State = ([string]$p.state).ToLowerInvariant(); IsCrossRepository = $false
       IsDraft = [bool]$p.isDraft; HeadRef = [string]$p.headRefName; CreatedAt = [string]$p.createdAt; Files = [string[]]@(@($p.files) | ForEach-Object { $_.path }) }
  }
}

function Get-ApRepoSnapshot {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][System.Collections.IDictionary]$RepoConfig,
    [Parameter(Mandatory)][DateTimeOffset]$Now,
    [Parameter(Mandatory)][DateTimeOffset]$Since
  )
  # I1: the login autopilot posts as; only its marker comments are the agent's.
  $agentLogin = [string](Invoke-GhJson -Arguments @('api', 'user')).login
  if (-not $agentLogin) { throw (New-ApError -Id 'ApExternalError' -Message 'gh api user returned no login.') }
  $view = Invoke-GhJson -Arguments @('repo', 'view', $Repo, '--json', 'visibility,defaultBranchRef')
  $defaultBranch = [string]$view.defaultBranchRef.name

  $wf = Invoke-GhJsonOr404 -Arguments @('api', "repos/$Repo/contents/.github/workflows")

  $baseBranches = @($RepoConfig['pr_scope']['base_branches'])
  $open = Invoke-GhJson -Arguments @('pr', 'list', '--repo', $Repo, '--state', 'open', '--limit', '200', '--json', 'number,baseRefName')
  $pullRequests = @(@($open) | Where-Object { $_.baseRefName -in $baseBranches } | ForEach-Object { Get-GhPullRequest -Repo $Repo -Number $_.number -AgentLogin $agentLogin })

  $label = [string]$RepoConfig['jobs']['issues_to_prs']['label']
  $issueRows = Invoke-GhJson -Arguments @('issue', 'list', '--repo', $Repo, '--state', 'open', '--label', $label, '--limit', '200',
    '--json', 'number,title,body,author,labels,createdAt,updatedAt,comments')
  $issues = @(@($issueRows) | ForEach-Object {
      $labels = [string[]]@(@($_.labels) | ForEach-Object { $_.name })
      @{
        Number    = [int]$_.number
        Title     = [string]$_.title
        Body      = [string]$_.body
        Author    = Get-GhLogin $_.author
        Labels    = $labels
        CreatedAt = [string]$_.createdAt
        UpdatedAt = [string]$_.updatedAt
        PlanOkAt  = $(if ($labels -ccontains 'plan-ok') { Get-GhPlanOkAt $Repo ([int]$_.number) } else { $null })
        Comments  = @(@($_.comments) | ForEach-Object { ConvertTo-GhComment (Get-GhLogin $_.author) $_.body $_.createdAt 'comment' ([string]$_.url) $agentLogin })
      }
    })

  $registryText = $null
  $reg = Invoke-GhJsonOr404 -Arguments @('api', "repos/$Repo/contents/$($RepoConfig['knowledge']['registry'])")
  if ($reg.Found -and $reg.Value.content) {
    $registryText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(([string]$reg.Value.content -replace '\s', '')))
  }

  $tree = Invoke-GhJson -Arguments @('api', "repos/$Repo/git/trees/${defaultBranch}?recursive=1")
  if ($tree.truncated) {
    throw (New-ApError -Id 'ApExternalError' -Message "The file tree of $Repo is truncated by GitHub, so plans cannot be validated against it.")
  }
  $repoFiles = [string[]]@(@($tree.tree) | Where-Object { $_.type -eq 'blob' } | ForEach-Object { $_.path })

  # Covers only issues still carrying the queue label (issues_to_prs.label): the list above is the only source of planned issues.
  $storyPrs = @($issues | Where-Object { $_.Labels -contains 'agent:planned' } | ForEach-Object { Get-GhStoryPr -Repo $Repo -Issue $_.Number -BranchPrefix ([string]$RepoConfig['jobs']['issues_to_prs']['branch_prefix']) })

  $sinceText = $Since.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
  $merged = Invoke-GhJson -Arguments @('pr', 'list', '--repo', $Repo, '--state', 'merged', '--search', "merged:>=$sinceText", '--limit', '200', '--json', 'number,headRefName,isCrossRepository,mergedAt')
  $mergedSince = @(@($merged) | ForEach-Object { @{ Number = [int]$_.number; HeadRef = [string]$_.headRefName; IsCrossRepository = [bool]$_.isCrossRepository; MergedAt = [string]$_.mergedAt } })

  @{
    Repo          = $Repo
    AgentLogin    = $agentLogin
    Visibility    = ([string]$view.visibility).ToLowerInvariant()
    DefaultBranch = $defaultBranch
    HasWorkflows  = [bool]$wf.Found
    PullRequests  = $pullRequests
    Issues        = $issues
    RegistryText  = $registryText
    RepoFiles     = $repoFiles
    StoryPrs      = $storyPrs
    MergedSince   = $mergedSince
  }
}
