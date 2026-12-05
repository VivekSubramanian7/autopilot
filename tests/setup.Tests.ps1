BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:SavedAp = $env:AUTOPILOT_HOME
  function script:Res([int]$Code, [string]$Out = '', [string]$Err = '') { [pscustomobject]@{ ExitCode = $Code; StdOut = $Out; StdErr = $Err } }
  function script:StepById([string]$Id) { Get-ApSetupSteps | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
  function script:FakeStep([int]$Number, [string]$Id) {
    @{ Id = $Id; Number = $Number; Title = "Step $Number"; Why = 'w'; Check = { $false }; Do = { }; Verify = { $true }
      HelpSection = 'h'; NeedsClaude = $false; Platforms = @('macos', 'windows') }
  }
  $script:RealDefaults = InModuleScope Autopilot { Get-ApPlatformDefaults }
  function script:Defaults([hashtable]$Over = @{}) {
    $d = $script:RealDefaults.Clone()
    foreach ($k in $Over.Keys) { $d[$k] = $Over[$k] }
    $d
  }
}
AfterAll {
  if ($null -eq $script:SavedAp) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:SavedAp }
}

Describe 'setup steps' {
  BeforeEach { $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }

  It 'Get-ApSetupSteps on macOS returns steps 3-10 in order, each with Why and HelpSection, and 06 is Docker host' -Skip:(-not $IsMacOS) {
    $steps = @(Get-ApSetupSteps)
    @($steps | ForEach-Object Number) | Should -Be @(3, 4, 5, 6, 7, 8, 9, 10)
    foreach ($s in $steps) {
      $s.Why | Should -Not -BeNullOrEmpty
      $s.HelpSection | Should -Not -BeNullOrEmpty
      $s.HelpSection | Should -BeLike "*$((Get-ApPlatformDefaults).HelpDoc)*"
      $s.Platforms | Should -Be @('macos', 'windows')
      foreach ($k in 'Check', 'Do', 'Verify') { $s[$k] | Should -BeOfType [scriptblock] }
    }
    ($steps | Where-Object Number -eq 6).Title | Should -Be 'Docker host'
  }

  It 'Select-ApPlatformSteps leaves out a step for another platform and orders by Number (pre-flight F62)' {
    $win = FakeStep 4 'win-only'; $win.Platforms = @('windows')
    $out = @(Select-ApPlatformSteps -Steps @((FakeStep 5 'b'), $win, (FakeStep 3 'a')) -Platform macos)
    @($out | ForEach-Object Id) | Should -Be @('a', 'b')
  }

  It 'no step file names launchd jobs, launchctl, FileVault or macOS (pre-flight F43)' {
    $files = @(Get-ChildItem "$PSScriptRoot/../lib/steps" -Filter *.ps1 -File)
    $files.Count | Should -Be 8
    $files | Select-String -CaseSensitive -SimpleMatch -Pattern 'dev.autopilot', 'launchctl', 'FileVault', 'macOS' | Should -BeNullOrEmpty
  }
}

Describe 'step 03: tools' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    Mock Write-Host -ModuleName Autopilot { }
    Mock Get-ApPlatformDefaults -ModuleName Autopilot { Defaults @{ RequiredTools = @('git', 'claude', 'rg'); AgentShellTool = '/bin/sh' } }
  }
  It 'Check is true when every version command succeeds' {
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 0 '1.0' }
    & (StepById 'user-tools').Check | Should -BeTrue
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'rg' -and $Arguments -contains '--version' }
  }
  It 'a missing machine-wide tool tells the user to run the one line as an admin user and fails, never installing it' {
    Mock Invoke-ApExternal -ModuleName Autopilot { if ($Name -eq 'rg') { throw 'not found' } else { Res 0 '1.0' } }
    Mock Invoke-ApInteractive -ModuleName Autopilot { 0 }
    $s = StepById 'user-tools'
    & $s.Check | Should -BeFalse
    { & $s.Do } | Should -Throw '*rg*'
    Should -Invoke Write-Host -ModuleName Autopilot -ParameterFilter { "$Object" -like '*run the one line once more as an admin user*' }
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 0
  }
  It 'a missing claude runs the native installer through Invoke-ApInteractive (pre-flight F42)' {
    Mock Invoke-ApExternal -ModuleName Autopilot { if ($Name -like '*claude') { throw 'not found' } else { Res 0 '1.0' } }
    Mock Invoke-ApInteractive -ModuleName Autopilot { 0 }
    { & (StepById 'user-tools').Do } | Should -Throw '*claude*'
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 1 -ParameterFilter {
      $Name -eq '/bin/zsh' -and ($Arguments -join ' ') -eq '-c curl -fsSL https://claude.ai/install.sh | bash'
    }
  }
}

Describe 'platform keys the steps need' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    Mock Write-Host -ModuleName Autopilot { }
    Mock Invoke-ApInteractive -ModuleName Autopilot { 0 }
  }
  It 'step 03 throws a plain message when the platform layer has no ClaudeInstaller' {
    $d = Defaults @{ RequiredTools = @('claude') }; $d.Remove('ClaudeInstaller'); $script:noKey = $d
    Mock Get-ApPlatformDefaults -ModuleName Autopilot { $script:noKey }
    Mock Invoke-ApExternal -ModuleName Autopilot { throw 'not found' }
    { & (StepById 'user-tools').Do } | Should -Throw '*platform layer does not provide ClaudeInstaller*'
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 0
  }
  It 'step 05 throws a plain message when the platform layer has no ClaudeTokenStore' {
    $d = Defaults @{ UseSetupToken = $true }; $d.Remove('ClaudeTokenStore'); $script:noKey = $d
    Mock Get-ApPlatformDefaults -ModuleName Autopilot { $script:noKey }
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 0 }
    { & (StepById 'claude').Do } | Should -Throw '*platform layer does not provide ClaudeTokenStore*'
  }
}

Describe 'step 04: GitHub sign-in' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:pat = 'github_pat_' + ('A1b2C3' * 8)
    $script:loggedIn = $false
    Mock Read-ApSecret -ModuleName Autopilot { ConvertTo-SecureString -String $script:pat -AsPlainText -Force }
    Mock Open-ApBrowser -ModuleName Autopilot { }
    Mock Invoke-ApExternal -ModuleName Autopilot {
      $a = $Arguments -join ' '
      if ($a -eq 'auth login --with-token') { $script:loggedIn = $true; return (Res 0) }
      if ($a -like 'auth status*') { return (Res $(if ($script:loggedIn) { 0 } else { 1 }) '' 'not logged in') }
      Res 0
    }
  }
  AfterEach { try { Stop-Transcript | Out-Null } catch { } }

  It 'the PAT reaches gh only via -InputText and never the screen or the transcript' {
    Mock Get-ApSetupSteps -ModuleName Autopilot { @(StepById 'github') }
    # Pass-through, so the transcript is checked as written: a leak cannot hide behind the final redaction.
    Mock Protect-ApText -ModuleName Autopilot { [string]$Text }
    $out = @(Invoke-ApSetup 6>&1)
    $out | Where-Object { $_ -is [int] } | Should -Be 0
    $hostText = ($out | Where-Object { $_ -isnot [int] } | ForEach-Object { "$_" }) -join "`n"
    $hostText | Should -Match 'Pull requests'   # the host output was captured
    $hostText | Should -Not -Match ([regex]::Escape($script:pat))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter {
      $Name -eq 'gh' -and ($Arguments -join ' ') -eq 'auth login --with-token' -and $InputText -ceq $script:pat
    }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { ($Arguments -join ' ') -like "*$script:pat*" }
    Should -Invoke Open-ApBrowser -ModuleName Autopilot -Times 1 -ParameterFilter { $Url -eq 'https://github.com/settings/personal-access-tokens/new' }
    $logs = @(Get-ChildItem (Join-Path $env:AUTOPILOT_HOME 'logs') -Filter 'setup-*.log')
    $logs.Count | Should -Be 1
    $text = Get-Content -Raw -LiteralPath $logs[0].FullName
    $text | Should -Match 'Pull requests'   # the transcript did capture the step's output
    $text | Should -Not -Match ([regex]::Escape($script:pat))
    $text | Should -Not -Match 'REDACTED'   # nothing needed redacting
    Test-ApContainsSecret $text | Should -BeFalse
    { Stop-Transcript } | Should -Throw   # no transcript left running
  }
  It 'prints the exact permission list, plus Administration only with protect_main_on_github' {
    Mock Write-Host -ModuleName Autopilot { }
    & (StepById 'github').Do
    foreach ($p in 'Contents', 'Issues', 'Pull requests', 'Actions', 'Commit statuses', 'Workflows') {
      Should -Invoke Write-Host -ModuleName Autopilot -ParameterFilter { "$Object" -like "*$p*" }
    }
    Should -Invoke Write-Host -ModuleName Autopilot -Times 0 -ParameterFilter { "$Object" -like '*Read and write: Administration*' }
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $env:AUTOPILOT_HOME 'config.yaml') -Value "version: 1`nenforcement:`n  protect_main_on_github: true`n"
    & (StepById 'github').Do
    Should -Invoke Write-Host -ModuleName Autopilot -Times 1 -ParameterFilter { "$Object" -like '*Read and write: Administration*' }
  }
  It 'verifies with gh repo view for each configured repo' {
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $env:AUTOPILOT_HOME 'config.yaml') -Value "version: 1`nrepos:`n  - name: me/one`n  - name: me/two`n"
    & (StepById 'github').Verify | Should -BeTrue
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter { ($Arguments -join ' ') -like 'repo view me/one*' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter { ($Arguments -join ' ') -like 'repo view me/two*' }
  }
}

Describe 'step 05: Claude sign-in' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    Mock Write-Host -ModuleName Autopilot { }
    Mock Get-ApPlatformDefaults -ModuleName Autopilot { Defaults @{ UseSetupToken = $true } }
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 1 '' 'not signed in' }
    Mock Invoke-ApInteractive -ModuleName Autopilot { 0 }
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot { @{ CLAUDE_CODE_OAUTH_TOKEN = 'x' } }
  }
  It 'with the setup-token fallback runs claude setup-token and security through Invoke-ApInteractive only (pre-flight F6, F42)' {
    & (StepById 'claude').Do
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 1 -ParameterFilter { $Name -eq 'claude' -and ($Arguments -join ' ') -eq 'auth login' }
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 1 -ParameterFilter { $Name -eq 'claude' -and ($Arguments -join ' ') -eq 'setup-token' }
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 1 -ParameterFilter { $Name -eq 'security' -and $Arguments[0] -eq 'add-generic-password' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'security' -or $Arguments -contains 'setup-token' }
  }
  It 'the security call ends with -w and no argument holds a token' {
    & (StepById 'claude').Do
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 1 -ParameterFilter {
      $Name -eq 'security' -and $Arguments[-1] -ceq '-w' -and @($Arguments | Where-Object { $_ -ceq '-w' }).Count -eq 1 -and
      $Arguments -contains '-U' -and @($Arguments | Where-Object { Test-ApContainsSecret $_ }).Count -eq 0
    }
  }
  It 'without the fallback runs only the sign-in' {
    Mock Get-ApPlatformDefaults -ModuleName Autopilot { Defaults @{ UseSetupToken = $false } }
    & (StepById 'claude').Do
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 1
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -eq 'security' -or $Arguments -contains 'setup-token' }
  }
  It 'Verify needs the status command and, with the fallback, Get-ApClaudeAuthEnv' {
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 0 'signed in' }
    & (StepById 'claude').Verify | Should -BeTrue
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'claude' -and ($Arguments -join ' ') -eq 'auth status' }
    Mock Get-ApClaudeAuthEnv -ModuleName Autopilot { throw 'no token' }
    & (StepById 'claude').Verify | Should -BeFalse
  }
}

Describe 'step 06: Docker host' {
  BeforeEach { $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); Mock Write-Host -ModuleName Autopilot { } }
  It 'not OK: Do calls Start-ApDockerHost once with the platform default workspace before the config exists' {
    Mock Test-ApDockerHost -ModuleName Autopilot { @{ Ok = $false; AutoStart = $false; Detail = 'down' } }
    Mock Start-ApDockerHost -ModuleName Autopilot { }
    $s = StepById 'docker-host'
    & $s.Check | Should -BeFalse
    & $s.Do
    $ws = (InModuleScope Autopilot { Get-ApPlatformPaths }).DefaultWorkspace
    Should -Invoke Start-ApDockerHost -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Workspace -eq $ws }
  }
  It 'Check needs Ok and AutoStart' {
    Mock Test-ApDockerHost -ModuleName Autopilot { @{ Ok = $true; AutoStart = $false; Detail = '' } }
    & (StepById 'docker-host').Check | Should -BeFalse
    Mock Test-ApDockerHost -ModuleName Autopilot { @{ Ok = $true; AutoStart = $true; Detail = '' } }
    & (StepById 'docker-host').Check | Should -BeTrue
  }
}

Describe 'step 07: Always on' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    Mock Write-Host -ModuleName Autopilot { }
    Mock Read-Host -ModuleName Autopilot { '' }
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 0 }
    Mock Invoke-ApInteractive -ModuleName Autopilot { 0 }
  }
  It 'all three booleans true: Check is true, and the guide is still shown (pre-flight F44)' {
    Mock Get-ApAlwaysOnStatus -ModuleName Autopilot { @{ SleepNever = $true; AutoRestart = $true; FastUserSwitching = $true; AdminCommand = 'ADMIN-CMD'; GuideText = 'GUIDE-TEXT' } }
    & (StepById 'always-on').Check | Should -BeTrue
    Should -Invoke Write-Host -ModuleName Autopilot -ParameterFilter { "$Object" -like '*GUIDE-TEXT*' }
  }
  It 'SleepNever false: the AdminCommand is printed and nothing runs sudo' {
    Mock Get-ApAlwaysOnStatus -ModuleName Autopilot { @{ SleepNever = $false; AutoRestart = $true; FastUserSwitching = $true; AdminCommand = 'sudo fix-it'; GuideText = 'GUIDE-TEXT' } }
    $s = StepById 'always-on'
    & $s.Check | Should -BeFalse
    & $s.Do
    Should -Invoke Write-Host -ModuleName Autopilot -ParameterFilter { "$Object" -like '*sudo fix-it*' }
    Should -Invoke Read-Host -ModuleName Autopilot -Times 1
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -like '*sudo*' }
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 0 -ParameterFilter { $Name -like '*sudo*' }
    & $s.Verify | Should -BeFalse
  }
}

Describe 'step 08: Config' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    $script:cfg = Join-Path $env:AUTOPILOT_HOME 'config.yaml'
    Mock Write-Host -ModuleName Autopilot { }
    Mock Test-ApConfigOnline -ModuleName Autopilot { @() }
    Mock Test-ApPlatformConfig -ModuleName Autopilot { @() }
    Mock Invoke-ApEditFile -ModuleName Autopilot { }
  }
  It 'copies the template when missing and opens it in the editor' {
    Remove-Item -LiteralPath $script:cfg -ErrorAction SilentlyContinue
    & (StepById 'config').Do
    Test-Path -LiteralPath $script:cfg | Should -BeTrue
    (Get-Content -Raw -LiteralPath $script:cfg) | Should -BeExactly (Get-Content -Raw -LiteralPath "$PSScriptRoot/../templates/config.yaml")
    Should -Invoke Invoke-ApEditFile -ModuleName Autopilot -Times 1 -ParameterFilter { $Path -eq $script:cfg }
  }
  It 'Verify fails with a plain message when reviewers is empty, and passes with one reviewer' {
    Set-Content -LiteralPath $script:cfg -Value "version: 1`nrepos:`n  - name: me/app`nreviewers: []`n"
    $s = StepById 'config'
    { & $s.Verify } | Should -Throw '*at least one GitHub login under reviewers*'
    & $s.Check | Should -BeFalse
    Set-Content -LiteralPath $script:cfg -Value "version: 1`nrepos:`n  - name: me/app`nreviewers: [me]`n"
    & $s.Verify | Should -BeTrue
    & $s.Check | Should -BeTrue
    Should -Invoke Test-ApConfigOnline -ModuleName Autopilot
    Should -Invoke Test-ApPlatformConfig -ModuleName Autopilot
  }
  It 'Verify fails on an error from any of the three checks, but not on a warning' {
    Set-Content -LiteralPath $script:cfg -Value "version: 1`nrepos:`n  - name: me/app`nreviewers: [me]`n"
    Mock Test-ApPlatformConfig -ModuleName Autopilot { @(@{ Level = 'warning'; Path = 'x'; Message = 'just a warning' }) }
    & (StepById 'config').Verify | Should -BeTrue
    Mock Test-ApPlatformConfig -ModuleName Autopilot { @(@{ Level = 'error'; Path = 'schedule.timezone'; Message = 'wrong zone' }) }
    { & (StepById 'config').Verify } | Should -Throw '*schedule.timezone*'
  }
}

Describe 'steps 09 and 10' {
  BeforeEach { $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); Mock Write-Host -ModuleName Autopilot { } }
  It '09 runs Invoke-ApApply and fails when it does not return 0' {
    Mock Invoke-ApApply -ModuleName Autopilot { 0 }
    & (StepById 'apply').Do
    Should -Invoke Invoke-ApApply -ModuleName Autopilot -Times 1
    Mock Invoke-ApApply -ModuleName Autopilot { 1 }
    { & (StepById 'apply').Do } | Should -Throw '*apply*'
  }
  It '10 offers autopilot test and prints the command for Later' {
    Mock Read-ApChoice -ModuleName Autopilot { 'Later' }
    & (StepById 'test-offer').Do
    Should -Invoke Read-ApChoice -ModuleName Autopilot -ParameterFilter { $Options -contains 'Run test now' -and $Options -contains 'Later' }
    Should -Invoke Write-Host -ModuleName Autopilot -ParameterFilter { "$Object" -like '*autopilot test*' }
  }
}

Describe 'Invoke-ApSetup' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    Mock Write-Host -ModuleName Autopilot { }
    Mock Get-ApSetupSteps -ModuleName Autopilot { @((FakeStep 3 'user-tools'), (FakeStep 4 'github'), (FakeStep 5 'claude'), (FakeStep 6 'docker-host'), (FakeStep 7 'always-on')) }
  }
  AfterEach { try { Stop-Transcript | Out-Null } catch { } }

  It 'passes -ClaudeAvailable to step 06 after step 05 is done, and not to steps 03-05 (pre-flight F68)' {
    Mock Invoke-ApStep -ModuleName Autopilot { 'done' }
    Invoke-ApSetup | Should -Be 0
    Should -Invoke Invoke-ApStep -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Step.Number -eq 6 -and $ClaudeAvailable }
    Should -Invoke Invoke-ApStep -ModuleName Autopilot -Times 0 -ParameterFilter { $Step.Number -le 5 -and $ClaudeAvailable }
  }
  It 'also passes -ClaudeAvailable after step 05 is skipped-already, but not after the user skipped it' {
    Mock Invoke-ApStep -ModuleName Autopilot { if ($Step.Number -eq 5) { 'skipped-already' } else { 'done' } }
    Invoke-ApSetup | Out-Null
    Should -Invoke Invoke-ApStep -ModuleName Autopilot -Times 1 -ParameterFilter { $Step.Number -eq 6 -and $ClaudeAvailable }
    Mock Invoke-ApStep -ModuleName Autopilot { if ($Step.Number -eq 5) { 'skipped-by-user' } else { 'done' } }
    Invoke-ApSetup | Out-Null
    Should -Invoke Invoke-ApStep -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Step.Number -eq 6 -and $ClaudeAvailable }
  }
  It 'stops at the first failed step and returns 1' {
    Mock Invoke-ApStep -ModuleName Autopilot { if ($Step.Number -eq 4) { 'failed' } else { 'done' } }
    Invoke-ApSetup | Should -Be 1
    Should -Invoke Invoke-ApStep -ModuleName Autopilot -Times 2 -Exactly
    Should -Invoke Invoke-ApStep -ModuleName Autopilot -Times 0 -ParameterFilter { $Step.Number -ge 5 }
  }
  It 'records skipped-by-user in state skippedSteps and clears it once the step is done' {
    Mock Invoke-ApStep -ModuleName Autopilot { if ($Step.Number -eq 6) { 'skipped-by-user' } else { 'done' } }
    Invoke-ApSetup | Should -Be 0
    @((Read-ApState).skippedSteps) | Should -Be @('docker-host')
    Invoke-ApSetup | Out-Null
    @((Read-ApState).skippedSteps) | Should -Be @('docker-host')
    Mock Invoke-ApStep -ModuleName Autopilot { 'done' }
    Invoke-ApSetup | Out-Null
    @((Read-ApState).skippedSteps).Count | Should -Be 0
  }
  It 'writes a redacted transcript under Logs and leaves no transcript running' {
    $script:tok = 'ghp_' + ('z' * 36)
    Mock Get-ApSetupSteps -ModuleName Autopilot { @(@{ Id = 'x'; Number = 3; Title = 'X'; Why = 'w'; Check = { $true }; Do = { }; Verify = { $true }; HelpSection = 'h'; Platforms = @('macos', 'windows') }) }
    Mock Invoke-ApStep -ModuleName Autopilot { Microsoft.PowerShell.Utility\Write-Host "leaked $script:tok"; 'done' }
    # M6: the information stream is captured, so the fake token never reaches the test run's own console.
    $rc = Invoke-ApSetup 6>$null
    $rc | Should -Be 0
    $log = @(Get-ChildItem (Join-Path $env:AUTOPILOT_HOME 'logs') -Filter 'setup-*.log')
    $log.Count | Should -Be 1
    $log[0].Name | Should -Match '^setup-\d{8}-\d{6}\.log$'
    $text = Get-Content -Raw -LiteralPath $log[0].FullName
    $text | Should -Match 'leaked \[REDACTED\]'
    Test-ApContainsSecret $text | Should -BeFalse
    { Stop-Transcript } | Should -Throw
  }
}

Describe 'autopilot setup command' {
  It 'Invoke-ApCli setup runs Invoke-ApSetup and returns its code' {
    Mock Invoke-ApSetup -ModuleName Autopilot { 0 }
    Invoke-ApCli -Command setup -Arguments @() | Should -Be 0
    Should -Invoke Invoke-ApSetup -ModuleName Autopilot -Times 1
  }
  It 'rejects arguments' {
    Mock Invoke-ApSetup -ModuleName Autopilot { 0 }
    Invoke-ApCli -Command setup -Arguments @('--x') 2>$null | Should -Be 1
    Should -Invoke Invoke-ApSetup -ModuleName Autopilot -Times 0
  }
}
