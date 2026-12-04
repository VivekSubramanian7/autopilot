BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }   # pre-flight F3
Describe 'Get-ApPaths' {
  AfterAll { Remove-Item Env:AUTOPILOT_HOME, Env:AUTOPILOT_TOOLKIT -ErrorAction SilentlyContinue }   # pre-flight F3
  It 'honours AUTOPILOT_HOME' {
    $env:AUTOPILOT_HOME = 'TestDrive:/ap'
    (Get-ApPaths).Config | Should -Be (Join-Path 'TestDrive:/ap' 'config.yaml')
    (Get-ApPaths).Lock   | Should -Be (Join-Path 'TestDrive:/ap' 'run.lock')
  }
  It 'defaults to the platform data dir' {
    Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue
    (Get-ApPaths).Home | Should -Be (Get-ApPlatformPaths).DataDir
  }
  It 'honours AUTOPILOT_TOOLKIT' {
    $env:AUTOPILOT_TOOLKIT = 'TestDrive:/tk'
    (Get-ApPaths).Toolkit | Should -Be 'TestDrive:/tk'
    Remove-Item Env:AUTOPILOT_TOOLKIT
    (Get-ApPaths).Toolkit | Should -Be (Get-ApPlatformPaths).ToolkitDir
  }
}
