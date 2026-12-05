BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force   # pre-flight F3
  $script:Golden = Join-Path $PSScriptRoot 'golden'
  $script:Fix = Join-Path $PSScriptRoot 'fixtures/macos'
  $script:SavedHome = $env:HOME; $script:SavedAp = $env:AUTOPILOT_HOME
  $env:HOME = '/Users/agent'; $env:AUTOPILOT_HOME = '/Users/agent/.autopilot'   # pre-flight F40
  $script:Weekdays = @{ schedule = @{ every = '15m'; between = '08:00-20:00'; days = @('mon', 'tue', 'wed', 'thu', 'fri') } }
  $script:AtTimes = @{ schedule = @{ at = @('07:00', '22:30') } }
  $script:Run = @{ ExitCode = 0; StdOut = ''; StdErr = '' }
  function script:Res([int]$Code, [string]$Out = '', [string]$Err = '') { [pscustomobject]@{ ExitCode = $Code; StdOut = $Out; StdErr = $Err } }
}
AfterAll {
  $env:HOME = $script:SavedHome
  if ($null -eq $script:SavedAp) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:SavedAp }
}

Describe 'ConvertTo-ApLaunchdPlist' -Skip:(-not $IsMacOS) {
  It 'renders the weekday schedule as the golden file (240 slots)' {
    $text = Get-ApRunPlistText -Config $script:Weekdays
    $text | Should -BeExactly ([IO.File]::ReadAllText((Join-Path $script:Golden 'launchd-run-weekdays.plist')))
    ([regex]::Matches($text, '<key>Minute</key>')).Count | Should -Be 240
    ([regex]::Matches($text, '<key>Weekday</key>')).Count | Should -Be 240
  }
  It 'renders the at-times schedule as the golden file, with no Weekday' {
    $text = Get-ApRunPlistText -Config $script:AtTimes
    $text | Should -BeExactly ([IO.File]::ReadAllText((Join-Path $script:Golden 'launchd-run-at.plist')))
    $text | Should -Not -Match 'Weekday'
    ([regex]::Matches($text, '<key>Minute</key>')).Count | Should -Be 2
  }
  It 'passes plutil -lint (read-only)' {
    foreach ($f in 'launchd-run-weekdays.plist', 'launchd-run-at.plist') {
      $out = & plutil -lint (Join-Path $script:Golden $f)
      $LASTEXITCODE | Should -Be 0 -Because "$out"
    }
  }
  It 'declares UTF-8 with LF line endings and no BOM' {
    $text = Get-ApRunPlistText -Config $script:AtTimes
    $text | Should -BeLike '<?xml version="1.0" encoding="UTF-8"?>*'
    $text | Should -Not -Match "`r"
    $text[0] | Should -Not -Be ([char]0xFEFF)
  }
  It 'is deterministic' {
    (Get-ApRunPlistText -Config $script:Weekdays) | Should -BeExactly (Get-ApRunPlistText -Config $script:Weekdays)
  }
  It 'escapes values and adds KeepAlive after RunAtLoad when asked' {
    $text = ConvertTo-ApLaunchdPlist -Label 'x' -ProgramArguments @('/a&b', '<c>') -StdOut '/o' -StdErr '/e' -Environment @{ PATH = 'a"b' } -RunAtLoad -KeepAlive
    $text | Should -Match '<string>/a&amp;b</string>'
    $text | Should -Match '<string>&lt;c&gt;</string>'
    $text | Should -Not -Match 'StartCalendarInterval'
    $text | Should -Match '(?s)<key>RunAtLoad</key>\s*<true />\s*<key>KeepAlive</key>\s*<true />\s*<key>StandardOutPath'
    $out = Join-Path $TestDrive 'k.plist'; [IO.File]::WriteAllText($out, $text)
    & plutil -lint $out | Out-Null; $LASTEXITCODE | Should -Be 0
  }
}

Describe 'schedule state and change' -Skip:(-not $IsMacOS) {
  BeforeEach {
    $script:Agents = Join-Path $TestDrive "LaunchAgents-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:Agents | Out-Null
    $script:Loaded = $true
    Mock Get-ApLaunchAgentsDir -ModuleName Autopilot { $script:Agents }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "501`n" }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res $(if ($script:Loaded) { 0 } else { 113 }) }
    $script:Plist = Join-Path $script:Agents 'dev.autopilot.run.plist'
  }
  It 'plans create when there is no plist' {
    $c = Get-ApScheduleChange -Config $script:Weekdays
    $c.Action | Should -Be 'create'; $c.Area | Should -Be 'schedule'; $c.Id | Should -Be 'dev.autopilot.run'
    $c.PlistPath | Should -Be $script:Plist; $c.Diff | Should -BeNullOrEmpty
  }
  It 'plans nothing when the text matches and the job is loaded' {
    [IO.File]::WriteAllText($script:Plist, (Get-ApRunPlistText -Config $script:Weekdays))
    Get-ApScheduleChange -Config $script:Weekdays | Should -BeNullOrEmpty
  }
  It 'plans update when the text matches but the job is not loaded' {
    [IO.File]::WriteAllText($script:Plist, (Get-ApRunPlistText -Config $script:Weekdays)); $script:Loaded = $false
    (Get-ApScheduleChange -Config $script:Weekdays).Action | Should -Be 'update'
  }
  It 'plans update with a diff when the schedule changed' {
    [IO.File]::WriteAllText($script:Plist, (Get-ApRunPlistText -Config $script:Weekdays))
    $c = Get-ApScheduleChange -Config $script:AtTimes
    $c.Action | Should -Be 'update'; $c.Diff | Should -Not -BeNullOrEmpty
    $c.Diff | Should -Match '(?m)^\+ '; $c.Diff | Should -Match '(?m)^- '
  }
  It 'reads the state' {
    [IO.File]::WriteAllText($script:Plist, 'x')
    $s = Get-ApScheduleState
    $s.Registered | Should -BeTrue; $s.Loaded | Should -BeTrue; $s.PlistText | Should -Be 'x'
    Remove-Item $script:Plist; $script:Loaded = $false
    $s = Get-ApScheduleState
    $s.Registered | Should -BeFalse; $s.Loaded | Should -BeFalse; $s.PlistText | Should -BeNullOrEmpty
  }
  It 'never runs the real launchctl or id (all mocked)' {
    Get-ApScheduleState | Out-Null
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' -and $Arguments[0] -eq 'print' -and $Arguments[1] -eq 'gui/501/dev.autopilot.run' }
  }
}

Describe 'Invoke-ApScheduleChange and reload' -Skip:(-not $IsMacOS) {
  BeforeEach {
    $script:Agents = Join-Path $TestDrive "LA-$([guid]::NewGuid().ToString('N'))"
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:PrintResults = [System.Collections.Generic.Queue[int]]::new()
    $script:BootstrapResults = [System.Collections.Generic.Queue[int]]::new()
    Mock Start-Sleep -ModuleName Autopilot {}
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "501`n" }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } {
      $script:Calls.Add("launchctl $($Arguments -join ' ')")
      $code = switch ($Arguments[0]) {
        'print' { if ($script:PrintResults.Count) { $script:PrintResults.Dequeue() } else { 113 } }
        'bootstrap' { if ($script:BootstrapResults.Count) { $script:BootstrapResults.Dequeue() } else { 0 } }
        default { 0 }
      }
      Res $code
    }
    $script:Change = @{ Area = 'schedule'; Action = 'create'; Id = 'dev.autopilot.run'; PlistPath = (Join-Path $script:Agents 'dev.autopilot.run.plist'); Text = "<plist/>`n"; Diff = '' }
  }
  It 'writes the file (mode 644, no temp left), then boots out, waits and bootstraps a loaded job' {
    $script:PrintResults.Enqueue(0); $script:PrintResults.Enqueue(0); $script:PrintResults.Enqueue(0)   # loaded, then still there twice; then gone
    $r = Invoke-ApScheduleChange -Change $script:Change
    $r.Platform | Should -Be 'macos'; $r.Id | Should -Be 'dev.autopilot.run'
    [IO.File]::ReadAllText($script:Change.PlistPath) | Should -Be "<plist/>`n"
    [IO.File]::GetUnixFileMode($script:Change.PlistPath) | Should -Be ([IO.UnixFileMode]'UserRead, UserWrite, GroupRead, OtherRead')
    @(Get-ChildItem $script:Agents -Force).Count | Should -Be 1
    $script:Calls | Should -Be @(
      'launchctl print gui/501/dev.autopilot.run'
      'launchctl bootout gui/501/dev.autopilot.run'
      'launchctl print gui/501/dev.autopilot.run'
      'launchctl print gui/501/dev.autopilot.run'
      'launchctl print gui/501/dev.autopilot.run'
      "launchctl bootstrap gui/501 $($script:Change.PlistPath)")
  }
  It 'skips bootout when the job is not loaded' {
    Invoke-ApScheduleChange -Change $script:Change | Out-Null
    $script:Calls | Should -Be @('launchctl print gui/501/dev.autopilot.run', "launchctl bootstrap gui/501 $($script:Change.PlistPath)")
  }
  It 'retries bootstrap once after exit 5' {
    $script:BootstrapResults.Enqueue(5); $script:BootstrapResults.Enqueue(0)
    { Invoke-ApLaunchdReload -Label 'dev.autopilot.run' -PlistPath '/p' } | Should -Not -Throw
    @($script:Calls | Where-Object { $_ -like '*bootstrap*' }).Count | Should -Be 2
  }
  It 'throws ApExternalError after two exit 5' {
    $script:BootstrapResults.Enqueue(5); $script:BootstrapResults.Enqueue(5)
    { Invoke-ApLaunchdReload -Label 'dev.autopilot.run' -PlistPath '/p' } | Should -Throw -ErrorId 'ApExternalError'
    @($script:Calls | Where-Object { $_ -like '*bootstrap*' }).Count | Should -Be 2
  }
  It 'throws at once on any other bootstrap failure' {
    $script:BootstrapResults.Enqueue(1)
    { Invoke-ApLaunchdReload -Label 'dev.autopilot.run' -PlistPath '/p' } | Should -Throw -ErrorId 'ApExternalError'
    @($script:Calls | Where-Object { $_ -like '*bootstrap*' }).Count | Should -Be 1
  }
  It 'throws when bootout never finishes' {
    1..40 | ForEach-Object { $script:PrintResults.Enqueue(0) }
    { Invoke-ApLaunchdReload -Label 'dev.autopilot.run' -PlistPath '/p' } | Should -Throw -ErrorId 'ApExternalError'
    @($script:Calls | Where-Object { $_ -like '*bootstrap*' }).Count | Should -Be 0
  }
  Context 'Remove-ApSchedule' {
    BeforeEach {
      Mock Get-ApLaunchAgentsDir -ModuleName Autopilot { $script:Agents }
      New-Item -ItemType Directory -Path $script:Agents | Out-Null
      foreach ($n in 'dev.autopilot.run.plist', 'com.example.other.plist') { [IO.File]::WriteAllText((Join-Path $script:Agents $n), 'x') }
    }
    It 'boots out a loaded job, waits, and deletes only its own plist' {
      $script:PrintResults.Enqueue(0); $script:PrintResults.Enqueue(0)
      Remove-ApSchedule
      Test-Path (Join-Path $script:Agents 'dev.autopilot.run.plist') | Should -BeFalse
      Test-Path (Join-Path $script:Agents 'com.example.other.plist') | Should -BeTrue
      $script:Calls | Should -Be @('launchctl print gui/501/dev.autopilot.run', 'launchctl bootout gui/501/dev.autopilot.run', 'launchctl print gui/501/dev.autopilot.run', 'launchctl print gui/501/dev.autopilot.run')
    }
    It 'skips bootout when the job is not loaded, and still removes the file' {
      Remove-ApSchedule
      $script:Calls | Should -Be @('launchctl print gui/501/dev.autopilot.run')
      Test-Path (Join-Path $script:Agents 'dev.autopilot.run.plist') | Should -BeFalse
      Test-Path (Join-Path $script:Agents 'com.example.other.plist') | Should -BeTrue
    }
    It 'throws and keeps the plist when bootout never finishes' {
      1..40 | ForEach-Object { $script:PrintResults.Enqueue(0) }
      { Remove-ApSchedule } | Should -Throw -ErrorId 'ApExternalError'
      Test-Path (Join-Path $script:Agents 'dev.autopilot.run.plist') | Should -BeTrue
    }
    It 'propagates a delete failure' {
      Mock Remove-Item -ModuleName Autopilot { throw 'permission denied' }
      { Remove-ApSchedule } | Should -Throw '*permission denied*'
    }
    It 'does nothing when there is no plist and no job' {
      Remove-Item (Join-Path $script:Agents 'dev.autopilot.run.plist')
      { Remove-ApSchedule } | Should -Not -Throw
    }
  }
}

Describe 'Get-ApSchedulerStatus' -Skip:(-not $IsMacOS) {
  BeforeEach {
    $script:Agents = Join-Path $TestDrive "S-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:Agents | Out-Null
    [IO.File]::WriteAllText((Join-Path $script:Agents 'dev.autopilot.run.plist'), 'x')
    Mock Get-ApLaunchAgentsDir -ModuleName Autopilot { $script:Agents }
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'id' } { Res 0 "501`n" }
  }
  It 'reads LastExitStatus 1 from the recorded launchctl print output, and Paused from the state' {
    $script:Out = [IO.File]::ReadAllText((Join-Path $script:Fix 'launchctl-print-failed.txt'))
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res 0 $script:Out }
    $s = Get-ApSchedulerStatus -State @{ paused = $true }
    $s.LastExitStatus | Should -Be 1; $s.Paused | Should -BeTrue; $s.Loaded | Should -BeTrue; $s.Registered | Should -BeTrue
    (Get-ApSchedulerStatus -State @{}).Paused | Should -BeFalse
  }
  It 'reads 0, and accepts the older "last exit status" wording' {
    $script:Out = [IO.File]::ReadAllText((Join-Path $script:Fix 'launchctl-print-ok.txt'))
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res 0 $script:Out }
    (Get-ApSchedulerStatus -State @{}).LastExitStatus | Should -Be 0
    $script:Out = $script:Out -replace 'last exit code', 'last exit status'
    (Get-ApSchedulerStatus -State @{}).LastExitStatus | Should -Be 0
  }
  It 'is null when the job never exited or is not loaded' {
    $script:Out = [IO.File]::ReadAllText((Join-Path $script:Fix 'launchctl-print-never.txt'))
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res 0 $script:Out }
    (Get-ApSchedulerStatus -State @{}).LastExitStatus | Should -BeNullOrEmpty
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'launchctl' } { Res 113 }
    $s = Get-ApSchedulerStatus -State @{}
    $s.LastExitStatus | Should -BeNullOrEmpty; $s.Loaded | Should -BeFalse
  }
}

Describe 'Test-ApPlatformConfig' -Skip:(-not $IsMacOS) {
  It 'errors on a timezone that is not the Mac''s' {
    Mock Get-ApLocalTimeZoneId -ModuleName Autopilot { 'Europe/Berlin' }
    $f = @(Test-ApPlatformConfig -Config @{ schedule = @{ timezone = 'Asia/Tokyo' } })
    $f.Count | Should -Be 1; $f[0].Level | Should -Be 'error'; $f[0].Path | Should -Be 'schedule.timezone'
    $f[0].Message | Should -BeLike "launchd runs in the Mac's timezone (Europe/Berlin); set schedule.timezone to it or leave it empty"
  }
  It 'accepts the same zone, an unset zone and a missing schedule' {
    Mock Get-ApLocalTimeZoneId -ModuleName Autopilot { 'Europe/Berlin' }
    @(Test-ApPlatformConfig -Config @{ schedule = @{ timezone = 'Europe/Berlin' } }).Count | Should -Be 0
    @(Test-ApPlatformConfig -Config @{ schedule = @{ timezone = $null } }).Count | Should -Be 0
    @(Test-ApPlatformConfig -Config @{ schedule = @{ timezone = '' } }).Count | Should -Be 0
    @(Test-ApPlatformConfig -Config @{}).Count | Should -Be 0
  }
  It 'accepts a zone with the same rules as the local one' {
    Mock Get-ApLocalTimeZoneId -ModuleName Autopilot { 'Somewhere/Else' }
    $local = [TimeZoneInfo]::Local.Id
    @(Test-ApPlatformConfig -Config @{ schedule = @{ timezone = $local } }).Count | Should -Be 0
  }
  It 'reads the IANA id from the /etc/localtime link, whatever TimeZoneInfo says' {
    Mock Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Name -eq 'readlink' } { Res 0 "/var/db/timezone/zoneinfo/Europe/Berlin`n" }
    Get-ApLocalTimeZoneId | Should -Be 'Europe/Berlin'
  }
}
