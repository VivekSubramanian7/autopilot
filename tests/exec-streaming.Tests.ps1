BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }

Describe 'Invoke-ApExternalStreaming' {
  BeforeEach { $script:log = Join-Path $TestDrive "sub/$([guid]::NewGuid().ToString('N')).log" }

  It 'returns the exit code and writes a redacted log (creating its folder)' {
    $r = Invoke-ApExternalStreaming -Name 'pwsh' -Arguments @('-NoProfile', '-Command', 'Write-Output ghp_abcdefghijklmnopqrstuvwxyz12; exit 2') `
      -Timeout ([timespan]::FromSeconds(30)) -LogPath $script:log 6>$null
    $r.ExitCode | Should -Be 2
    $r.TimedOut | Should -BeFalse
    $text = Get-Content -LiteralPath $script:log -Raw
    $text | Should -Match '\[REDACTED\]'
    $text | Should -Not -Match 'ghp_'
  }
  It 'logs stderr too, and writes every line to the console without -TailLines' {
    $out = @(Invoke-ApExternalStreaming -Name 'pwsh' -Arguments @('-NoProfile', '-Command', '[Console]::Error.WriteLine("to-err"); "to-out"') `
        -Timeout ([timespan]::FromSeconds(30)) -LogPath $script:log 6>&1 | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
    $out | Should -Contain 'to-err'
    $out | Should -Contain 'to-out'
    (Get-Content -LiteralPath $script:log) | Should -Contain 'to-err'
  }
  It 'calls -OnStarted with the process id once the process has started' {
    $script:seen = @()
    $r = Invoke-ApExternalStreaming -Name 'sh' -Arguments @('-c', 'echo $$') -Timeout ([timespan]::FromSeconds(30)) -LogPath $script:log `
      -OnStarted { param($ProcessId) $script:seen += $ProcessId } 6>$null
    $r.ExitCode | Should -Be 0
    $script:seen.Count | Should -Be 1
    $script:seen[0] | Should -Be ([int](Get-Content -LiteralPath $script:log | Select-Object -First 1))
  }
  It 'fix round 1: -OnExited runs once when the child exits; once it reaps a leftover holding the pipes, the child''s exit code comes back' -Skip:($IsWindows) {
    $script:calls = 0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ApExternalStreaming -Name 'sh' -Arguments @('-c', 'sleep 30 & echo $!; exit 3') -Timeout ([timespan]::FromSeconds(20)) -LogPath $script:log `
      -OnExited { $script:calls++; & /bin/kill ([int](Get-Content -LiteralPath $script:log | Select-Object -First 1)) } 6>$null
    $sw.Elapsed.TotalSeconds | Should -BeLessThan 10
    $script:calls | Should -Be 1
    $r.ExitCode | Should -Be 3
    $r.TimedOut | Should -BeFalse
  }
  It 'kills the process on timeout and returns 124' {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ApExternalStreaming -Name 'pwsh' -Arguments @('-NoProfile', '-Command', 'Start-Sleep 5') `
      -Timeout ([timespan]::FromSeconds(1)) -LogPath $script:log 6>$null
    $r.ExitCode | Should -Be 124
    $r.TimedOut | Should -BeTrue
    $sw.Elapsed.TotalSeconds | Should -BeLessThan 4.5
  }
  It 'prints only the last -TailLines lines but logs all of them' {
    $out = @(Invoke-ApExternalStreaming -Name 'pwsh' -Arguments @('-NoProfile', '-Command', '1..5 | ForEach-Object { "line$_" }') `
        -Timeout ([timespan]::FromSeconds(30)) -LogPath $script:log -TailLines 2 6>&1 |
        Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
    $out | Should -Be @('line4', 'line5')
    @(Get-Content -LiteralPath $script:log).Count | Should -Be 5
  }
  It 'passes the environment and working directory to the process' {
    $dir = Join-Path $TestDrive 'wd'
    New-Item -ItemType Directory -Path $dir | Out-Null
    $r = Invoke-ApExternalStreaming -Name 'pwsh' -Arguments @('-NoProfile', '-Command', '$env:AP_X; (Get-Location).Path') -Environment @{ AP_X = 'hello' } `
      -WorkingDirectory $dir -Timeout ([timespan]::FromSeconds(30)) -LogPath $script:log 6>$null
    $r.ExitCode | Should -Be 0
    $lines = Get-Content -LiteralPath $script:log
    $lines[0] | Should -Be 'hello'
    (Resolve-Path $lines[1]).Path | Should -Be (Resolve-Path $dir).Path
  }
  It 'Task 19A: -CleanEnvironment passes only the named variables, nothing inherited' {
    $env:AP_INHERITED = 'leak'
    try {
      $r = Invoke-ApExternalStreaming -Name '/bin/sh' -Arguments @('-c', 'echo "[$AP_INHERITED][$AP_X]"') -Environment @{ AP_X = 'hello' } `
        -CleanEnvironment -Timeout ([timespan]::FromSeconds(30)) -LogPath $script:log 6>$null
    } finally { Remove-Item Env:AP_INHERITED -ErrorAction SilentlyContinue }
    $r.ExitCode | Should -Be 0
    @(Get-Content -LiteralPath $script:log)[0] | Should -Be '[][hello]'
  }

  It 'times out (124) when the child exits but a grandchild keeps the pipes open' -Skip:($IsWindows) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ApExternalStreaming -Name 'sh' -Arguments @('-c', '(sleep 12 &) ; echo hi') -Timeout ([timespan]::FromSeconds(2)) -LogPath $script:log 6>$null
    $sw.Elapsed.TotalSeconds | Should -BeLessThan 6
    $r.ExitCode | Should -Be 124
    $r.TimedOut | Should -BeTrue
    (Get-Content -LiteralPath $script:log) | Should -Contain 'hi'
  }
  It 'times out (124) when the child closes its stdio and keeps running' -Skip:($IsWindows) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ApExternalStreaming -Name 'sh' -Arguments @('-c', 'exec >&- 2>&-; sleep 12') -Timeout ([timespan]::FromSeconds(2)) -LogPath $script:log 6>$null
    $sw.Elapsed.TotalSeconds | Should -BeLessThan 6
    $r.ExitCode | Should -Be 124
    $r.TimedOut | Should -BeTrue
  }
}
