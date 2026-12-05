BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:now = [DateTimeOffset]::new(2026, 12, 4, 12, 0, 0, [TimeSpan]::Zero)
  $script:max = [TimeSpan]::FromHours(4.5)
  function script:Write-Lock([string]$Path, [string]$RunId, [DateTimeOffset]$At) {
    Set-Content -LiteralPath $Path -Value (@{ runId = $RunId; startedAt = $At.ToString('o'); pid = 1 } | ConvertTo-Json -Compress)
  }
  function script:Read-Lock([string]$Path) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
}

Describe 'Enter-ApRunLock' {
  BeforeEach { $script:lock = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.lock') }

  It 'acquires a free path and records runId, startedAt and pid' {
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'r1' | Should -BeTrue
    $l = Read-Lock $lock
    $l.runId | Should -Be 'r1'
    $l.pid | Should -Be $PID
    ([DateTimeOffset]$l.startedAt) | Should -Be $now
  }
  It 'refuses a second acquire and leaves the first lock alone' {
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'r1' | Should -BeTrue
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now.AddMinutes(5) -RunId 'r2' | Should -BeFalse
    (Read-Lock $lock).runId | Should -Be 'r1'
  }
  It 'replaces a lock older than MaxAge' {
    Write-Lock $lock 'old' $now.AddHours(-5)
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'new' | Should -BeTrue
    (Read-Lock $lock).runId | Should -Be 'new'
  }
  It 'keeps a lock just inside MaxAge' {
    Write-Lock $lock 'old' $now.AddHours(-4).AddMinutes(-29)
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'new' | Should -BeFalse
    (Read-Lock $lock).runId | Should -Be 'old'
  }
  It 'treats a corrupt lock as stale (<Name>)' -ForEach @(
    @{ Name = 'garbage'; Text = 'not json{' }
    @{ Name = 'empty'; Text = '' }
    @{ Name = 'no startedAt'; Text = '{"runId":"x","pid":1}' }
    @{ Name = 'bad startedAt'; Text = '{"runId":"x","startedAt":"yesterday-ish","pid":1}' }
    @{ Name = 'json array'; Text = '[1,2]' }
  ) {
    Set-Content -LiteralPath $lock -Value $Text -NoNewline
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'new' | Should -BeTrue
    (Read-Lock $lock).runId | Should -Be 'new'
  }
  It 'treats a startedAt more than 5 minutes in the future as corrupt, so stale' {
    Write-Lock $lock 'future' $now.AddMinutes(6)
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'new' | Should -BeTrue
    (Read-Lock $lock).runId | Should -Be 'new'
  }
  It 'keeps a lock whose startedAt is up to 5 minutes ahead (clock skew)' {
    Write-Lock $lock 'skew' $now.AddMinutes(4)
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'new' | Should -BeFalse
    (Read-Lock $lock).runId | Should -Be 'skew'
  }
  It 'returns false when another run takes the path between the stale delete and the create' {
    Write-Lock $lock 'old' $now.AddHours(-5)
    $p = $lock; $n = $now
    Mock Remove-ApLockFile -ModuleName Autopilot -MockWith ({
        param($Path)
        Remove-Item -LiteralPath $Path -Force
        Set-Content -LiteralPath $Path -Value ('{"runId":"winner","startedAt":"' + $n.ToString('o') + '","pid":2}')
      }.GetNewClosure())
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'loser' | Should -BeFalse
    (Read-Lock $lock).runId | Should -Be 'winner'
    Should -Invoke Remove-ApLockFile -ModuleName Autopilot -Times 1 -Exactly
  }
}

Describe 'Exit-ApRunLock' {
  It 'removes the lock file and tolerates a missing one' {
    $lock = Join-Path $TestDrive 'rel.lock'
    Enter-ApRunLock -Path $lock -MaxAge $max -Now $now -RunId 'r1' | Should -BeTrue
    Exit-ApRunLock -Path $lock
    Test-Path -LiteralPath $lock | Should -BeFalse
    { Exit-ApRunLock -Path $lock } | Should -Not -Throw
  }
}

Describe 'autopilot lock' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: Pacific/Auckland`nrepos:`n  - name: o/r`n"
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'acquire exits 0, and the lock and Runs/current carry the same run id in the schedule timezone' {
    $paths = Get-ApPaths
    (Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null) | Should -Be 0
    $id = (Get-Content -LiteralPath (Join-Path $paths.Runs 'current') -Raw)
    $id | Should -Match '^\d{8}-\d{6}$'
    (Read-Lock $paths.Lock).runId | Should -Be $id
    $local = [TimeZoneInfo]::ConvertTime([DateTimeOffset]::UtcNow, [TimeZoneInfo]::FindSystemTimeZoneById('Pacific/Auckland'))
    [datetime]::ParseExact($id, 'yyyyMMdd-HHmmss', $null) | Should -BeLessThan $local.DateTime.AddMinutes(1)
    [datetime]::ParseExact($id, 'yyyyMMdd-HHmmss', $null) | Should -BeGreaterThan $local.DateTime.AddMinutes(-1)
    @(Get-ChildItem -LiteralPath $paths.Runs -File).Name | Should -Be @('current')
  }
  It 'the queue reads the run id that acquire wrote' {
    $paths = Get-ApPaths
    Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null | Out-Null
    $r = & (Get-Module Autopilot) { param($p, $c) Get-QcRunId $p $c ([DateTimeOffset]::UtcNow) } $paths (Read-ApConfig -Path $paths.Config)
    $r.IsNew | Should -BeFalse
    $r.Id | Should -Be (Read-Lock $paths.Lock).runId
  }
  It 'a second acquire exits 3 and leaves Runs/current and the lock unchanged' {
    $paths = Get-ApPaths
    Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null | Out-Null
    $first = Get-Content -LiteralPath (Join-Path $paths.Runs 'current') -Raw
    (Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null 2>$null) | Should -Be 3
    Get-Content -LiteralPath (Join-Path $paths.Runs 'current') -Raw | Should -Be $first
    (Read-Lock $paths.Lock).runId | Should -Be $first
  }
  It 'does not write Runs/current when the lock is held by another run' {
    $paths = Get-ApPaths
    Write-Lock $paths.Lock 'other' ([DateTimeOffset]::UtcNow)
    (Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null 2>$null) | Should -Be 3
    Test-Path -LiteralPath $paths.Runs | Should -BeFalse
  }
  It 'uses run.max_duration plus 30 minutes as the stale age' {
    $paths = Get-ApPaths
    Add-Content $paths.Config "run:`n  max_duration: 1h"
    Write-Lock $paths.Lock 'old' ([DateTimeOffset]::UtcNow.AddMinutes(-91))
    (Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null) | Should -Be 0
    Write-Lock $paths.Lock 'recent' ([DateTimeOffset]::UtcNow.AddMinutes(-80))
    (Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null 2>$null) | Should -Be 3
  }
  It 'release exits 0 and removes the lock, also when none is held' {
    $paths = Get-ApPaths
    Invoke-ApCli -Command lock -Arguments @('acquire') 6>$null | Out-Null
    (Invoke-ApCli -Command lock -Arguments @('release') 6>$null) | Should -Be 0
    Test-Path -LiteralPath $paths.Lock | Should -BeFalse
    (Invoke-ApCli -Command lock -Arguments @('release') 6>$null) | Should -Be 0
  }
  It 'exits 1 on a bad action' -ForEach @(@{ A = @() }, @{ A = @('bogus') }, @{ A = @('acquire', 'x') }) {
    (Invoke-ApCli -Command lock -Arguments $A 2>$null 6>$null) | Should -Be 1
  }
}
