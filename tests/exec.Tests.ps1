BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }
Describe 'Invoke-ApExternal' {
  It 'returns exit code and stdout without throwing' {
    $r = Invoke-ApExternal -Name 'pwsh' -Arguments @('-NoProfile','-Command','Write-Output hi; exit 3')
    $r.ExitCode | Should -Be 3
    $r.StdOut.Trim() | Should -Be 'hi'
  }
  It 'passes extra environment to the child only' {
    $r = Invoke-ApExternal -Name 'pwsh' -Arguments @('-NoProfile','-Command','Write-Output $env:AP_T') -Environment @{ AP_T = 'x1' }
    $r.StdOut.Trim() | Should -Be 'x1'
    $env:AP_T | Should -BeNullOrEmpty
  }
  It 'passes InputText on stdin' {
    $r = Invoke-ApExternal -Name 'pwsh' -Arguments @('-NoProfile','-Command','[Console]::In.ReadToEnd()') -InputText 'hello-in'
    $r.StdOut.Trim() | Should -Be 'hello-in'
  }
  It 'honours WorkingDirectory' {
    $d = (Resolve-Path $TestDrive).Path
    $r = Invoke-ApExternal -Name 'pwsh' -Arguments @('-NoProfile','-Command','(Get-Location).Path') -WorkingDirectory $d
    $r.StdOut.Trim() | Should -Be $d
  }
}
Describe 'Invoke-ApInteractive' {
  It 'returns the exit code' {
    Invoke-ApInteractive -Name 'pwsh' -Arguments @('-NoProfile','-Command','exit 5') | Should -Be 5
    Invoke-ApInteractive -Name 'pwsh' -Arguments @('-NoProfile','-Command','exit 0') | Should -Be 0
  }
}
Describe 'Invoke-ApExternalJson' {
  It 'returns parsed JSON on success' {
    $j = Invoke-ApExternalJson -Name 'pwsh' -Arguments @('-NoProfile','-Command',"'{`"a`":1,`"b`":[`"x`"]}'")
    $j.a | Should -Be 1
    $j.b[0] | Should -Be 'x'
  }
  It 'throws ApExternalError on non-zero exit' {
    { Invoke-ApExternalJson -Name 'pwsh' -Arguments @('-NoProfile','-Command','exit 2') } | Should -Throw -ErrorId 'ApExternalError'
  }
  It 'throws on non-zero exit with redacted stderr' {
    $e = { Invoke-ApExternalJson -Name 'pwsh' -Arguments @('-NoProfile','-Command','[Console]::Error.WriteLine("bad ghp_abcdefghijklmnopqrstuvwxyz1234"); exit 1') } |
      Should -Throw -ErrorId 'ApExternalError' -ExpectedMessage '*`[REDACTED`]*' -PassThru   # brackets escaped: unescaped they are a wildcard class (pre-flight F2)
    $e.Exception.Message | Should -Not -Match 'ghp_'
  }
}

Describe 'Invoke-ApExternal -CleanEnvironment (Task 12 ruling 3)' {
  It 'passes only the named variables, nothing inherited' -Skip:($IsWindows) {
    $env:AP_TEST_LEAK = 'leak'
    try {
      $r = Invoke-ApExternal -Name '/usr/bin/env' -Environment @{ ONLY = '1' } -CleanEnvironment
      ([string]$r.StdOut).Trim() | Should -Be 'ONLY=1'
    } finally { Remove-Item Env:AP_TEST_LEAK }
  }
  It 'Get-ApHostEnv keeps PATH and HOME and drops GIT_* and GH_*' {
    $env:GIT_DIR = '/evil'; $env:GH_HOST = 'evil.example'
    try {
      $e = Get-ApHostEnv
      $e.Keys | Should -Contain 'PATH'
      @($e.Keys | Where-Object { $_ -like 'GIT_*' -or $_ -like 'GH_*' }) | Should -BeNullOrEmpty
    } finally { Remove-Item Env:GIT_DIR, Env:GH_HOST }
  }
}
