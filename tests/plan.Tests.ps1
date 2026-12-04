BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:Fx = $PSScriptRoot
  function script:Plan([string]$Name) { Get-Content -Raw (Join-Path $script:Fx "fixtures/plans/$Name") }
  function script:Cm([string]$Body, [string]$At = '2026-01-01T00:00:00Z', [string]$Author = 'bot') { @{ Body = $Body; Author = $Author; CreatedAt = $At; NoteAttrs = @{} } }
  function script:PlanBody([string]$Yaml) { "<!-- autopilot:plan -->`n``````yaml`n$Yaml`n``````" }
  function script:Story([string]$Id, $Over = @{}) {
    $s = @{ Id = $Id; Title = "t $Id"; Priority = 'p1'; Size = 's'; Features = [string[]]@(); Touch = [string[]]@('src/a.ts'); DependsOn = [string[]]@(); RootCause = ''; Approach = ''; Test = ''; DoneWhen = '' }
    foreach ($k in $Over.Keys) { $s[$k] = $Over[$k] }
    $s
  }
  function script:Validate($Stories, $Registry = @{ Features = @{ billing = @{ Paths = @(); Card = '' } } }, $Files = @('src/a.ts', 'src/b.ts', 'docs/x.md'), [int]$Max = 6) {
    Test-ApPlan -Plan @{ Stories = @($Stories) } -Registry $Registry -RepoFiles $Files -MaxStories $Max
  }
  $script:Reg = @{ Features = @{ billing = @{ Paths = @(); Card = '' }; ui = @{ Paths = @(); Card = '' } } }
}

Describe 'Get-ApPlanFromComments' {
  It 'parses the valid fixture into 3 normalised stories' {
    $r = Get-ApPlanFromComments -Comments @(Cm (Plan 'valid.md'))
    $r.Found | Should -BeTrue
    $r.Errors.Count | Should -Be 0
    $r.CommentAuthor | Should -Be 'bot'
    $r.Stories.Count | Should -Be 3
    $r.Stories[0].Id | Should -Be 's1'
    $r.Stories[0].Touch | Should -Be @('src/billing/total.ts', 'src/billing/currency/*.ts')
    $r.Stories[0].RootCause | Should -Match 'rounding'
    $r.Stories[1].DependsOn | Should -Be @('s1')
    $r.Stories[2].Features.Count | Should -Be 0
  }
  It 'reports Found=false without a plan comment' {
    $r = Get-ApPlanFromComments -Comments @(Cm 'hello', (Cm '<!-- autopilot:note -->'))
    $r.Found | Should -BeFalse
    $r.Stories.Count | Should -Be 0
  }
  It 'does not throw on broken YAML and reports one error on plan' {
    $r = $null
    { $script:r = Get-ApPlanFromComments -Comments @(Cm (Plan 'broken.md')) } | Should -Not -Throw
    $r = $script:r
    $r.Found | Should -BeTrue
    $r.Errors.Count | Should -Be 1
    $r.Errors[0].Path | Should -Be 'plan'
    $r.Errors[0].Message | Should -Not -BeNullOrEmpty
  }
  It 'uses the newer of two plan comments' {
    $old = Cm (PlanBody "stories:`n  - {id: s1, title: old, priority: p1, size: s, touch: [a]}") '2026-01-01T00:00:00Z' 'alice'
    $new = Cm (PlanBody "stories:`n  - {id: s9, title: new, priority: p1, size: s, touch: [a]}") '2026-01-02T00:00:00Z' 'bob'
    foreach ($order in @(@($old, $new), @($new, $old))) {
      $r = Get-ApPlanFromComments -Comments $order
      $r.Stories[0].Id | Should -Be 's9'
      $r.CommentAuthor | Should -Be 'bob'
    }
  }
  It 'errors when the comment has no yaml fence' {
    $r = Get-ApPlanFromComments -Comments @(Cm "<!-- autopilot:plan -->`nno fence")
    $r.Found | Should -BeTrue
    $r.Errors[0].Path | Should -Be 'plan'
  }
  It 'errors when the comment has two yaml fences' {
    $y = "``````yaml`nstories: []`n``````"
    $r = Get-ApPlanFromComments -Comments @(Cm "<!-- autopilot:plan -->`n$y`n$y")
    $r.Errors[0].Path | Should -Be 'plan'
  }
  It 'errors when stories is missing or not a list' {
    (Get-ApPlanFromComments -Comments @(Cm (PlanBody 'foo: 1'))).Errors[0].Path | Should -Be 'plan'
    (Get-ApPlanFromComments -Comments @(Cm (PlanBody 'stories: nope'))).Errors[0].Path | Should -Be 'plan'
  }
  It 'reports missing and invalid required fields per story' {
    $y = "stories:`n  - {title: x, priority: p9, size: xl, touch: []}`n  - {id: s2, title: y, priority: p1, size: s}"
    $r = Get-ApPlanFromComments -Comments @(Cm (PlanBody $y))
    $paths = $r.Errors | ForEach-Object Path
    $paths | Should -Contain 'stories[0].id'
    $paths | Should -Contain 'stories[0].priority'
    $paths | Should -Contain 'stories[0].size'
    $paths | Should -Contain 'stories[0].touch'
    $paths | Should -Contain 'stories[1].touch'
  }
  It 'parses a one-story plan and a one-item depends_on list' {
    $r = Get-ApPlanFromComments -Comments @(Cm (PlanBody "stories:`n  - id: s1`n    title: t`n    priority: p0`n    size: l`n    touch: [a.ts]`n    depends_on: [s0]"))
    $r.Errors.Count | Should -Be 0
    $r.Stories.Count | Should -Be 1
    $r.Stories[0].DependsOn | Should -Be @('s0')
  }
  It 'flags an all-blank touch list at parse time' {
    $r = Get-ApPlanFromComments -Comments @(Cm (PlanBody "stories:`n  - {id: s1, title: t, priority: p1, size: s, touch: ['']}"))
    $r.Errors.Path | Should -Contain 'stories[0].touch'
  }
  It 'accepts a scalar touch as a one-item list' {
    $r = Get-ApPlanFromComments -Comments @(Cm (PlanBody "stories:`n  - {id: s1, title: t, priority: p1, size: s, touch: a.ts}"))
    $r.Errors.Count | Should -Be 0
    $r.Stories[0].Touch | Should -Be @('a.ts')
  }
}

Describe 'Read-ApRegistry' {
  It 'reads the valid registry' {
    $r = Read-ApRegistry -Text (Get-Content -Raw "$PSScriptRoot/fixtures/registry/valid.yaml")
    $r.Errors.Count | Should -Be 0
    $r.Features.Keys | Sort-Object | Should -Be @('billing', 'ui')
    $r.Features['billing'].Paths | Should -Be @('src/billing/**')
    $r.Features['ui'].Card | Should -Be 'docs/features/ui.md'
  }
  It 'reads a map keyed by feature id' {
    $r = Read-ApRegistry -Text "features:`n  billing:`n    paths: [src/b/**]`n    card: c.md"
    $r.Features['billing'].Card | Should -Be 'c.md'
  }
  It 'gives one registry error for null text' {
    $r = Read-ApRegistry -Text $null
    $r.Errors.Count | Should -Be 1
    $r.Errors[0].Path | Should -Be 'registry'
    $r.Features.Count | Should -Be 0
  }
  It 'does not throw on broken YAML' {
    $r = Read-ApRegistry -Text (Get-Content -Raw "$PSScriptRoot/fixtures/registry/broken.yaml")
    $r.Errors[0].Path | Should -Be 'registry'
  }
}

Describe 'Test-ApPlan' {
  It 'accepts the valid fixture' {
    $p = Get-ApPlanFromComments -Comments @(Cm (Plan 'valid.md'))
    Test-ApPlan -Plan $p -Registry $script:Reg -RepoFiles @('src/billing/total.ts', 'src/billing/currency/a.ts', 'src/ui/price.tsx', 'docs/x.md') -MaxStories 6 | Should -BeNullOrEmpty
  }
  It 'flags duplicate ids' {
    (Validate @((Story 's1'), (Story 's1'))).Path | Should -Contain 'stories[1].id'
  }
  It 'flags ids not matching s<digits>' {
    (Validate @(Story 'story1')).Path | Should -Contain 'stories[0].id'
  }
  It 'flags depends_on of unknown ids' {
    (Validate @((Story 's1' @{ DependsOn = [string[]]@('s9') }))).Path | Should -Contain 'stories[0].depends_on[0]'
  }
  It 'flags dependency cycles' {
    $e = Validate @((Story 's1' @{ DependsOn = [string[]]@('s2') }), (Story 's2' @{ DependsOn = [string[]]@('s1') }))
    $e.Path | Should -Contain 'stories[0].depends_on'
  }
  It 'flags a self dependency' {
    (Validate @((Story 's1' @{ DependsOn = [string[]]@('s1') }))).Path | Should -Contain 'stories[0].depends_on'
  }
  It 'accepts an existing file and a new file in an existing folder' {
    Validate @((Story 's1' @{ Touch = [string[]]@('src/a.ts', 'src/new.ts') })) | Should -BeNullOrEmpty
  }
  It 'flags a literal whose parent folder does not exist' {
    (Validate @((Story 's1' @{ Touch = [string[]]@('src/a.ts', 'nope/dir/x.ts') }))).Path | Should -Be @('stories[0].touch[1]')
  }
  It 'rejects a literal that is an existing folder' {
    (Validate @((Story 's1' @{ Touch = [string[]]@('src') }))).Path | Should -Be @('stories[0].touch[0]')
  }
  It 'rejects malformed touch entry <p>' -ForEach @(
    @{ p = 'src/billing/' }, @{ p = 'src/**/' }, @{ p = '' }, @{ p = '   ' }, @{ p = '/etc/x' }, @{ p = 'src\a.ts' }, @{ p = '../a.ts' }, @{ p = 'src/../a.ts' }
    @{ p = './src/a.ts' }, @{ p = 'src//a.ts' }, @{ p = 'src/{a,b}.ts' }, @{ p = 'src/?.ts' }, @{ p = 'src/[ab].ts' }, @{ p = 'src/a}.ts' }
  ) {
    (Validate @((Story 's1' @{ Touch = [string[]]@('src/a.ts', $p) }))).Path | Should -Be @('stories[0].touch[1]')
  }
  It 'accepts a new root-level file (F57)' {
    Validate @((Story 's1' @{ Touch = [string[]]@('autopilot-test.md') })) | Should -BeNullOrEmpty
  }
  It 'accepts a glob under an existing folder and root-level globs' {
    Validate @((Story 's1' @{ Touch = [string[]]@('src/*.ts', 'src/**', '**/*.test.*', '*.md') })) | Should -BeNullOrEmpty
  }
  It 'flags a glob whose static prefix folder does not exist' {
    (Validate @((Story 's1' @{ Touch = [string[]]@('nope/**') }))).Path | Should -Be @('stories[0].touch[0]')
  }
  It 'flags unknown feature ids' {
    (Validate @((Story 's1' @{ Features = [string[]]@('billing', 'ghost') }))).Path | Should -Be @('stories[0].features[1]')
  }
  It 'flags too many stories' {
    $e = Validate @((Story 's1'), (Story 's2'), (Story 's3')) -Max 2
    $e.Path | Should -Contain 'stories'
  }
  It 'flags an empty plan' {
    (Validate @()).Path | Should -Contain 'stories'
  }
  It 'treats an empty registry as having no features' {
    (Validate @((Story 's1' @{ Features = [string[]]@('billing') }))  @{ Features = @{} }).Path | Should -Contain 'stories[0].features[0]'
  }
}

Describe 'Test-ApPathOverlap' {
  It 'overlap <a> vs <b>' -ForEach @(
    @{ a = 'src/a.ts';         b = 'src/a.ts';             o = $true }
    @{ a = 'src/a.ts';         b = 'src/b.ts';             o = $false }
    @{ a = 'src/billing/**';   b = 'src/billing/cur/x.ts'; o = $true }
    @{ a = 'src/billing/*.ts'; b = 'src/billing/cur/x.ts'; o = $false }
    @{ a = 'src/billing/**';   b = 'src/bill*/y.ts';       o = $true }
    @{ a = 'src/ui/**';        b = 'src/billing/**';       o = $false }
    @{ a = '**/*.test.*';      b = 'a.test.ts';            o = $true }
    @{ a = '**/__tests__/**';  b = '__tests__/x.ts';       o = $true }
    @{ a = 'src/billing/**';   b = 'src/billing';          o = $true }
    @{ a = '**/*.ts';          b = 'src/x.ts';             o = $true }
    @{ a = '*.md';             b = 'docs/x.md';            o = $false }
    @{ a = 'src/a.ts';         b = 'src/a.tsx';            o = $false }
    @{ a = 'src/billing';      b = 'src/billing/x.ts';     o = $true }
    @{ a = 'src/billing/';     b = 'src/billing/x.ts';     o = $true }
    @{ a = 'src/bill';         b = 'src/billing/x.ts';     o = $false }
  ) {
    Test-ApPathOverlap $a $b | Should -Be $o
    Test-ApPathOverlap $b $a | Should -Be $o
  }
}
