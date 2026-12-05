BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:mod = Get-Module Autopilot
  $script:cfg = Get-ApDefaultConfig
  $script:cfg.sandbox.test = 'npm test'
  $script:cfg.sandbox.setup = 'npm ci'

  function script:New-Comment($Author, $Body, $At, $Kind = 'comment', $Url = '') {
    & $script:mod { param($a, $b, $t, $k, $u) ConvertTo-GhComment $a $b $t $k $u $a } $Author $Body $At $Kind $Url   # each author trusted (I1 is tested in github.Tests)
  }
  function script:New-Snap($Extra) {
    $s = @{
      Repo = 'o/r'; Visibility = 'private'; DefaultBranch = 'main'; HasWorkflows = $true; PullRequests = @(); Issues = @()
      RegistryText = $null; RepoFiles = [string[]]@('CLAUDE.md', 'README.md', 'src/a.ts'); StoryPrs = @(); MergedSince = @()
    }
    foreach ($k in $Extra.Keys) { $s[$k] = $Extra[$k] }
    $s
  }
  $script:registry = @'
features:
  - id: billing
    paths: [src/billing/**]
    card: docs/features/billing.md
  - id: tax
    paths: [src/tax/**]
    card: docs/features/tax.md
  - id: shipping
    paths: [src/shipping/**]
    card: docs/features/shipping.md
'@
  $script:planBody = @'
<!-- autopilot:plan -->
```yaml
stories:
  - id: s1
    title: Round totals once
    priority: p1
    size: s
    features: [billing, tax]
    touch: [src/billing/total.ts]
    depends_on: []
    root_cause: Totals are rounded per line, then summed.
    approach: Sum first, round once.
    test: Add a failing case for 0.1 + 0.2 in total.test.ts first.
    done_when: The new test passes.
  - id: s2
    title: Show tax per line
    priority: p2
    size: m
    features: [shipping]
    touch: [src/shipping/rate.ts]
    depends_on: [s1]
```
'@

  # The four golden inputs. Each returns the arguments of ConvertTo-ApBrief.
  function script:Get-GoldenInput([string]$Name) {
    switch ($Name) {
      'pr' {
        $pr = @{
          Number = 7; Title = 'Fix rounding in totals'; Body = 'Rounds once, at the end.'; Author = 'octo'; BaseRef = 'main'; HeadRef = 'feature/rounding'
          IsDraft = $false; IsCrossRepository = $false; Labels = [string[]]@(); CreatedAt = '2026-12-01T09:00:00Z'; UpdatedAt = '2026-12-03T09:00:00Z'
          BehindBy = 0; Commits = @()
          Checks = @(@{ Name = 'unit'; Conclusion = 'FAILURE'; DetailsUrl = 'https://github.com/o/r/actions/runs/123/job/4' }, @{ Name = 'lint'; Conclusion = 'SUCCESS'; DetailsUrl = '' })
          Comments = @(
            (New-Comment 'maria' 'Why not round per line?' '2026-12-02T10:00:00Z')
            (New-Comment 'octo' 'Per line drifts by a cent.' '2026-12-02T09:00:00Z')
            (New-Comment 'maria' 'Please add a test.' '2026-12-02T11:00:00Z' 'review')
            (New-Comment 'maria' 'Name this helper.' '2026-12-02T11:00:00Z' 'inline')
            (New-Comment 'agent-bot' "<!-- autopilot:note result=done -->`nAdded the helper; the unit job is still red." '2026-12-02T12:00:00Z')
          )
          Files = @(@{ Path = 'src/billing/total.ts'; Additions = 12; Deletions = 3 }, @{ Path = 'src/billing/total.test.ts'; Additions = 20; Deletions = 0 })
          LinkedIssues = [int[]]@()
        }
        @{
          Item = @{ Repo = 'o/r'; Number = 7; Kind = 'pr'; Jobs = [string[]]@('fix_ci', 'fix_review_comments'); StoryId = $null; Model = 'sonnet'; PlanErrors = @(); Stale = $false; Index = 3; RunId = '20261204-120000' }
          Snapshot = (New-Snap @{ PullRequests = @($pr) })
          CiLog = ((1..250 | ForEach-Object { "log line $_" }) -join "`n")
          Workspace = '/ws/o__r/.wt/feature-rounding'
        }
      }
      'plan' {
        $issue = @{
          Number = 3; Title = 'Totals are off by a cent'; Body = 'Order 1042 shows 10.01 instead of 10.00.'; Author = 'maria'
          Labels = [string[]]@('agent'); CreatedAt = '2026-12-03T08:00:00Z'; UpdatedAt = '2026-12-03T09:00:00Z'
          Comments = @(
            (New-Comment 'maria' 'Seen on EUR orders only.' '2026-12-03T08:30:00Z')
            (New-Comment 'planner' "<!-- autopilot:plan -->`n``````yaml`nstories: []`n``````" '2026-12-03T09:00:00Z')
          )
        }
        @{
          Item = @{ Repo = 'o/r'; Number = 3; Kind = 'issue'; Jobs = [string[]]@('plan_issue'); StoryId = $null; Model = 'opus'
            PlanErrors = @(@{ Path = 'stories[0].touch'; Message = 'touch must list at least one path.' }, @{ Path = 'plan'; Message = 'The plan comment must contain exactly one yaml fenced block (found 0).' })
            Stale = $false; Index = 1; RunId = '20261204-120000' }
          Snapshot = (New-Snap @{ Issues = @($issue); RegistryText = $script:registry })
          CiLog = ''
          Workspace = '/ws/o__r/.wt/_detached-20261204-120000-1'
        }
      }
      'story' {
        $issue = @{
          Number = 12; Title = 'Totals are off by a cent'; Body = 'Order 1042 shows 10.01 instead of 10.00.'; Author = 'maria'
          Labels = [string[]]@('agent', 'agent:planned'); CreatedAt = '2026-12-03T08:00:00Z'; UpdatedAt = '2026-12-03T09:00:00Z'
          Comments = @(
            (New-Comment 'maria' 'Seen on EUR orders only.' '2026-12-03T08:30:00Z')
            (New-Comment 'planner' $script:planBody '2026-12-03T09:00:00Z' 'comment' 'https://github.com/o/r/issues/12#issuecomment-900')
            (New-Comment 'agent-bot' "<!-- autopilot:note story=s1 result=failed -->`nThe first attempt rounded in the wrong place." '2026-12-03T10:00:00Z')
            (New-Comment 'agent-bot' "<!-- autopilot:note story=s2 result=done -->`nUnrelated story." '2026-12-03T10:30:00Z')
          )
        }
        @{
          Item = @{ Repo = 'o/r'; Number = 12; Kind = 'story'; Jobs = [string[]]@('implement_story'); StoryId = 's1'; Model = 'opus'; PlanErrors = @(); Stale = $false; Index = 2; RunId = '20261204-120000' }
          Snapshot = (New-Snap @{ Issues = @($issue); RegistryText = $script:registry })
          CiLog = ''
          Workspace = '/ws/o__r/.wt/agent-issue-12-s1'
        }
      }
      'audit' {
        @{
          Item = @{ Repo = 'o/r'; Number = 0; Kind = 'issue'; Jobs = [string[]]@('audit_knowledge'); StoryId = $null; Model = 'haiku'; PlanErrors = @(); Stale = $false; Index = 4; RunId = '20261204-120000' }
          Snapshot = (New-Snap @{
              RegistryText = $script:registry
              MergedSince = @(
                @{ Number = 30; HeadRef = 'fix/typo'; MergedAt = '2026-12-02T10:00:00Z' }
                @{ Number = 31; HeadRef = 'agent/issue-9-s1'; MergedAt = '2026-12-02T11:00:00Z' }
                @{ Number = 29; HeadRef = 'feature/tax'; MergedAt = '2026-12-01T10:00:00Z' }
              )
            })
          CiLog = ''
          Workspace = '/ws/o__r/.wt/_detached-20261204-120000-4'
        }
      }
    }
  }
  function script:Get-Brief([string]$Name) {
    $i = Get-GoldenInput $Name
    ConvertTo-ApBrief -Item $i.Item -Snapshot $i.Snapshot -CiLog $i.CiLog -WorkspacePath $i.Workspace -RepoConfig $script:cfg
  }
}

Describe 'ConvertTo-ApBrief golden files' {
  # Set AP_UPDATE_GOLDEN=1 to rewrite the golden files, then review the diff.
  It 'renders the <_> brief exactly as the golden file' -ForEach 'pr', 'plan', 'story', 'audit' {
    $path = Join-Path $PSScriptRoot "golden/brief-$_.md"
    $actual = Get-Brief $_
    if ($env:AP_UPDATE_GOLDEN) { Set-Content -LiteralPath $path -Value $actual -NoNewline -Encoding utf8NoBOM }
    $actual | Should -BeExactly (Get-Content -LiteralPath $path -Raw)
  }
}

Describe 'ConvertTo-ApBrief content' {
  It 'lists only the cards of the story''s features' {
    $b = Get-Brief 'story'
    $b | Should -Match 'docs/features/billing\.md'
    $b | Should -Match 'docs/features/tax\.md'
    $b | Should -Not -Match 'docs/features/shipping\.md'
    $b | Should -Not -Match 'features\.yaml'
  }
  It 'keeps only the story''s own notes' {
    $b = Get-Brief 'story'
    $b | Should -Match 'wrong place'
    $b | Should -Not -Match 'Unrelated story'
  }
  It 'renders two runs of the same item byte-identically' {
    (Get-Brief 'pr') | Should -BeExactly (Get-Brief 'pr')
  }
  It 'keeps the sections in the fixed order' {
    $b = Get-Brief 'pr'
    $order = foreach ($h in '# o/r#7', '## Jobs', '## Description', '## Conversation', '## Earlier agent notes', '## Changed files', '## Failing CI', '## Workspace', '## Knowledge') { $b.IndexOf($h) }
    $order | Should -Not -Contain -1
    $order | Should -Be ($order | Sort-Object)
  }
  It 'redacts a token in a comment and in the CI log' {
    $i = Get-GoldenInput 'pr'
    $token = 'ghp_' + ('a1B2c3D4e5' * 3)
    $i.Snapshot.PullRequests[0].Comments += New-Comment 'maria' "my token is $token" '2026-12-02T13:00:00Z'
    $i.CiLog += "`nAuthorization: Bearer $('x' * 30)"
    $b = ConvertTo-ApBrief -Item $i.Item -Snapshot $i.Snapshot -CiLog $i.CiLog -WorkspacePath $i.Workspace -RepoConfig $script:cfg
    $b | Should -Not -Match 'ghp_'
    $b | Should -Not -Match 'Bearer x'
    $b | Should -Match '\[REDACTED\]'
  }
  It 'includes the failing log only with fix_ci in Jobs' {
    $i = Get-GoldenInput 'pr'
    $i.Item.Jobs = [string[]]@('fix_review_comments')
    (ConvertTo-ApBrief -Item $i.Item -Snapshot $i.Snapshot -CiLog $i.CiLog -WorkspacePath $i.Workspace -RepoConfig $script:cfg) | Should -Not -Match '## Failing CI'
  }
  It 'says not to run code locally when the image is none' {
    $i = Get-GoldenInput 'pr'
    $rc = Get-ApDefaultConfig
    $rc.sandbox.image = 'none'
    $b = ConvertTo-ApBrief -Item $i.Item -Snapshot $i.Snapshot -CiLog '' -WorkspacePath $i.Workspace -RepoConfig $rc
    $b | Should -Match "No sandbox: don't run code locally, rely on CI"
    $b | Should -Not -Match 'autopilot sandbox run'
  }
  It 'adds the linked issue to a story PR' {
    $s = Get-GoldenInput 'story'
    $pr = @{
      Number = 40; Title = 'Round totals once'; Body = "Closes nothing.`nAutopilot-Story: #12/s1"; Author = 'agent'; BaseRef = 'main'; HeadRef = 'agent/issue-12-s1'
      IsDraft = $false; IsCrossRepository = $false; Labels = [string[]]@(); CreatedAt = '2026-12-03T11:00:00Z'; UpdatedAt = '2026-12-03T11:00:00Z'
      BehindBy = 2; Commits = @(); Checks = @(); Comments = @(); Files = @(); LinkedIssues = [int[]]@()
    }
    $s.Snapshot.PullRequests = @($pr)
    $item = @{ Repo = 'o/r'; Number = 40; Kind = 'pr'; Jobs = [string[]]@('update_from_main'); StoryId = 's1'; Model = 'sonnet'; PlanErrors = @(); Stale = $false; Index = 1; RunId = 'r1' }
    $b = ConvertTo-ApBrief -Item $item -Snapshot $s.Snapshot -CiLog '' -WorkspacePath '/ws' -RepoConfig $script:cfg
    $b | Should -Match '## Linked issue'
    $b | Should -Match 'o/r#12: Totals are off by a cent'
    $b | Should -Match 'Plan comment: https://github.com/o/r/issues/12#issuecomment-900 \(by planner at 2026-12-03T09:00:00Z\)'
    $b | Should -Match 'docs/features/billing\.md'
    $b | Should -Not -Match 'docs/features/shipping\.md'
    $b | Should -Match 'wrong place'   # the story's earlier note on the issue
  }
  It 'gives the reason when the failing log is gone' {
    $i = Get-GoldenInput 'pr'
    $i.Item.CiLogNote = 'GitHub no longer has the log of run 123 (not found or expired).'
    $b = ConvertTo-ApBrief -Item $i.Item -Snapshot $i.Snapshot -CiLog '' -WorkspacePath $i.Workspace -RepoConfig $script:cfg
    $b | Should -Match 'No log excerpt is available\. GitHub no longer has the log of run 123'
  }
}
