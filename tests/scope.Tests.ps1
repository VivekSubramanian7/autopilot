BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }

Describe 'Test-ApScope' {
  BeforeAll {
    function script:Scope($Changed, $InFlight = @()) {
      Test-ApScope -ChangedFiles $Changed -Touch @('src/billing/**', 'src/a.ts') -AllowedExtra @('**/*.test.*') -InFlight @($InFlight) -StoryKey '1/s1'
    }
    function script:Flight([int]$Issue, [string]$Id, [string[]]$Touch) { @{ Repo = 'o/r'; Issue = $Issue; StoryId = $Id; Touch = $Touch; Why = 'open-pr' } }
  }
  It 'is ok when every file is inside the touch set' {
    $r = Scope @('src/billing/x.ts', 'src/a.ts')
    $r.Result | Should -Be 'ok'
    $r.Outside.Count | Should -Be 0
  }
  It 'is ok for a test file outside touch but in AllowedExtra' {
    (Scope @('src/other/foo.test.ts')).Result | Should -Be 'ok'
  }
  It 'widens for a free file outside the touch set' {
    $r = Scope @('src/billing/x.ts', 'src/c.ts') @((Flight 2 's1' @('src/b.ts')))
    $r.Result | Should -Be 'widen'
    $r.Outside | Should -Be @('src/c.ts')
  }
  It 'clashes when an outside file overlaps another in-flight story' {
    $r = Scope @('src/c.ts') @((Flight 2 's1' @('src/c.ts')))
    $r.Result | Should -Be 'clash'
    $r.Outside | Should -Be @('src/c.ts')
    $r.ClashWith[0].Issue | Should -Be 2
  }
  It 'clashes through a glob in the other story' {
    (Scope @('src/c/deep/z.ts') @((Flight 3 's2' @('src/c/**')))).Result | Should -Be 'clash'
  }
  It 'never clashes with its own in-flight entry' {
    (Scope @('src/c.ts') @((Flight 1 's1' @('src/c.ts')))).Result | Should -Be 'widen'
  }
}
