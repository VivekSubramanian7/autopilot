BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:now = [DateTimeOffset]::Parse('2026-12-04T12:00:00Z')

  # Fixtures hold only the fields a rule needs. The loader fills the rest of the Task 5 snapshot shape, and maps every
  # comment through the module's own ConvertTo-GhComment so the marker flags match what Get-ApRepoSnapshot produces
  # (the agent's login is octo, I1).
  $script:mod = Get-Module Autopilot
  function script:Get-Snap([string]$Name) {
    $raw = Get-Content -Raw (Join-Path $PSScriptRoot "fixtures/snapshots/$Name.json") | ConvertFrom-Json -AsHashtable -DateKind String
    $mod = $script:mod
    $comment = { param($c) & $mod { param($c) ConvertTo-GhComment $c.Author $c.Body $c.CreatedAt $(if ($c.Kind) { $c.Kind } else { 'comment' }) '' 'octo' } $c }
    $snap = @{
      Repo = 'o/r'; Visibility = 'private'; DefaultBranch = 'main'; HasWorkflows = $true; PullRequests = @(); Issues = @()
      RegistryText = "features: []`n"; RepoFiles = [string[]]@('src/a.ts', 'src/b.ts', 'src/c.ts'); StoryPrs = @(); MergedSince = @()
    }
    foreach ($k in $raw.Keys) { $snap[$k] = $raw[$k] }
    $snap.PullRequests = @(foreach ($p in @($raw['PullRequests'] | Where-Object { $_ })) {
        $pr = @{
          Title = "PR $($p.Number)"; Body = ''; Author = 'octo'; BaseRef = 'main'; IsDraft = $false; IsCrossRepository = $false
          Labels = [string[]]@(); CreatedAt = '2026-12-01T00:00:00Z'; UpdatedAt = '2026-12-03T12:00:00Z'; BehindBy = 0
          Checks = @(); Commits = @(); Files = @(); LinkedIssues = [int[]]@()
        }
        foreach ($k in $p.Keys) { $pr[$k] = $p[$k] }
        $pr.Labels = [string[]]@($p['Labels'])
        $pr.Comments = @(foreach ($c in @($p['Comments'] | Where-Object { $_ })) { & $comment $c })
        $pr
      })
    $snap.Issues = @(foreach ($i in @($raw['Issues'] | Where-Object { $_ })) {
        $issue = @{ Title = "Issue $($i.Number)"; Body = ''; Author = 'human' }
        foreach ($k in $i.Keys) { $issue[$k] = $i[$k] }
        $issue.Labels = [string[]]@($i['Labels'])
        $issue.Comments = @(foreach ($c in @($i['Comments'] | Where-Object { $_ })) { & $comment $c })
        $issue
      })
    $snap.StoryPrs = @($raw['StoryPrs'] | Where-Object { $_ })
    $snap.MergedSince = @($raw['MergedSince'] | Where-Object { $_ })
    $snap
  }
  function script:New-Cfg([scriptblock]$Change) {
    $c = Get-ApDefaultConfig
    $c.repos = @(@{ name = 'o/r' })
    $c.schedule.timezone = 'UTC'
    $c.jobs.update_from_main.on = $true
    if ($Change) { & $Change $c }
    $c
  }
  function script:Jobs($Queue) { @($Queue | ForEach-Object { "#$($_.Number):$($_.Jobs -join ',')" }) }

  $script:cfg = New-Cfg
  $script:cfgMergeOn = New-Cfg { param($c) $c.merge.allowed = $true; $c.merge.only_agent_prs = $false }
  $script:cfgPausedToday = New-Cfg { param($c) $c.schedule.pause = @('2026-12-04') }
  $script:cfgMax2 = New-Cfg { param($c) $c.run.max_tasks = 2 }
  $script:state = @{ lastAudit = @{ 'o/r' = '2026-12-03T00:00:00Z' } }
  $script:stateAuditDue = @{ lastAudit = @{ 'o/r' = '2026-11-20T00:00:00Z' } }

  $script:snapBusyPr = Get-Snap 'busy-pr'
  $script:snapFork = Get-Snap 'fork'
  $script:snapNoCi = Get-Snap 'no-ci'
  $script:snapFreshPush = Get-Snap 'fresh-push'
  $script:snapMixed = Get-Snap 'mixed'
  $script:snapNewIssue = Get-Snap 'new-issue'
  $script:snapNoRegistry = Get-Snap 'no-registry'
  $script:snapBadPlan = Get-Snap 'bad-plan'
  $script:snapBadPlanTwice = Get-Snap 'bad-plan-twice'
  $script:snapP0AndComments = Get-Snap 'p0-and-comments'
  $script:snapStoryPrFailingCi = Get-Snap 'story-pr-failing-ci'
  $script:snapOnlyAgentMerges = Get-Snap 'only-agent-merges'
  $script:snapHumanMerge = Get-Snap 'human-merge'
  $script:snapMany = Get-Snap 'many'
}

Describe '$ApJobOrder' {
  It 'is the exported work-phase priority order' {
    $ApJobOrder | Should -Be @('merge', 'fix_ci', 'implement_story:p0', 'fix_review_comments', 'update_from_main', 'review_prs', 'implement_story', 'audit_knowledge')
  }
}

Describe 'Build-ApQueue: jobs per PR' {
  It 'collects all jobs for one PR in priority order' { (Build-ApQueue $cfg @($snapBusyPr) $state $now -Phase work)[0].Jobs | Should -Be @('fix_ci', 'fix_review_comments', 'update_from_main') }
  It 'returns the full item shape' {
    $i = (Build-ApQueue $cfg @($snapBusyPr) $state $now -Phase work)[0]
    $i.Repo | Should -Be 'o/r'
    $i.Number | Should -Be 12
    $i.Kind | Should -Be 'pr'
    $i.StoryId | Should -BeNullOrEmpty
    $i.Model | Should -Be 'sonnet'
    @($i.PlanErrors).Count | Should -Be 0
    $i.Stale | Should -BeFalse
    $i.CreatedAt | Should -Be '2026-12-01T10:00:00Z'
  }
  It 'drops jobs whose on is false for the repo' {
    $c = New-Cfg { param($c) $c.repos = @(@{ name = 'o/r'; jobs = @{ fix_ci = @{ on = $false } } }); $c.jobs.update_from_main.on = $false }
    (Build-ApQueue $c @($snapBusyPr) $state $now -Phase work)[0].Jobs | Should -Be @('fix_review_comments')
  }
  It 'fork PR only gets review' {
    $q = Build-ApQueue $cfgMergeOn @($snapFork) $state $now -Phase work
    Jobs $q | Should -Be @('#20:review_prs', '#21:review_prs')
    $q[0].Model | Should -Be 'opus'
  }
  It 'no CI means no fix_ci and green-ci merge allowed' { (Build-ApQueue $cfgMergeOn @($snapNoCi) $state $now -Phase work)[0].Jobs | Should -Be @('merge') }
  It 'merges only green, labelled, non-draft PRs, with CI reported when the repo has workflows' {
    # 110: green with SKIPPED/NEUTRAL; 111: no ship-it label; 112: a pending check; 113: human head; 114: workflows but no checks yet.
    Jobs (Build-ApQueue $cfgMergeOn @(Get-Snap 'merge') $state $now -Phase work) | Should -Be @('#110:merge', '#113:merge')
  }
  It 'merge honours only_agent_prs, an empty require_label and merge.allowed' {
    $onlyAgent = New-Cfg { param($c) $c.merge.allowed = $true }
    Jobs (Build-ApQueue $onlyAgent @(Get-Snap 'merge') $state $now -Phase work) | Should -Be @('#110:merge')
    $noLabel = New-Cfg { param($c) $c.merge.allowed = $true; $c.merge.require_label = '' }
    Jobs (Build-ApQueue $noLabel @(Get-Snap 'merge') $state $now -Phase work) | Should -Be @('#110:merge', '#111:merge')
    Build-ApQueue $cfg @(Get-Snap 'merge') $state $now -Phase work | Should -BeNullOrEmpty
  }
  It 'never merges a stale agent:working or an agent:failed PR, even green, labelled and agent:done' {
    $c = New-Cfg { param($c) $c.merge.allowed = $true }
    $q = Build-ApQueue $c @(Get-Snap 'merge-blocked') $state $now -Phase work
    @($q | ForEach-Object { $_ } | Where-Object { $_.Number -in 130, 131 }) | Should -BeNullOrEmpty
    @($q | ForEach-Object { $_ } | Where-Object { $_.Jobs -contains 'merge' }) | Should -BeNullOrEmpty
  }
  It 'only_agent_prs needs agent:done, not just the branch prefix' {
    $c = New-Cfg { param($c) $c.merge.allowed = $true }
    @((Build-ApQueue $c @(Get-Snap 'merge-blocked') $state $now -Phase work) | Where-Object { $_.Number -eq 134 }) | Should -BeNullOrEmpty
    $c = New-Cfg { param($c) $c.merge.allowed = $true; $c.merge.only_agent_prs = $false }
    Jobs @((Build-ApQueue $c @(Get-Snap 'merge-blocked') $state $now -Phase work) | Where-Object { $_.Number -eq 134 }) | Should -Be @('#134:merge')
  }
  It 'drops merge next to open review comments' {
    $c = New-Cfg { param($c) $c.merge.allowed = $true }
    Jobs @((Build-ApQueue $c @(Get-Snap 'merge-blocked') $state $now -Phase work) | Where-Object { $_.Number -eq 132 }) | Should -Be @('#132:fix_review_comments')
  }
  It 'drops merge next to failing CI even when require_green_ci is off' {
    $c = New-Cfg { param($c) $c.merge.allowed = $true; $c.merge.require_green_ci = $false }
    Jobs @((Build-ApQueue $c @(Get-Snap 'merge-blocked') $state $now -Phase work) | Where-Object { $_.Number -eq 133 }) | Should -Be @('#133:fix_ci')
  }
  It 'ignores bot comments (app/ prefix or [bot] suffix) for fix_review_comments' {
    Jobs (Build-ApQueue $cfg @(Get-Snap 'bot-comment') $state $now -Phase work) | Should -Be @('#141:fix_review_comments')
  }
  It 'uses a non-default branch_prefix for agent PRs' {
    $c = New-Cfg { param($c) $c.jobs.issues_to_prs.branch_prefix = 'auto/'; $c.merge.allowed = $true }
    # agent/ is now a human branch: it gets reviewed, and only_agent_prs refuses to merge it.
    (Build-ApQueue $c @($snapNoCi) $state $now -Phase work)[0].Jobs | Should -Be @('review_prs')
    $snap = Get-Snap 'no-ci'; $snap.PullRequests[0].HeadRef = 'auto/docs-typo'
    (Build-ApQueue $c @($snap) $state $now -Phase work)[0].Jobs | Should -Be @('merge')
  }
  It 'never merges a draft' {
    $snap = Get-Snap 'no-ci'; $snap.PullRequests[0].IsDraft = $true
    $c = New-Cfg { param($c) $c.merge.allowed = $true; $c.pr_scope.skip_drafts = $false }
    Build-ApQueue $c @($snap) $state $now -Phase work | Should -BeNullOrEmpty
  }
  It 'reviews human PRs not reviewed since their newest commit, ignoring agent inline comments and bare approvals' {
    $q = Build-ApQueue $cfg @(Get-Snap 'review') $state $now -Phase work
    Jobs $q | Should -Be @('#100:review_prs', '#102:review_prs')
    $q.Model | Should -Be @('opus', 'opus')
  }
  It 'p0 story ranks above review comments' { (Build-ApQueue $cfg @($snapP0AndComments) $state $now -Phase work)[0].Kind | Should -Be 'story' }
  It 'orders p0 story, then review comments, then other stories, with the lane model' {
    $q = Build-ApQueue $cfg @($snapP0AndComments) $state $now -Phase work
    @($q | ForEach-Object { "$($_.Kind)#$($_.Number)/$($_.StoryId):$($_.Jobs -join ',')" }) | Should -Be @('story#50/s1:implement_story', 'pr#51/:fix_review_comments', 'story#52/s1:implement_story')
    $q.Model | Should -Be @('sonnet', 'sonnet', 'opus')
  }
  It 'story PR carries StoryId' { (Build-ApQueue $cfg @($snapStoryPrFailingCi) $state $now -Phase work)[0].StoryId | Should -Be 's1' }
  It 'a same-repo story PR on exactly its story branch carries StoryId, StoryIssue and IsFork false, and gets the story folder' {
    $i = (Build-ApQueue $cfg @($snapStoryPrFailingCi) $state $now -Phase work)[0]
    $i.StoryIssue | Should -Be 60
    $i.IsFork | Should -BeFalse
    $full = @{} + $i; $full.HeadRef = 'agent/issue-60-s1'
    Get-ApItemFolder -Item $full -Config $cfg -RunId 'r1' | Should -Be 'agent/issue-60-s1'
  }
  It 'trusts no story id from a fork PR even on the exact story branch' {
    $pr = @{ IsCrossRepository = $true; HeadRef = 'agent/issue-60-s1'; Body = "Autopilot-Story: #60/s1" }
    & (Get-Module Autopilot) { param($p, $c) Get-QueuePrStory $p (Get-ApRepoConfig -Config $c -Repo 'o/r') } $pr $cfg | Should -BeNullOrEmpty
    $pr.IsCrossRepository = $false
    (& (Get-Module Autopilot) { param($p, $c) Get-QueuePrStory $p (Get-ApRepoConfig -Config $c -Repo 'o/r') } $pr $cfg).StoryId | Should -Be 's1'
  }
  It 'trusts no story id from a PR whose head is not exactly the story branch: <Why>' -ForEach @(
    @{ Why = 'a fork on the dashed folder name of the story'; Fork = $true; Head = 'agent-issue-60-s1'; Body = "Autopilot-Story: #60/s1"; Folder = 'fork-pr-61' }
    @{ Why = 'same repo, another head ref'; Fork = $false; Head = 'agent-issue-60-s1'; Body = "Autopilot-Story: #60/s1"; Folder = 'pr-61' }
    @{ Why = 'same repo, the line names another issue'; Fork = $false; Head = 'agent/issue-60-s1'; Body = "Autopilot-Story: #61/s1"; Folder = 'pr-61' }
    @{ Why = 'same repo, the line names another story'; Fork = $false; Head = 'agent/issue-60-s1'; Body = "Autopilot-Story: #60/s2"; Folder = 'pr-61' }
    @{ Why = 'same repo, no story line'; Fork = $false; Head = 'agent/issue-60-s1'; Body = 'Adds the widget.'; Folder = 'pr-61' }
  ) {
    $snap = Get-Snap 'story-pr-failing-ci'
    $snap.PullRequests[0].IsCrossRepository = $Fork
    $snap.PullRequests[0].HeadRef = $Head
    $snap.PullRequests[0].Body = $Body
    $snap.PullRequests[0].Author = 'stranger'   # a fork gets review_prs only, which skips the agent's own PRs
    $q = Build-ApQueue $cfgMergeOn @($snap) $state $now -Phase work
    $i = @($q | Where-Object { $_.Kind -eq 'pr' -and $_.Number -eq 61 })[0]
    $i | Should -Not -BeNullOrEmpty
    $i.StoryId | Should -BeNullOrEmpty
    $i.StoryIssue | Should -BeNullOrEmpty
    $i.IsFork | Should -Be $Fork
    $full = @{} + $i; $full.HeadRef = $Head
    Get-ApItemFolder -Item $full -Config $cfgMergeOn -RunId 'r1' | Should -Be $Folder
  }
  It 'a story with an open PR is a PR item, not a second story item' {
    Jobs (Build-ApQueue $cfg @($snapStoryPrFailingCi) $state $now -Phase work) | Should -Be @('#61:fix_ci')
  }
  It 'no stories when issues_to_prs is off' {
    $c = New-Cfg { param($c) $c.jobs.issues_to_prs.on = $false }
    Jobs (Build-ApQueue $c @($snapP0AndComments) $state $now -Phase work) | Should -Be @('#51:fix_review_comments')
  }
}

Describe 'Build-ApQueue: scope' {
  It 'keeps base_branches PRs and skips drafts and skip_authors (bot logins included)' {
    Jobs (Build-ApQueue $cfg @(Get-Snap 'scope') $state $now -Phase work) | Should -Be @('#90:fix_ci', '#94:fix_ci')
  }
  It 'requires pr_scope.label when set, and keeps drafts when skip_drafts is off' {
    $c = New-Cfg { param($c) $c.pr_scope.label = 'autopilot' }
    Jobs (Build-ApQueue $c @(Get-Snap 'scope') $state $now -Phase work) | Should -Be @('#90:fix_ci')
    $c = New-Cfg { param($c) $c.pr_scope.skip_drafts = $false }
    Jobs (Build-ApQueue $c @(Get-Snap 'scope') $state $now -Phase work) | Should -Be @('#90:fix_ci', '#92:fix_ci', '#94:fix_ci')
  }
}

Describe 'Build-ApQueue: skips' {
  It 'skips PR with human push 5 minutes ago' { Build-ApQueue $cfg @($snapFreshPush) $state $now -Phase work | Should -BeNullOrEmpty }
  It 'keeps a PR whose human push is older than 10 minutes' {
    $snap = Get-Snap 'fresh-push'; $snap.PullRequests[0].Commits[1].Date = '2026-12-04T11:49:00Z'
    Jobs (Build-ApQueue $cfg @($snap) $state $now -Phase work) | Should -Be @('#26:fix_ci')
  }
  It 'stale working item comes first' { (Build-ApQueue $cfg @($snapMixed) $state $now -Phase work)[0].Stale | Should -BeTrue }
  It 'skips a fresh agent:working item and re-queues a stale one first' {
    $q = Build-ApQueue $cfg @($snapMixed) $state $now -Phase work
    Jobs $q | Should -Be @('#31:fix_ci', '#30:fix_ci')
    $q.Stale | Should -Be @($true, $false)
  }
  It 'skips agent:failed until a human comments or pushes' {
    Jobs (Build-ApQueue $cfg @(Get-Snap 'failed') $state $now -Phase work) | Should -Be @('#121:fix_ci,fix_review_comments', '#122:fix_ci')
  }
  It 'I1: a marker comment by another login counts as a human comment and re-queues a failed item' {
    $snap = Get-Snap 'failed'
    $c = & $script:mod { ConvertTo-GhComment 'mallory' "<!-- autopilot:note -->`nplease retry" '2026-12-03T12:00:00Z' 'comment' '' 'octo' }
    $snap.Issues[0].Comments = @($snap.Issues[0].Comments) + @($c)
    Jobs (Build-ApQueue $cfg @($snap) $state $now -Phase plan) | Should -Be @('#124:plan_issue', '#125:plan_issue')
  }
  It 'skips a failed issue until a human comments' {
    Jobs (Build-ApQueue $cfg @(Get-Snap 'failed') $state $now -Phase plan) | Should -Be @('#125:plan_issue')
  }
}

Describe 'Build-ApQueue: plan phase' {
  It 'unplanned issue is a plan item in plan phase only' {
    (Build-ApQueue $cfg @($snapNewIssue) $state $now -Phase plan)[0].Jobs | Should -Be @('plan_issue')
    Build-ApQueue $cfg @($snapNewIssue) $state $now -Phase work | Should -BeNullOrEmpty
  }
  It 'plan items are issues for the planner model' {
    $i = (Build-ApQueue $cfg @($snapNewIssue) $state $now -Phase plan)[0]
    $i.Kind | Should -Be 'issue'
    $i.Number | Should -Be 40
    $i.Model | Should -Be 'opus'
  }
  It 'plan phase has no PR items' { Build-ApQueue $cfg @($snapBusyPr) $state $now -Phase plan | Should -BeNullOrEmpty }
  It 'no registry means no planning' { Build-ApQueue $cfg @($snapNoRegistry) $state $now -Phase plan | Should -BeNullOrEmpty }
  It 'no planning when issues_to_prs is off' {
    $c = New-Cfg { param($c) $c.jobs.issues_to_prs.on = $false }
    Build-ApQueue $c @($snapNewIssue) $state $now -Phase plan | Should -BeNullOrEmpty
  }
  It 'invalid plan re-planned once with errors' {
    $q = Build-ApQueue $cfg @($snapBadPlan) $state $now -Phase plan; $q[0].PlanErrors | Should -Not -BeNullOrEmpty
    Build-ApQueue $cfg @($snapBadPlanTwice) $state $now -Phase plan | Should -BeNullOrEmpty
  }
  It 'carries both parse and validation errors' {
    $errs = (Build-ApQueue $cfg @($snapBadPlan) $state $now -Phase plan)[0].PlanErrors
    $errs.Path | Should -Contain 'stories[0].priority'
    $errs.Path | Should -Contain 'stories[0].touch[0]'
  }
  It 'a new plan comment after the plan=invalid note is checked again' {
    $snap = Get-Snap 'bad-plan-twice'
    $newer = $snap.Issues[0].Comments[0].Clone(); $newer.CreatedAt = '2026-12-03T11:00:00Z'
    $snap.Issues[0].Comments += $newer
    (Build-ApQueue $cfg @($snap) $state $now -Phase plan)[0].PlanErrors | Should -Not -BeNullOrEmpty
  }
  It 'needs-info issue is re-planned after a human reply, not before' {
    (Build-ApQueue $cfg @(Get-Snap 'needs-info') $state $now -Phase plan)[0].Jobs | Should -Be @('plan_issue')
    $snap = Get-Snap 'needs-info'; $snap.Issues[0].Comments = @($snap.Issues[0].Comments[0])
    Build-ApQueue $cfg @($snap) $state $now -Phase plan | Should -BeNullOrEmpty
  }
  It 'agent:replan re-plans a valid plan' { Jobs (Build-ApQueue $cfg @(Get-Snap 'replan') $state $now -Phase plan) | Should -Be @('#43:plan_issue') }
  It 'a valid planned issue is not re-planned' {
    Build-ApQueue $cfg @($snapStoryPrFailingCi) $state $now -Phase plan | Should -BeNullOrEmpty
  }
}

Describe 'Build-ApQueue: knowledge audit' {
  It 'audit only after human merges' {
    Build-ApQueue $cfg @($snapOnlyAgentMerges) $stateAuditDue $now -Phase work | Should -BeNullOrEmpty
    (Build-ApQueue $cfg @($snapHumanMerge) $stateAuditDue $now -Phase work)[0].Jobs | Should -Be @('audit_knowledge')
  }
  It 'is one repo item with the knowledge model' {
    $i = (Build-ApQueue $cfg @($snapHumanMerge) $stateAuditDue $now -Phase work)[0]
    $i.Kind | Should -Be 'issue'
    $i.Number | Should -Be 0
    $i.Model | Should -Be 'haiku'
  }
  It 'is due with no recorded audit, and not before audit_every' {
    (Build-ApQueue $cfg @($snapHumanMerge) @{} $now -Phase work)[0].Jobs | Should -Be @('audit_knowledge')
    Build-ApQueue $cfg @($snapHumanMerge) $state $now -Phase work | Should -BeNullOrEmpty
  }
  It 'ignores merges older than the last audit' {
    $snap = Get-Snap 'human-merge'; $snap.MergedSince[1].MergedAt = '2026-11-10T00:00:00Z'
    Build-ApQueue $cfg @($snap) $stateAuditDue $now -Phase work | Should -BeNullOrEmpty
  }
  It 'not in plan phase' { Build-ApQueue $cfg @($snapHumanMerge) $stateAuditDue $now -Phase plan | Should -BeNullOrEmpty }
}

Describe 'Build-ApQueue: order and limits' {
  It 'orders equal jobs oldest first' { Jobs (Build-ApQueue $cfg @($snapMany) $state $now -Phase work) | Should -Be @('#81:fix_ci', '#82:fix_ci', '#83:fix_ci') }
  It 'breaks a CreatedAt tie by repo config order' {
    $a = Get-Snap 'busy-pr'; $a.Repo = 'o/a'
    $b = Get-Snap 'busy-pr'; $b.Repo = 'o/b'
    $c = New-Cfg { param($c) $c.repos = @(@{ name = 'o/b' }, @{ name = 'o/a' }) }
    (Build-ApQueue $c @($a, $b) $state $now -Phase work).Repo | Should -Be @('o/b', 'o/a')
  }
  It 'empty when paused' { Build-ApQueue $cfgPausedToday @($snapBusyPr) $state $now -Phase work | Should -BeNullOrEmpty }
  It 'caps at max_tasks' { (Build-ApQueue $cfgMax2 @($snapMany) $state $now -Phase work).Count | Should -Be 2 }
  It 'returns an array even for one item' { , (Build-ApQueue $cfg @($snapBusyPr) $state $now -Phase work) | Should -BeOfType [object[]] }
}
