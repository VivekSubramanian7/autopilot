#Requires -Version 7.4
# Schedule: cron entries, calendar slots, pause dates, in-window check, next-run gap.
# `between` is whole hours, start inclusive and end exclusive (same rule as config validation).

$script:ApDayNumber = @{ sun = 0; mon = 1; tue = 2; wed = 3; thu = 4; fri = 5; sat = 6 }
$script:ApAllDays = @('mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun')

function Get-SchValue {
  param($Schedule, [string]$Key)
  if ($Schedule -is [System.Collections.IDictionary] -and $Schedule.Contains($Key)) { $Schedule[$Key] } else { $null }
}

function Get-SchTimeZone {
  param($Schedule)
  $tz = Get-SchValue $Schedule 'timezone'
  if ([string]::IsNullOrEmpty([string]$tz)) { [TimeZoneInfo]::Local } else { [TimeZoneInfo]::FindSystemTimeZoneById([string]$tz) }
}

function Get-SchLocalTime {
  param($Schedule, [DateTimeOffset]$Now)
  [TimeZoneInfo]::ConvertTime($Now, (Get-SchTimeZone $Schedule))
}

# Listed weekdays as sorted cron numbers (sun=0). A missing list means every day.
function Get-SchDayNumbers {
  param($Schedule)
  $days = Get-SchValue $Schedule 'days'
  if ($null -eq $days) { $days = $script:ApAllDays }
  [int[]]@($days | ForEach-Object { $script:ApDayNumber[[string]$_] } | Sort-Object -Unique)
}

# 'HH:00-HH:00' -> @(start, end) hours, or $null.
function Get-SchBetween {
  param($Schedule)
  $b = Get-SchValue $Schedule 'between'
  if ($b -is [string] -and $b -match '^(\d{2}):00-(\d{2}):00$') { , @([int]$Matches[1], [int]$Matches[2]) }
}

function Get-SchAtTimes {
  param($Schedule)
  $at = Get-SchValue $Schedule 'at'
  foreach ($t in @($at)) {
    if ($t -is [string] -and $t -match '^(\d{2}):(\d{2})$') { [pscustomobject]@{ Hour = [int]$Matches[1]; Minute = [int]$Matches[2] } }
  }
}

# Hours/minutes the schedule fires at inside one day: @{ Minutes = int[]; Hours = int[] or $null (every hour) } per group.
function Get-SchTimeGroups {
  param($Schedule)
  $at = @(Get-SchAtTimes $Schedule)
  if ($at.Count -gt 0) {
    foreach ($g in ($at | Group-Object Minute | Sort-Object { [int]$_.Name })) {
      @{ Minutes = @([int]$g.Name); Hours = [int[]]@($g.Group.Hour | Sort-Object -Unique); Step = $null }
    }
    return
  }
  $every = Get-SchValue $Schedule 'every'
  if ([string]::IsNullOrEmpty([string]$every)) { return }
  $span = ConvertFrom-ApDuration ([string]$every)
  $between = Get-SchBetween $Schedule
  $from, $to = if ($between) { $between } else { 0, 24 }
  if ($span.TotalMinutes -lt 60) {
    $step = [int]$span.TotalMinutes
    $hours = if ($between) { [int[]]@($from..($to - 1)) } else { $null }
    @{ Minutes = [int[]]@(for ($m = 0; $m -lt 60; $m += $step) { $m }); Hours = $hours; Step = $step }
  } else {
    $n = [int]$span.TotalHours
    $hours = if (-not $between -and $n -eq 1) { $null } else { [int[]]@(for ($h = $from; $h -lt $to; $h += $n) { $h }) }
    @{ Minutes = @(0); Hours = $hours; Step = $null; HourStep = $(if ($between) { $null } else { $n }) }
  }
}

# Collapse runs of consecutive integers to ranges (1,2,3,5 -> '1-3,5').
function Join-SchCronList {
  param([int[]]$Values)
  $sorted = @($Values | Sort-Object -Unique)
  $parts = [System.Collections.Generic.List[string]]::new()
  $i = 0
  while ($i -lt $sorted.Count) {
    $j = $i
    while ($j + 1 -lt $sorted.Count -and $sorted[$j + 1] -eq $sorted[$j] + 1) { $j++ }
    if ($j -gt $i) { $parts.Add("$($sorted[$i])-$($sorted[$j])") } else { $parts.Add([string]$sorted[$i]) }
    $i = $j + 1
  }
  $parts -join ','
}

function ConvertTo-ApCron {
  [CmdletBinding()]
  [OutputType([string[]])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Schedule)
  $dayNums = Get-SchDayNumbers $Schedule
  $dow = if ($dayNums.Count -eq 7) { '*' } else { Join-SchCronList $dayNums }
  $lines = foreach ($g in @(Get-SchTimeGroups $Schedule)) {
    $minute = if ($g.Step) { "*/$($g.Step)" } else { Join-SchCronList $g.Minutes }
    $hour = if ($null -eq $g.Hours) { '*' }
            elseif ($g.HourStep -gt 1) { "*/$($g.HourStep)" }
            else { Join-SchCronList $g.Hours }
    "$minute $hour * * $dow"
  }
  [string[]]@($lines)
}

function Get-ApScheduleSlots {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Schedule)
  $dayNums = Get-SchDayNumbers $Schedule
  # Plain assignments, not if-expressions: an expression would unroll @($null) into nothing to iterate.
  $weekdays = $dayNums
  if ($dayNums.Count -eq 7) { $weekdays = @($null) }
  $slots = foreach ($g in @(Get-SchTimeGroups $Schedule)) {
    $hours = $g.Hours
    if ($null -eq $hours) { $hours = @($null) }
    foreach ($w in $weekdays) { foreach ($h in $hours) { foreach ($m in $g.Minutes) {
      @{ Minute = [int]$m; Hour = $h; Weekday = $w }
    } } }
  }
  , @($slots | Sort-Object { $_.Weekday }, { $_.Hour }, { $_.Minute })
}

# 7*24*60 lookup of firing minutes (index = weekday*1440 + hour*60 + minute), local to the schedule timezone.
function Get-SchMinuteTable {
  param($Schedule)
  $table = [bool[]]::new(7 * 1440)
  foreach ($s in (Get-ApScheduleSlots $Schedule)) {
    $ws = if ($null -eq $s.Weekday) { 0..6 } else { @($s.Weekday) }
    $hs = if ($null -eq $s.Hour) { 0..23 } else { @($s.Hour) }
    foreach ($w in $ws) { foreach ($h in $hs) { $table[$w * 1440 + $h * 60 + $s.Minute] = $true } }
  }
  , $table
}

function Test-SchTableHit {
  param([bool[]]$Table, [DateTimeOffset]$Local)
  $Table[[int]$Local.DayOfWeek * 1440 + $Local.Hour * 60 + $Local.Minute]
}

function Get-SchFloorMinute {
  param([DateTimeOffset]$Value)
  $Value.AddTicks( - ($Value.Ticks % [TimeSpan]::TicksPerMinute))
}

function Test-ApPaused {
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Schedule, [Parameter(Mandatory)][DateTimeOffset]$Now)
  $pause = Get-SchValue $Schedule 'pause'
  if ($null -eq $pause) { return $false }
  $today = (Get-SchLocalTime $Schedule $Now).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
  [bool](@($pause) -contains $today)
}

function Test-ApScheduledNow {
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Schedule, [Parameter(Mandatory)][DateTimeOffset]$Now)
  $table = Get-SchMinuteTable $Schedule
  $start = Get-SchFloorMinute $Now
  foreach ($back in 0..7) {
    if (Test-SchTableHit $table (Get-SchLocalTime $Schedule $start.AddMinutes(-$back))) { return $true }
  }
  $false
}

function Test-ApInWindow {
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Schedule, [Parameter(Mandatory)][DateTimeOffset]$Now)
  $local = Get-SchLocalTime $Schedule $Now
  if ([int]$local.DayOfWeek -notin (Get-SchDayNumbers $Schedule)) { return $false }
  $between = Get-SchBetween $Schedule
  # `at` schedules check the day only.
  if ($between -and @(Get-SchAtTimes $Schedule).Count -eq 0) {
    $minutes = $local.Hour * 60 + $local.Minute
    return ($minutes -ge $between[0] * 60 -and $minutes -lt $between[1] * 60)
  }
  $true
}

function Get-ApNextRunGap {
  [CmdletBinding()]
  [OutputType([TimeSpan])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Schedule, [Parameter(Mandatory)][DateTimeOffset]$Now)
  $table = Get-SchMinuteTable $Schedule
  $first = (Get-SchFloorMinute $Now).AddMinutes(1)
  foreach ($i in 0..(8 * 1440)) {
    $candidate = $first.AddMinutes($i)
    if (Test-SchTableHit $table (Get-SchLocalTime $Schedule $candidate)) { return ($candidate - $Now) }
  }
  throw (New-ApError -Id 'ApConfigError' -Message 'The schedule has no run within the next 8 days.')
}
