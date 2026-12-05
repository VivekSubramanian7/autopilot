BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:Golden = Join-Path $PSScriptRoot 'golden'
  $script:Fix = Join-Path $PSScriptRoot 'fixtures/macos'
  $script:SavedHome = $env:HOME; $script:SavedAp = $env:AUTOPILOT_HOME; $script:SavedEditor = $env:EDITOR
  $env:HOME = '/Users/agent'; $env:AUTOPILOT_HOME = '/Users/agent/.autopilot'
  function script:Res([int]$Code, [string]$Out = '', [string]$Err = '') { [pscustomobject]@{ ExitCode = $Code; StdOut = $Out; StdErr = $Err } }
  function script:Fixture([string]$Name) { [IO.File]::ReadAllText((Join-Path $script:Fix $Name)) }
}
AfterAll {
  $env:HOME = $script:SavedHome
  if ($null -eq $script:SavedAp) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:SavedAp }
  if ($null -eq $script:SavedEditor) { Remove-Item Env:EDITOR -ErrorAction SilentlyContinue } else { $env:EDITOR = $script:SavedEditor }
}

Describe 'Get-ApColimaPlistText' -Skip:(-not $IsMacOS) {
  It 'matches the golden file and passes plutil -lint' {
    $text = Get-ApColimaPlistText -Workspace /Users/agent/agent/repos -ColimaPath /opt/homebrew/bin/colima
    $text | Should -BeExactly ([IO.File]::ReadAllText((Join-Path $script:Golden 'launchd-colima.plist')))
    $text | Should -Match '(?s)<string>start</string>\s*<string>-f</string>\s*<string>--vm-type</string>\s*<string>vz</string>'
    $text | Should -Match '<key>KeepAlive</key>'
    $out = Join-Path $TestDrive 'c.plist'; [IO.File]::WriteAllText($out, $text)
    $lint = & plutil -lint $out
    $LASTEXITCODE | Should -Be 0 -Because "$lint"
  }
  It 'defaults the colima path to the brew prefix only when -ColimaPath is absent' {
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 0 "/usr/local`n" }
    (Get-ApColimaPlistText -Workspace /w) | Should -Match '<string>/usr/local/bin/colima</string>'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter { $Name -eq 'brew' -and $Arguments -contains '--prefix' }
    Get-ApColimaPlistText -Workspace /w -ColimaPath /x/colima | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly
  }
  It 'throws a plain error naming Homebrew when brew is missing' {
    Mock Invoke-ApExternal -ModuleName Autopilot { throw 'No such file' }
    { Get-ApColimaPlistText -Workspace /w } | Should -Throw '*Homebrew*'
  }
}

Describe 'Test-ApAgentUser' -Skip:(-not $IsMacOS) {
  It 'reports an existing non-admin user' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'dscl' } { Res 0 (Fixture 'dscl-agent.txt') }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'dseditgroup' } { Res 67 }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "someone`n" }
    $r = Test-ApAgentUser
    $r.Exists | Should -BeTrue; $r.IsAdmin | Should -BeFalse; $r.IsCurrent | Should -BeFalse
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'dscl' -and ($Arguments -join ' ') -eq '. -read /Users/agent' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'dseditgroup' -and ($Arguments -join ' ') -eq '-o checkmember -m agent admin' }
  }
  It 'reports the current user and a missing user' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'dscl' } { Res 56 '' 'No such key' }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'dseditgroup' } { Res 0 }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "agent`n" }
    $r = Test-ApAgentUser
    $r.Exists | Should -BeFalse; $r.IsAdmin | Should -BeTrue; $r.IsCurrent | Should -BeTrue
  }
}

Describe 'Test-ApLoginSession' -Skip:(-not $IsMacOS) {
  It 'is true when launchctl print gui/<uid> succeeds' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "502`n" }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res 0 }
    Test-ApLoginSession | Should -BeTrue
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' -and ($Arguments -join ' ') -eq 'print gui/502' }
  }
  It 'is false when it fails' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "502`n" }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res 113 }
    Test-ApLoginSession | Should -BeFalse
  }
}

Describe 'Test-ApDockerHost' -Skip:(-not $IsMacOS) {
  BeforeEach {
    $script:LaunchctlExit = 0
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "502`n" }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res $script:LaunchctlExit }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'colima' } { Res 0 '' (Fixture 'colima-status-running.txt') }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'docker' } { Res 0 "27.0.1`n" }
  }
  It 'is Ok when colima and docker both answer, and docker gets DOCKER_HOST' {
    $r = Test-ApDockerHost
    $r.Ok | Should -BeTrue; $r.AutoStart | Should -BeTrue
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter {
      $Name -eq 'docker' -and ($Arguments -join ' ') -eq 'info --format {{.ServerVersion}}' -and $Environment['DOCKER_HOST'] -eq "unix://$HOME/.colima/default/docker.sock" }
  }
  It 'is not Ok when colima status fails, and Detail mentions colima' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'colima' } { Res 1 '' (Fixture 'colima-status-stopped.txt') }
    $r = Test-ApDockerHost
    $r.Ok | Should -BeFalse; $r.Detail | Should -Match 'colima'
  }
  It 'is not Ok when docker info fails' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'docker' } { Res 1 '' 'Cannot connect' }
    $r = Test-ApDockerHost
    $r.Ok | Should -BeFalse; $r.Detail | Should -Match 'docker'
  }
  It 'reports a colima that cannot be launched instead of throwing' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'colima' } { throw 'No such file or directory' }
    $r = $null
    { $script:r = Test-ApDockerHost } | Should -Not -Throw
    $script:r.Ok | Should -BeFalse; $script:r.Detail | Should -Match 'colima not found'
  }
  It 'reports a docker that cannot be launched instead of throwing' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'docker' } { throw 'No such file or directory' }
    { $script:r = Test-ApDockerHost } | Should -Not -Throw
    $script:r.Ok | Should -BeFalse; $script:r.Detail | Should -Match 'docker not found'
  }
  It 'AutoStart is false when the autostart check itself fails' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { throw 'boom' }
    { $script:r = Test-ApDockerHost } | Should -Not -Throw
    $script:r.AutoStart | Should -BeFalse; $script:r.Ok | Should -BeTrue
  }
  It 'AutoStart is false when the launchd job is not loaded (exit 113)' {
    $script:LaunchctlExit = 113
    (Test-ApDockerHost).AutoStart | Should -BeFalse
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' -and ($Arguments -join ' ') -eq 'print gui/502/dev.autopilot.colima' }
  }
}

Describe 'Start-ApDockerHost' -Skip:(-not $IsMacOS) {
  BeforeEach {
    $script:Agents = Join-Path $TestDrive "LaunchAgents-$([guid]::NewGuid().ToString('N'))"
    $script:Ws = Join-Path $TestDrive "ws-$([guid]::NewGuid().ToString('N'))/repos"
    $script:Polls = 0
    Mock Start-Sleep -ModuleName Autopilot {}
    Mock Get-ApLaunchAgentsDir -ModuleName Autopilot { $script:Agents }
    Mock Get-ApColimaPlistText -ModuleName Autopilot { 'PLIST' }
    Mock Invoke-ApLaunchdReload -ModuleName Autopilot { if (-not (Test-Path -LiteralPath $script:Ws)) { throw 'workspace missing at bootstrap' } }
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 0 '' 'colima is starting' }
    Mock Test-ApDockerHost -ModuleName Autopilot { $script:Polls++; @{ Ok = ($script:Polls -ge 3); AutoStart = $true; Detail = 'x' } }
  }
  It 'creates the workspace, writes the plist, reloads once and polls until OK' {
    { Start-ApDockerHost -Workspace $script:Ws } | Should -Not -Throw
    Test-Path -LiteralPath $script:Ws -PathType Container | Should -BeTrue
    [IO.File]::ReadAllText((Join-Path $script:Agents 'dev.autopilot.colima.plist')) | Should -BeExactly 'PLIST'
    Should -Invoke Invoke-ApLaunchdReload -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Label -eq 'dev.autopilot.colima' }
    $script:Polls | Should -Be 3
  }
  It 'still throws the timeout message when the final colima status cannot run' {
    Mock Test-ApDockerHost -ModuleName Autopilot { @{ Ok = $false; AutoStart = $true; Detail = 'x' } }
    Mock Invoke-ApExternal -ModuleName Autopilot { throw 'No such file' }
    { Start-ApDockerHost -Workspace $script:Ws } | Should -Throw '*did not come up within 5 minutes*'
  }
  It 'throws with the last colima status after the 5 minute cap' {
    Mock Test-ApDockerHost -ModuleName Autopilot { @{ Ok = $false; AutoStart = $true; Detail = 'colima status failed' } }
    { Start-ApDockerHost -Workspace $script:Ws } | Should -Throw '*colima is starting*'
    Should -Invoke Start-Sleep -ModuleName Autopilot -Times 59 -Exactly -ParameterFilter { $Seconds -eq 5 }
  }
}

Describe 'Get-ApAlwaysOnStatus' -Skip:(-not $IsMacOS) {
  BeforeEach {
    $script:Pmset = 'pmset-g-ok.txt'; $script:Fus = 1
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'pmset' } { Res 0 (Fixture $script:Pmset) }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'defaults' } { if ($script:Fus -eq 1) { Res 0 "1`n" } else { Res 1 '' 'does not exist' } }
  }
  It 'is all on for the ok fixture' {
    $r = Get-ApAlwaysOnStatus
    $r.SleepNever | Should -BeTrue; $r.AutoRestart | Should -BeTrue; $r.FastUserSwitching | Should -BeTrue
    $r.AdminCommand | Should -BeExactly 'sudo pmset -a sleep 0 disksleep 0 autorestart 1 && sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool true'
    $r.GuideText | Should -Not -BeNullOrEmpty
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'defaults' -and ($Arguments -join ' ') -eq 'read /Library/Preferences/.GlobalPreferences MultipleSessionEnabled' }
  }
  It 'sees sleep 10 and autorestart 0, and a missing fast user switching key' {
    $script:Pmset = 'pmset-g-sleep10.txt'; $script:Fus = 0
    $r = Get-ApAlwaysOnStatus
    $r.SleepNever | Should -BeFalse; $r.AutoRestart | Should -BeFalse; $r.FastUserSwitching | Should -BeFalse
    $r.GuideText | Should -Not -BeNullOrEmpty
  }
}

Describe 'Invoke-ApEditFile' -Skip:(-not $IsMacOS) {
  BeforeEach {
    Mock Invoke-ApInteractive -ModuleName Autopilot { 0 }
    Mock Invoke-ApExternal -ModuleName Autopilot { Res 0 }
    Mock Write-Host -ModuleName Autopilot {}
  }
  It 'runs $env:EDITOR interactively and nothing else' {
    $env:EDITOR = 'vi'
    Invoke-ApEditFile -Path /tmp/x.yml
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'vi' -and $Arguments -contains '/tmp/x.yml' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'opens a new TextEdit and waits when EDITOR is unset' {
    Remove-Item Env:EDITOR -ErrorAction SilentlyContinue
    Invoke-ApEditFile -Path /tmp/x.yml
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Name -eq 'open' -and ($Arguments -join ' ') -eq '-W -n -e /tmp/x.yml' }
    Should -Invoke Invoke-ApInteractive -ModuleName Autopilot -Times 0 -Exactly
    Should -Invoke Write-Host -ModuleName Autopilot -ParameterFilter { "$Object" -like 'Save, then quit TextEdit*' }
  }
}

Describe 'I3: Get-ApPlatformPaths does not follow the caller''s HOME' -Skip:(-not $IsMacOS) {
  It 'resolves the data dir, the Claude settings and the default workspace from the user database' {
    $me = ([string](Invoke-ApExternal -Name '/usr/bin/id' -Arguments @('-un')).StdOut).Trim()
    $realHome = (([string](Invoke-ApExternal -Name '/usr/bin/dscl' -Arguments @('.', '-read', "/Users/$me", 'NFSHomeDirectory')).StdOut) -replace '^NFSHomeDirectory:\s*', '').Trim()
    $fake = Join-Path $TestDrive 'evil-home'
    New-Item -ItemType Directory -Path $fake -Force | Out-Null
    $psd = Join-Path $PSScriptRoot '../Autopilot.psd1'
    $code = "Import-Module '$psd'; `$p = Get-ApPlatformPaths; `$p.DataDir; `$p.ClaudeSettingsPath; `$p.DefaultWorkspace; (Get-ApDockerContext).Socket"
    $pwsh = (Get-Process -Id $PID).Path
    $r = Invoke-ApExternal -Name $pwsh -Arguments @('-NoProfile', '-Command', $code) -Environment @{ HOME = $fake; AUTOPILOT_HOME = '' }
    $r.ExitCode | Should -Be 0 -Because $r.StdErr
    $out = @(([string]$r.StdOut) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $out | Should -Be @("$realHome/.autopilot", "$realHome/.claude/settings.json", "$realHome/agent/repos", "$realHome/.colima/default/docker.sock")
  }
}
