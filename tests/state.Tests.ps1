BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }
Describe 'Read-ApState and Save-ApState' {
  BeforeEach { $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'returns the defaults when the file is missing' {
    $s = Read-ApState
    $s.logIssues | Should -BeOfType [hashtable]
    $s.logIssues.Count | Should -Be 0
    @($s.managedDenyRules).Count | Should -Be 0
    @($s.managedAllowRules).Count | Should -Be 0
    @($s.managedAgentFiles).Count | Should -Be 0
    $s.lastAudit.Count | Should -Be 0
    $s.schedule | Should -BeNullOrEmpty
    @($s.skippedSteps).Count | Should -Be 0
    $s.Keys | Should -Contain 'schedule'
    $s.Keys | Should -Contain 'agentUser'
    $s.agentUser | Should -BeNullOrEmpty
    $s.useCurrentAccount | Should -BeFalse
  }
  It 'refuses to save a state that contains a secret' {
    $s = Read-ApState
    $s.schedule = @{ Id = 'sk-ant-abcdefghijklmnopqrstuvwxyz' }
    { Save-ApState -State $s } | Should -Throw -ErrorId 'ApStateError'
    Test-Path (Get-ApPaths).State | Should -BeFalse
  }
  It 'saves atomically, leaving no temp file' {
    Save-ApState -State (Read-ApState)
    @(Get-ChildItem $env:AUTOPILOT_HOME -Force | Where-Object Name -like '*.tmp').Count | Should -Be 0
  }
  It 'round-trips lastAudit' {
    $s = Read-ApState
    $s.lastAudit['o/r'] = '2026-12-01T10:00:00Z'
    Save-ApState -State $s
    (Read-ApState).lastAudit['o/r'] | Should -Be '2026-12-01T10:00:00Z'
  }
  It 'fills missing fields from the defaults when reading an older file' {
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).State '{"lastAudit":{"o/r":"2026-12-01T10:00:00Z"}}'
    $s = Read-ApState
    $s.lastAudit['o/r'] | Should -Be '2026-12-01T10:00:00Z'
    $s.Keys | Should -Contain 'skippedSteps'
  }
  It 'throws ApStateError for a file that is not JSON' {
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).State '{nope'
    { Read-ApState } | Should -Throw -ErrorId 'ApStateError'
  }
}

Describe 'Read-ApState run fields (Task 14A)' {
  BeforeEach { $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }
  It 'defaults paused false, consecutiveFailures 0, pausedAt and lastRun empty' {
    $s = Read-ApState
    $s.paused | Should -BeFalse
    $s.consecutiveFailures | Should -Be 0
    $s.Keys | Should -Contain 'pausedAt'
    $s.Keys | Should -Contain 'lastRun'
    $s.pausedAt | Should -BeNullOrEmpty
    $s.lastRun | Should -BeNullOrEmpty
  }
}

Describe 'Update-ApState (controller ruling 3)' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:lock = Join-Path $env:AUTOPILOT_HOME 'state.lock'
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 're-reads the state, applies the mutation, saves it and releases the lock' {
    Save-ApState -State (Read-ApState)
    $s = Read-ApState; $s.useCurrentAccount = $true; Save-ApState -State $s   # written by someone else after our read
    Update-ApState -Mutate { param($State) $State['consecutiveFailures'] = 2 } | Out-Null
    $r = Read-ApState
    $r.consecutiveFailures | Should -Be 2
    $r.useCurrentAccount | Should -BeTrue
    Test-Path -LiteralPath $script:lock | Should -BeFalse
  }
  It 'releases the lock when the mutation throws, and saves nothing' {
    { Update-ApState -Mutate { param($State) $State['paused'] = $true; throw 'boom' } } | Should -Throw '*boom*'
    Test-Path -LiteralPath $script:lock | Should -BeFalse
    (Read-ApState).paused | Should -BeFalse
  }
  It 'replaces a lock older than 30 seconds' {
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    $old = [DateTimeOffset]::UtcNow.AddSeconds(-45).ToString('o')
    Set-Content -LiteralPath $script:lock -Value "{`"runId`":`"state`",`"startedAt`":`"$old`",`"pid`":1}"
    Update-ApState -Mutate { param($State) $State['consecutiveFailures'] = 1 } | Out-Null
    (Read-ApState).consecutiveFailures | Should -Be 1
    Test-Path -LiteralPath $script:lock | Should -BeFalse
    @(Get-ChildItem $env:AUTOPILOT_HOME -Force -Filter 'state.lock.stale-*').Count | Should -Be 0
  }
  It 'gives up with ApStateError while a fresh lock is held, leaving that lock alone' {
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    $now = [DateTimeOffset]::UtcNow.ToString('o')
    Set-Content -LiteralPath $script:lock -Value "{`"runId`":`"state`",`"startedAt`":`"$now`",`"pid`":1}"
    InModuleScope Autopilot { $script:ApStateLockWait = [timespan]::FromMilliseconds(300) }
    try { { Update-ApState -Mutate { param($State) $State['paused'] = $true } } | Should -Throw -ErrorId 'ApStateError' }
    finally { InModuleScope Autopilot { $script:ApStateLockWait = [timespan]::FromSeconds(5) } }
    Test-Path -LiteralPath $script:lock | Should -BeTrue
    (Read-ApState).paused | Should -BeFalse
  }
  It 'two concurrent writers both land (thread jobs)' {
    Save-ApState -State (Read-ApState)
    $module = (Resolve-Path "$PSScriptRoot/../Autopilot.psd1").Path
    $work = {
      param($Module, $Key)
      Import-Module $Module -Force
      foreach ($i in 1..5) {
        Update-ApState -Mutate {
          param($State)
          if ($State['lastAudit'] -isnot [System.Collections.IDictionary]) { $State['lastAudit'] = @{} }
          $n = [int]$State['consecutiveFailures']
          Start-Sleep -Milliseconds 30   # widen the read-modify-write window: without the lock, updates get lost
          $State['consecutiveFailures'] = $n + 1
          $State['lastAudit']["$Key/$i"] = 'x'
        }.GetNewClosure() | Out-Null
      }
    }
    $jobs = @('a', 'b' | ForEach-Object { Start-ThreadJob -ScriptBlock $work -ArgumentList $module, $_ })
    $jobs | Wait-Job -Timeout 60 | Out-Null
    $jobs | Receive-Job -ErrorAction Stop | Out-Null
    $jobs | Remove-Job -Force
    $s = Read-ApState
    $s.consecutiveFailures | Should -Be 10
    $s.lastAudit.Count | Should -Be 10
  }
}
