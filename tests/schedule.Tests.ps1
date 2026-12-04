BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }

Describe 'ConvertTo-ApCron' {
  It 'every 15m in window on weekdays' { ConvertTo-ApCron @{ every='15m'; between='08:00-20:00'; days=@('mon','tue','wed','thu','fri'); at=@() } | Should -Be @('*/15 8-19 * * 1-5') }
  It 'every 2h all day every day'     { ConvertTo-ApCron @{ every='2h'; between=$null; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() } | Should -Be @('0 */2 * * *') }
  It 'at times group by minute'       { ConvertTo-ApCron @{ every=$null; at=@('07:00','22:30','13:00'); days=@('sat','sun') } | Should -Be @('0 7,13 * * 0,6','30 22 * * 0,6') }
  It 'every 1h with no window runs every hour' { ConvertTo-ApCron @{ every='1h'; between=$null; days=@('sun'); at=@() } | Should -Be @('0 * * * 0') }
  It 'every 1h in a window collapses to a range' { ConvertTo-ApCron @{ every='1h'; between='09:00-17:00'; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() } | Should -Be @('0 9-16 * * *') }
  It 'every 4h in a window lists the hours' { ConvertTo-ApCron @{ every='4h'; between='08:00-20:00'; days=@('mon'); at=@() } | Should -Be @('0 8,12,16 * * 1') }
  It 'every 30m with no window' { ConvertTo-ApCron @{ every='30m'; between=$null; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() } | Should -Be @('*/30 * * * *') }
  It 'collapses a run of days but keeps separate runs' { ConvertTo-ApCron @{ every=$null; at=@('06:00'); days=@('mon','tue','wed','fri','sat') } | Should -Be @('0 6 * * 1-3,5-6') }
  It 'sunday joins monday in a run' { ConvertTo-ApCron @{ every=$null; at=@('06:00'); days=@('sun','mon','tue') } | Should -Be @('0 6 * * 0-2') }
}

Describe 'Test-ApPaused' {
  It 'pause uses schedule timezone' {
    $s = @{ timezone='Asia/Tokyo'; pause=@('2026-12-25') }
    Test-ApPaused $s ([DateTimeOffset]'2026-12-24T16:00:00+00:00') | Should -BeTrue
    Test-ApPaused $s ([DateTimeOffset]'2026-12-24T14:00:00+00:00') | Should -BeFalse
  }
  It 'is false with no pause dates' { Test-ApPaused @{ timezone='UTC'; pause=@() } ([DateTimeOffset]'2026-12-25T10:00:00+00:00') | Should -BeFalse }
  It 'null timezone means the local zone' {
    $now = [DateTimeOffset]'2026-12-25T10:00:00+00:00'
    $local = [TimeZoneInfo]::ConvertTime($now, [TimeZoneInfo]::Local).ToString('yyyy-MM-dd')
    Test-ApPaused @{ timezone=$null; pause=@($local) } $now | Should -BeTrue
  }
}

Describe 'Test-ApScheduledNow' {
  BeforeAll { $script:atSched = @{ timezone='UTC'; every=$null; at=@('22:00'); days=@('mon','tue','wed','thu','fri','sat','sun') } }
  It 'is true within 7 minutes after a scheduled time' {
    Test-ApScheduledNow $atSched ([DateTimeOffset]'2026-12-03T22:05:00+00:00') | Should -BeTrue
    Test-ApScheduledNow $atSched ([DateTimeOffset]'2026-12-03T22:00:00+00:00') | Should -BeTrue
    Test-ApScheduledNow $atSched ([DateTimeOffset]'2026-12-03T22:07:59+00:00') | Should -BeTrue
  }
  It 'is false outside it' {
    Test-ApScheduledNow $atSched ([DateTimeOffset]'2026-12-03T22:20:00+00:00') | Should -BeFalse
    Test-ApScheduledNow $atSched ([DateTimeOffset]'2026-12-03T21:59:00+00:00') | Should -BeFalse
  }
  It 'looks back across midnight on the right day' {
    $s = @{ timezone='UTC'; every=$null; at=@('00:00'); days=@('fri') }
    Test-ApScheduledNow $s ([DateTimeOffset]'2026-12-04T00:03:00+00:00') | Should -BeTrue   # Friday
    Test-ApScheduledNow $s ([DateTimeOffset]'2026-12-05T00:03:00+00:00') | Should -BeFalse  # Saturday
  }
}

Describe 'Get-ApScheduleSlots' {
  It 'every 15m in window on weekdays' {
    $s = Get-ApScheduleSlots @{ every='15m'; between='08:00-20:00'; days=@('mon','tue','wed','thu','fri'); at=@() }
    $s.Count | Should -Be 240
    ($s | Where-Object { $_.Weekday -eq 1 -and $_.Hour -eq 8 }).Minute | Should -Be @(0,15,30,45)
  }
  It 'every 15m all day every day' {
    $s = Get-ApScheduleSlots @{ every='15m'; between=$null; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() }
    $s.Minute | Should -Be @(0,15,30,45)
    $s | Where-Object { $null -ne $_.Hour -or $null -ne $_.Weekday } | Should -BeNullOrEmpty
  }
  It 'at times on weekends' {
    $s = Get-ApScheduleSlots @{ every=$null; at=@('07:00','22:30'); days=@('sat','sun') }
    $s.Count | Should -Be 4
    ($s | Where-Object Weekday -eq 0 | ForEach-Object { '{0:00}:{1:00}' -f $_.Hour, $_.Minute }) | Should -Be @('07:00','22:30')
  }
  It 'every 2h with no window has hours 0,2,...,22' {
    $s = Get-ApScheduleSlots @{ every='2h'; between=$null; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() }
    $s.Hour | Should -Be @(0,2,4,6,8,10,12,14,16,18,20,22)
    $s.Minute | Where-Object { $_ -ne 0 } | Should -BeNullOrEmpty
  }
  It 'every 1h with no window is one slot with null hour' {
    $s = Get-ApScheduleSlots @{ every='1h'; between=$null; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() }
    @($s).Count | Should -Be 1
    $s[0].Hour | Should -BeNull
    $s[0].Minute | Should -Be 0
  }
  It 'every 6h in a window starts at the window start' {
    $s = Get-ApScheduleSlots @{ every='6h'; between='06:00-20:00'; days=@('sun'); at=@() }
    $s.Hour | Should -Be @(6,12,18)
  }
  It 'sorts by weekday, hour, minute' {
    $s = Get-ApScheduleSlots @{ every=$null; at=@('22:30','07:00'); days=@('sun','mon') }
    ($s | ForEach-Object { "$($_.Weekday)-$($_.Hour)-$($_.Minute)" }) | Should -Be @('0-7-0','0-22-30','1-7-0','1-22-30')
  }
}

Describe 'Test-ApInWindow' {
  BeforeAll { $script:win = @{ timezone='UTC'; every='15m'; between='08:00-20:00'; days=@('mon','tue','wed','thu','fri'); at=@() } }
  It 'is inclusive at the start and exclusive at the end' {
    Test-ApInWindow $win ([DateTimeOffset]'2026-12-03T19:59:00+00:00') | Should -BeTrue
    Test-ApInWindow $win ([DateTimeOffset]'2026-12-03T20:00:00+00:00') | Should -BeFalse
    Test-ApInWindow $win ([DateTimeOffset]'2026-12-03T08:00:00+00:00') | Should -BeTrue
    Test-ApInWindow $win ([DateTimeOffset]'2026-12-03T07:59:00+00:00') | Should -BeFalse
  }
  It 'is false on an unlisted day' { Test-ApInWindow $win ([DateTimeOffset]'2026-12-05T10:00:00+00:00') | Should -BeFalse }
  It 'uses the schedule timezone for day and hour' {
    $s = @{ timezone='Asia/Tokyo'; every='15m'; between='08:00-20:00'; days=@('fri'); at=@() }
    Test-ApInWindow $s ([DateTimeOffset]'2026-12-03T23:30:00+00:00') | Should -BeTrue   # Fri 08:30 in Tokyo
    Test-ApInWindow $s ([DateTimeOffset]'2026-12-03T10:00:00+00:00') | Should -BeFalse  # Thu 19:00 in Tokyo
  }
  It 'at schedules check the day only' {
    $s = @{ timezone='UTC'; every=$null; between=$null; at=@('22:00'); days=@('thu') }
    Test-ApInWindow $s ([DateTimeOffset]'2026-12-03T03:00:00+00:00') | Should -BeTrue
    Test-ApInWindow $s ([DateTimeOffset]'2026-12-04T03:00:00+00:00') | Should -BeFalse
  }
  It 'no between means the whole day' {
    $s = @{ timezone='UTC'; every='15m'; between=$null; days=@('thu'); at=@() }
    Test-ApInWindow $s ([DateTimeOffset]'2026-12-03T23:59:00+00:00') | Should -BeTrue
  }
}

Describe 'Get-ApNextRunGap' {
  BeforeAll { $script:allDays = @('mon','tue','wed','thu','fri','sat','sun') }
  It 'gap to next at-time' {
    Get-ApNextRunGap @{ timezone='UTC'; every=$null; at=@('22:00'); days=$allDays } ([DateTimeOffset]'2026-12-03T21:00:00+00:00') | Should -Be ([TimeSpan]::FromHours(1))
  }
  It 'is strictly after now when now is on a slot' {
    Get-ApNextRunGap @{ timezone='UTC'; every=$null; at=@('22:00'); days=$allDays } ([DateTimeOffset]'2026-12-03T22:00:00+00:00') | Should -Be ([TimeSpan]::FromDays(1))
  }
  It 'accounts for seconds past the minute' {
    Get-ApNextRunGap @{ timezone='UTC'; every='15m'; between=$null; days=$allDays; at=@() } ([DateTimeOffset]'2026-12-03T10:07:30+00:00') | Should -Be ([TimeSpan]::FromMinutes(7.5))
  }
  It 'skips unlisted days and the closed window' {
    $s = @{ timezone='UTC'; every='15m'; between='08:00-20:00'; days=@('mon'); at=@() }
    # Thursday 2026-12-03 21:00 -> Monday 2026-12-07 08:00
    Get-ApNextRunGap $s ([DateTimeOffset]'2026-12-03T21:00:00+00:00') | Should -Be ([TimeSpan]::FromHours(4 * 24 - 13))
  }
  It 'evaluates slots in the schedule timezone' {
    $s = @{ timezone='Asia/Tokyo'; every=$null; at=@('09:00'); days=$allDays }
    Get-ApNextRunGap $s ([DateTimeOffset]'2026-12-03T23:00:00+00:00') | Should -Be ([TimeSpan]::FromHours(1))  # 23:00Z is 08:00 JST
  }
  It 'throws when nothing is ever scheduled' {
    { Get-ApNextRunGap @{ timezone='UTC'; every=$null; at=@(); days=$allDays } ([DateTimeOffset]'2026-12-03T21:00:00+00:00') } | Should -Throw
  }
}
