BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:ap = (Resolve-Path (Join-Path $PSScriptRoot '../autopilot.ps1')).Path
  $script:savedHome = $env:AUTOPILOT_HOME
  $env:AUTOPILOT_HOME = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'h')).FullName

  # Runs the real shim as a child process, as a worker's shell would, and returns its exit code, stdout and stderr.
  function script:Invoke-Shim([string[]]$Arguments) {
    $out = Join-Path $TestDrive "out-$([guid]::NewGuid().ToString('N')).txt"
    $err = Join-Path $TestDrive "err-$([guid]::NewGuid().ToString('N')).txt"
    $p = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList (@('-NoProfile', '-File', $script:ap) + $Arguments) `
      -NoNewWindow -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    @{
      Code      = $p.ExitCode
      Out       = [IO.File]::ReadAllText($out)
      Err       = [IO.File]::ReadAllText($err)
      ErrLines  = @([IO.File]::ReadAllLines($err))
    }
  }

  function script:Assert-PlainStderr($R) {
    $R.Err.Contains([char]0x1B) | Should -BeFalse -Because 'stderr must carry no ANSI escape codes'
    $R.Err | Should -Not -Match 'Write-Error:'
    $R.Err | Should -Not -Match '~~~'
    $R.Err | Should -Not -Match '(?m)^\s*Line \|'
  }
}

AfterAll {
  if ($null -eq $script:savedHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:savedHome }
}

# Workers read autopilot's own exit codes by a stderr line that starts 'autopilot sandbox:', so the shim must print
# every error autopilot writes as one plain line: no error view, no source location, no colour, no wrapping.
Describe 'autopilot.ps1 writes errors as plain stderr lines' {
  It 'sandbox with no arguments: exit 1 and a plain "autopilot sandbox:" line' {
    $r = Invoke-Shim @('sandbox')
    $r.Code | Should -Be 1
    @($r.ErrLines | Where-Object { $_.StartsWith('autopilot sandbox:', [StringComparison]::Ordinal) }).Count | Should -Be 1
    Assert-PlainStderr $r
  }

  It 'sandbox run with an unknown item: exit 1 and a plain "autopilot sandbox:" line' {
    $r = Invoke-Shim @('sandbox', 'run', '--item', 'zz/1', '--', 'test')
    $r.Code | Should -Be 1
    @($r.ErrLines | Where-Object { $_.StartsWith('autopilot sandbox:', [StringComparison]::Ordinal) }).Count | Should -Be 1
    Assert-PlainStderr $r
  }

  It 'sandbox run with a bad option: exit 1 and a plain "autopilot sandbox:" line' {
    $r = Invoke-Shim @('sandbox', 'run', '-v', '/:/h', '--item', 'r1/3', '--', 'test')
    $r.Code | Should -Be 1
    $r.ErrLines[0] | Should -BeLikeExactly 'autopilot sandbox: run: *'
    Assert-PlainStderr $r
  }

  It 'keeps a long message on one line (no wrapping)' {
    $long = 'r' + ('x' * 300)
    $r = Invoke-Shim @('sandbox', 'run', '--item', "$long/1", '--', 'test')
    $r.Code | Should -Be 1
    @($r.ErrLines | Where-Object { $_.StartsWith('autopilot sandbox:') -and $_.Contains($long) }).Count | Should -Be 1
  }

  It 'redacts secrets in error lines' {
    $token = 'ghp_' + ('A' * 30)
    $r = Invoke-Shim @('sandbox', 'run', '--item', "$token/1", '--', 'test')
    $r.Code | Should -Be 1
    $r.Err | Should -Not -Match 'ghp_A'
    $r.Err | Should -Match '\[REDACTED\]'
  }

  It 'lock with a bad action: exit 1 and a plain "autopilot lock:" line' {
    $r = Invoke-Shim @('lock', 'bogus')
    $r.Code | Should -Be 1
    $r.ErrLines[0] | Should -BeLikeExactly 'autopilot lock: usage: *'
    Assert-PlainStderr $r
  }

  It 'queue with a bad phase: exit 1 and a plain "autopilot queue:" line' {
    $r = Invoke-Shim @('queue', '--phase', 'x')
    $r.Code | Should -Be 1
    $r.ErrLines[0] | Should -BeExactly 'autopilot queue: --phase needs plan or work.'
    Assert-PlainStderr $r
  }

  It 'leaves stdout unchanged and stderr empty on success' {
    $r = Invoke-Shim @('help')
    $r.Code | Should -Be 0
    $r.Out | Should -Match '(?m)^\s+sandbox\s'
    $r.Out.Contains([char]0x1B) | Should -BeFalse
    $r.Err | Should -BeNullOrEmpty
  }
}
