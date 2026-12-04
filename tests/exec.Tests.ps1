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
}
Describe 'Invoke-ApExternalJson' {
  It 'throws on non-zero exit with redacted stderr' -Skip {   # -Skip until Task 2 (pre-flight F1)
    $e = { Invoke-ApExternalJson -Name 'pwsh' -Arguments @('-NoProfile','-Command','[Console]::Error.WriteLine("bad ghp_abcdefghijklmnopqrstuvwxyz1234"); exit 1') } |
      Should -Throw -ErrorId 'ApExternalError' -ExpectedMessage '*`[REDACTED`]*' -PassThru   # brackets escaped: unescaped they are a wildcard class (pre-flight F2)
    $e.Exception.Message | Should -Not -Match 'ghp_'
  }
}
