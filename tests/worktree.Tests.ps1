BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }

Describe 'Get-ApWorktreePath' {
  It 'maps a branch with slashes to dashes under .wt' {
    Get-ApWorktreePath -Workspace '/ws' -Repo 'owner/repo' -Branch 'agent/issue-12-s1' | Should -Be (Join-Path '/ws' 'owner__repo/.wt/agent-issue-12-s1')
  }
  It 'replaces backslashes too' {
    Get-ApWorktreePath -Workspace '/ws' -Repo 'owner/repo' -Branch 'a\b/c' | Should -Be (Join-Path '/ws' 'owner__repo/.wt/a-b-c')
  }
  It 'refuses <_>' -ForEach '../x', 'a/../b', '..', '/etc/passwd', 'C:\x', '\\host\share', '', '  ' {
    { Get-ApWorktreePath -Workspace '/ws' -Repo 'owner/repo' -Branch $_ } | Should -Throw
  }
}

Describe 'Get-ApItemBranch' {
  BeforeAll {
    $script:cfg = Get-ApDefaultConfig
    $script:cfg.repos = @(@{ name = 'o/r' })
  }
  It 'names a story branch from the prefix, issue and story id' {
    Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'story'; Number = 12; StoryId = 's1' } -Config $script:cfg -RunId 'r1' | Should -Be 'agent/issue-12-s1'
  }
  It 'honours a per-repo branch prefix' {
    $c = Get-ApDefaultConfig
    $c.repos = @(@{ name = 'o/r'; jobs = @{ issues_to_prs = @{ branch_prefix = 'bot/' } } })
    Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'story'; Number = 12; StoryId = 's1' } -Config $c -RunId 'r1' | Should -Be 'bot/issue-12-s1'
  }
  It 'uses the head ref of a PR' {
    Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'pr'; Number = 7; HeadRef = 'feature/x' } -Config $script:cfg -RunId 'r1' | Should -Be 'feature/x'
  }
  It 'throws for a PR without a head ref' {
    { Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'pr'; Number = 7 } -Config $script:cfg -RunId 'r1' } | Should -Throw
  }
  It 'gives a plan item a detached folder name, in the .wt folder' {
    $b = Get-ApItemBranch -Item @{ Repo = 'o/r'; Kind = 'issue'; Number = 3; Index = 2; Jobs = @('plan_issue') } -Config $script:cfg -RunId '20261204-120000'
    $b | Should -Be '_detached-20261204-120000-2'
    Get-ApWorktreePath -Workspace '/ws' -Repo 'o/r' -Branch $b | Should -Be (Join-Path '/ws' 'o__r/.wt/_detached-20261204-120000-2')
  }
}

Describe 'Get-ApItemFolder' {
  BeforeAll {
    $script:cfg = Get-ApDefaultConfig
    $script:cfg.repos = @(@{ name = 'o/r' })
    function script:Folder($Item) { Get-ApWorktreePath -Workspace '/ws' -Repo 'o/r' -Branch (Get-ApItemFolder -Item $Item -Config $script:cfg -RunId 'r1') }
  }
  It 'puts every non-story PR in pr-<n>, while Get-ApItemBranch keeps the real head ref' {
    $pr = @{ Repo = 'o/r'; Kind = 'pr'; Number = 7; HeadRef = 'feature/x'; StoryId = $null }
    Folder $pr | Should -Be (Join-Path '/ws' 'o__r/.wt/pr-7')
    Get-ApItemBranch -Item $pr -Config $script:cfg -RunId 'r1' | Should -Be 'feature/x'
  }
  It 'gives two fork PRs on the same head ref different folders' {
    (Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 7; HeadRef = 'patch-1' }) | Should -Not -Be (Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 8; HeadRef = 'patch-1' })
  }
  It 'does not let a fork PR named like a story branch collide with the story folder' {
    $fork = @{ Repo = 'o/r'; Kind = 'pr'; Number = 9; HeadRef = 'agent/issue-12-s1'; StoryId = $null }
    $story = @{ Repo = 'o/r'; Kind = 'story'; Number = 12; StoryId = 's1' }
    Folder $fork | Should -Not -Be (Folder $story)
    Folder $story | Should -Be (Join-Path '/ws' 'o__r/.wt/agent-issue-12-s1')
  }
  It 'keeps the story folder for a story PR' {
    Folder @{ Repo = 'o/r'; Kind = 'pr'; Number = 40; HeadRef = 'agent/issue-12-s1'; StoryId = 's1' } | Should -Be (Join-Path '/ws' 'o__r/.wt/agent-issue-12-s1')
  }
  It 'keeps the detached folder for plan and audit items' {
    Folder @{ Repo = 'o/r'; Kind = 'issue'; Number = 3; Index = 2 } | Should -Be (Join-Path '/ws' 'o__r/.wt/_detached-r1-2')
  }
}
