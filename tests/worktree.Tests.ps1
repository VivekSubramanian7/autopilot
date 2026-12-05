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
