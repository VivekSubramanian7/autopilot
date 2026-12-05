BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:New-TestStep([hashtable]$Over = @{}) {
    $s = @{
      Id = 'git-config'; Number = 3; Title = 'Set up git'; Why = 'so commits work'
      Check = { $false }; Do = { }; Verify = { $true }; HelpSection = 'Run git config by hand.'; NeedsClaude = $false
      Platforms = @('macos', 'windows')
    }
    foreach ($k in $Over.Keys) { $s[$k] = $Over[$k] }
    $s
  }
  function script:Setup-Mocks {
    $script:doCalls = 0
    Mock Write-ApStepResult -ModuleName Autopilot -MockWith { }
    Mock Write-Host -ModuleName Autopilot -MockWith { }
    Mock Invoke-ApClaudeHelp -ModuleName Autopilot -MockWith { }
    Mock Get-ApDoctorText -ModuleName Autopilot -MockWith { 'doctor says: ✗ The Docker host runs' }
    Mock Get-ApPaths -ModuleName Autopilot -MockWith { @{ Temp = $script:tmp } }
  }
}

Describe 'Invoke-ApStep' {
  BeforeEach { $script:tmp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:tmp | Out-Null; Setup-Mocks }

  It 'returns skipped-already when Check is true, without calling Do' {
    $script:doCalls = 0
    $s = New-TestStep @{ Check = { $true }; Do = { $script:doCalls++ } }
    $r = Invoke-ApStep -Step $s
    $r | Should -Be 'skipped-already'
    @($r).Count | Should -Be 1
    $script:doCalls | Should -Be 0
  }
  It 'skips a step not for this platform without calling Check or Do' {
    $script:checkCalls = 0
    $s = New-TestStep @{ Platforms = @('nonexistent-os'); Check = { $script:checkCalls++; $true }; Do = { $script:doCalls++ } }
    Invoke-ApStep -Step $s | Should -Be 'skipped-already'
    $script:checkCalls | Should -Be 0
    Should -Invoke Write-ApStepResult -ModuleName Autopilot -ParameterFilter { $Message -like '*not needed on this computer*' }
  }
  It 'returns done when Do succeeds and Verify is true' {
    $script:doCalls = 0
    $s = New-TestStep @{ Do = { $script:doCalls++ } }
    Invoke-ApStep -Step $s | Should -Be 'done'
    $script:doCalls | Should -Be 1
    Should -Invoke Write-ApStepResult -ModuleName Autopilot -ParameterFilter { $Ok }
  }
  It 'shows a cross, never a tick, when Verify is false' {
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { 'Skip' }
    $s = New-TestStep @{ Verify = { $false } }
    Invoke-ApStep -Step $s | Should -Be 'skipped-by-user'
    Should -Invoke Write-ApStepResult -ModuleName Autopilot -ParameterFilter { -not $Ok } -Times 1
    Should -Invoke Write-ApStepResult -ModuleName Autopilot -ParameterFilter { $Ok } -Times 0
  }
  It 'retries after Do throws and ends done' {
    $script:doCalls = 0
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { 'Retry' }
    $s = New-TestStep @{ Do = { $script:doCalls++; if ($script:doCalls -eq 1) { throw 'boom' } } }
    Invoke-ApStep -Step $s | Should -Be 'done'
    $script:doCalls | Should -Be 2
  }
  It 'offers Ask Claude only with -ClaudeAvailable, otherwise shows HelpSection' {
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { 'Skip' }
    $s = New-TestStep @{ Do = { throw 'boom' } }
    Invoke-ApStep -Step $s | Should -Be 'skipped-by-user'
    Should -Invoke Read-ApChoice -ModuleName Autopilot -ParameterFilter { $Options -notcontains 'Ask Claude' }
    Should -Invoke Write-Host -ModuleName Autopilot -ParameterFilter { "$Object" -like '*Run git config by hand.*' }
    Invoke-ApStep -Step $s -ClaudeAvailable | Should -Be 'skipped-by-user'
    Should -Invoke Read-ApChoice -ModuleName Autopilot -ParameterFilter { $Options -contains 'Ask Claude' } -Times 1
  }
  It 'runs Claude help with a context file when Ask Claude is chosen, then offers the menu again' {
    $script:n = 0
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { $script:n++; if ($script:n -eq 1) { 'Ask Claude' } else { 'Skip' } }
    $script:doCalls = 0
    $s = New-TestStep @{ Do = { $script:doCalls++; throw 'boom' } }
    Invoke-ApStep -Step $s -ClaudeAvailable | Should -Be 'skipped-by-user'
    $script:doCalls | Should -Be 1
    Should -Invoke Invoke-ApClaudeHelp -ModuleName Autopilot -Times 1 -ParameterFilter { Test-Path -LiteralPath $ContextPath }
  }
  It 'puts the doctor output into the help context' {
    $script:n = 0
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { $script:n++; if ($script:n -eq 1) { 'Ask Claude' } else { 'Skip' } }
    Mock Invoke-ApClaudeHelp -ModuleName Autopilot -MockWith { $script:helpText = [IO.File]::ReadAllText($ContextPath) }
    Invoke-ApStep -Step (New-TestStep @{ Do = { throw 'boom' } }) -ClaudeAvailable | Should -Be 'skipped-by-user'
    Should -Invoke Get-ApDoctorText -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Quick }
    $script:helpText | Should -Match '(?ms)## Doctor output\s+doctor says: ✗ The Docker host runs'
  }
  It 'still starts Claude help when doctor itself fails (empty doctor output)' {
    $script:n = 0
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { $script:n++; if ($script:n -eq 1) { 'Ask Claude' } else { 'Skip' } }
    Mock Get-ApDoctorText -ModuleName Autopilot -MockWith { throw 'doctor broke' }
    Mock Invoke-ApClaudeHelp -ModuleName Autopilot -MockWith { $script:helpText = [IO.File]::ReadAllText($ContextPath) }
    Invoke-ApStep -Step (New-TestStep @{ Do = { throw 'boom' } }) -ClaudeAvailable | Should -Be 'skipped-by-user'
    Should -Invoke Invoke-ApClaudeHelp -ModuleName Autopilot -Times 1 -Exactly
    $script:helpText | Should -Match '(?s)## Doctor output\s*$'
  }
  It 'returns to the menu when Ask Claude itself fails' {
    $script:n = 0
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { $script:n++; if ($script:n -eq 1) { 'Ask Claude' } else { 'Skip' } }
    Mock Invoke-ApClaudeHelp -ModuleName Autopilot -MockWith { throw 'claude: command not found' }
    Invoke-ApStep -Step (New-TestStep @{ Do = { throw 'boom' } }) -ClaudeAvailable | Should -Be 'skipped-by-user'
    Should -Invoke Read-ApChoice -ModuleName Autopilot -Times 2
  }
  It 'returns failed for Quit' {
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { 'Quit' }
    Invoke-ApStep -Step (New-TestStep @{ Do = { throw 'x' } }) | Should -Be 'failed'
  }
  It 'returns failed when the choice cannot be answered' {
    Mock Read-ApChoice -ModuleName Autopilot -MockWith { $null }
    Invoke-ApStep -Step (New-TestStep @{ Do = { throw 'x' } }) | Should -Be 'failed'
  }
}

Describe 'New-ApHelpContext' {
  BeforeEach { $script:tmp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:tmp | Out-Null; Setup-Mocks }
  It 'writes a redacted markdown file in the temp dir, unique per call' {
    $tok = 'ghp_' + ('a' * 36)
    $s = New-TestStep
    $p1 = New-ApHelpContext -Step $s -ErrorText "failed with $tok" -DoctorText "doctor $tok"
    $p2 = New-ApHelpContext -Step $s -ErrorText 'e' -DoctorText 'd'
    $p1 | Should -Not -Be $p2
    (Split-Path -Parent $p1) | Should -Be $script:tmp
    $p1 | Should -BeLike '*.md'
    $t = Get-Content -Raw -LiteralPath $p1
    $t | Should -Not -Match 'ghp_'
    $t | Should -Match 'REDACTED'
    $t | Should -Match 'git-config'
    $t | Should -Match 'Set up git'
    $t | Should -Match 'so commits work'
    $t | Should -Match 'Run git config by hand'
  }
}

Describe 'Invoke-ApClaudeHelp' {
  It 'runs claude interactively with the context path and platform' {
    Mock Invoke-ApInteractive -ModuleName Autopilot -MockWith { 0 }
    $plat = Get-ApPlatform
    Invoke-ApClaudeHelp -ContextPath '/tmp/ctx.md'
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -ParameterFilter {
      $Name -eq 'claude' -and ($Arguments -join ' ') -like "*Read /tmp/ctx.md. Help me fix this autopilot setup step on this computer ($plat). Explain before running commands.*"
    }
  }
}

Describe 'Read-ApChoice' {
  BeforeEach { Mock Write-Host -ModuleName Autopilot -MockWith { } }
  It 'returns the chosen option' {
    Mock Test-ApInputRedirected -ModuleName Autopilot -MockWith { $false }
    Mock Read-Host -ModuleName Autopilot -MockWith { '2' }
    Read-ApChoice -Options @('A', 'B') | Should -Be 'B'
  }
  It 'asks again after an invalid answer' {
    $script:answers = [System.Collections.Queue]::new(@('x', '', '5', '1'))
    Mock Test-ApInputRedirected -ModuleName Autopilot -MockWith { $false }
    Mock Read-Host -ModuleName Autopilot -MockWith { $script:answers.Dequeue() }
    Read-ApChoice -Options @('A', 'B') | Should -Be 'A'
    Should -Invoke Read-Host -ModuleName Autopilot -Times 4
  }
  It 'returns null when input is redirected' {
    Mock Test-ApInputRedirected -ModuleName Autopilot -MockWith { $true }
    Mock Read-Host -ModuleName Autopilot -MockWith { '1' }
    Read-ApChoice -Options @('A', 'B') | Should -BeNullOrEmpty
    Should -Invoke Read-Host -ModuleName Autopilot -Times 0
  }
  It 'returns null at end of input' {
    Mock Test-ApInputRedirected -ModuleName Autopilot -MockWith { $false }
    Mock Read-Host -ModuleName Autopilot -MockWith { $null }
    Read-ApChoice -Options @('A', 'B') | Should -BeNullOrEmpty
  }
}
