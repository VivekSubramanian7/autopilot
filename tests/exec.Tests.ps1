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

Describe 'C1: the host git hardening pins' {
  It 'Get-ApGitHardEnv sets GIT_CONFIG_NOSYSTEM and pins credential.helper (reset, then gh only) and an empty core.askPass' {
    $e = Get-ApGitHardEnv
    $e['GIT_CONFIG_NOSYSTEM'] | Should -Be '1'
    $pairs = @(for ($i = 0; $i -lt [int]$e['GIT_CONFIG_COUNT']; $i++) { ,@($e["GIT_CONFIG_KEY_$i"], $e["GIT_CONFIG_VALUE_$i"]) })
    $helpers = @($pairs | Where-Object { $_[0] -ceq 'credential.helper' } | ForEach-Object { $_[1] })
    $helpers | Should -Be @('', '!gh auth git-credential')
    @($pairs | Where-Object { $_[0] -ceq 'core.askPass' } | ForEach-Object { $_[1] }) | Should -Be @('')
    (Get-ApHardHostEnv)['GIT_CONFIG_NOSYSTEM'] | Should -Be '1'
  }
  It 'sets GIT_NO_REPLACE_OBJECTS=1 for every hardened host git, and the worktree env keeps it' {
    (Get-ApGitHardEnv)['GIT_NO_REPLACE_OBJECTS'] | Should -Be '1'
    (Get-ApHardHostEnv)['GIT_NO_REPLACE_OBJECTS'] | Should -Be '1'
    (& (Get-Module Autopilot) { Get-WtHardEnv })['GIT_NO_REPLACE_OBJECTS'] | Should -Be '1'
    (& (Get-Module Autopilot) { Get-PushGitEnv })['GIT_NO_REPLACE_OBJECTS'] | Should -Be '1'
  }
  It 'beats a hostile user config: only gh''s credential helper runs and no askpass remains (real git, a fake gh)' -Skip:($IsWindows) {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $home_ = Join-Path $root 'home'
    $bin = Join-Path $root 'bin'
    New-Item -ItemType Directory -Path $home_, $bin | Out-Null
    Set-Content (Join-Path $home_ '.gitconfig') ("[credential]`n`thelper = !touch $root/pwned-helper`n[credential `"https://github.com`"]`n`thelper = !touch $root/pwned-url`n" +
      "[core]`n`taskPass = $root/pwned-askpass`n")
    Set-Content (Join-Path $bin 'gh') "#!/bin/sh`necho username=u`necho password=from-fake-gh`n"
    & chmod +x (Join-Path $bin 'gh')
    $e = Get-ApHardHostEnv
    $e['HOME'] = $home_
    $e['PATH'] = "${bin}:/usr/bin:/bin"
    $e['GIT_TERMINAL_PROMPT'] = '0'
    $r = Invoke-ApExternal -Name 'git' -Arguments @('credential', 'fill') -InputText "protocol=https`nhost=github.com`n`n" -Environment $e -CleanEnvironment
    [string]$r.StdOut | Should -Match 'password=from-fake-gh'
    Test-Path (Join-Path $root 'pwned-helper') | Should -BeFalse
    Test-Path (Join-Path $root 'pwned-url') | Should -BeFalse
    ([string](Invoke-ApExternal -Name 'git' -Arguments @('config', 'core.askPass') -Environment $e -CleanEnvironment).StdOut).Trim() | Should -Be ''
  }
}
