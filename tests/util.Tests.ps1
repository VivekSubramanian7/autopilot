BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }

Describe 'ConvertFrom-ApDuration' {
  It 'parses 15m, 2h and 7d' {
    ConvertFrom-ApDuration '15m' | Should -Be ([TimeSpan]::FromMinutes(15))
    ConvertFrom-ApDuration '2h' | Should -Be ([TimeSpan]::FromHours(2))
    ConvertFrom-ApDuration '7d' | Should -Be ([TimeSpan]::FromDays(7))
  }
  It 'rejects 15 and 1w' {
    { ConvertFrom-ApDuration '15' } | Should -Throw
    { ConvertFrom-ApDuration '1w' } | Should -Throw
  }
}

Describe 'Merge-ApHashtable' {
  BeforeAll { Import-Module powershell-yaml }
  It 'deep merges nested jobs' {
    $m = Merge-ApHashtable -Base @{ jobs=@{ fix_ci=@{on=$true}; review_prs=@{on=$true} } } -Override @{ jobs=@{ review_prs=@{on=$false} } }
    $m.jobs.fix_ci.on | Should -BeTrue
    $m.jobs.review_prs.on | Should -BeFalse
  }
  It 'keeps base arrays intact: one item stays an array, none stays empty' {
    $m = Merge-ApHashtable -Base @{ one = @('main'); none = @() } -Override @{}
    , $m.one | Should -BeOfType [object[]]
    $m.one | Should -Be @('main')
    , $m.none | Should -BeOfType [object[]]
    $m.none.Count | Should -Be 0
  }
  It 'replaces arrays' { (Merge-ApHashtable -Base @{a=@(1,2)} -Override @{a=@(3)}).a | Should -Be @(3) }
  It 'deep merges ordered YAML maps' {   # pre-flight F10
    $b = ConvertFrom-Yaml "jobs:`n  fix_ci: { on: true }`n  review_prs: { on: true }`n" -Ordered
    $o = ConvertFrom-Yaml "jobs:`n  review_prs: { on: false }`n" -Ordered
    $m = Merge-ApHashtable -Base $b -Override $o
    $m.jobs.fix_ci.on | Should -BeTrue
    $m.jobs.review_prs.on | Should -BeFalse
  }
  It 'does not mutate its inputs' {
    $b = @{ a=@{ x=1 } }
    $null = Merge-ApHashtable -Base $b -Override @{ a=@{ x=2; y=3 } }
    $b.a.x | Should -Be 1
    $b.a.Contains('y') | Should -BeFalse
  }
}

Describe 'secret detection and redaction' {
  It 'detects and redacts <_>' -ForEach @(
    'ghp_abcdefghijklmnopqrstuvwx','gho_abcdefghijklmnopqrstuvwx','ghs_abcdefghijklmnopqrstuvwx','github_pat_11ABCDEFG0abcdefghijklmnop','sk-ant-api03-abcdefghijklmnopqrstu','Bearer abcdefghijklmnopqrstuvwxyz'   # gho_/ghs_ added (pre-flight F55)
  ) {
    Test-ApContainsSecret "x $_ y" | Should -BeTrue
    Protect-ApText "x $_ y" | Should -Be 'x [REDACTED] y'
  }
  It 'leaves normal text alone' {
    Test-ApContainsSecret 'run npm test before pushing' | Should -BeFalse
    Protect-ApText 'run npm test before pushing' | Should -Be 'run npm test before pushing'
  }
  It 'passes null and empty through as an empty string' {
    Protect-ApText $null | Should -Be ''
    Test-ApContainsSecret '' | Should -BeFalse
  }
}

Describe 'ConvertTo-ApPrintable' {
  It 'escapes C0, DEL and C1 controls and keeps the rest' {
    ConvertTo-ApPrintable "a$([char]27)[31mb`n`t$([char]0x7f)$([char]0x9b)é" | Should -BeExactly 'a\x1b[31mb\x0a\x09\x7f\x9bé'
  }
  It 'returns an empty string for null' { ConvertTo-ApPrintable $null | Should -BeExactly '' }
}
