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
