BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  $script:installSh = Join-Path $script:root 'install.sh'
  $script:stubs = Join-Path $PSScriptRoot 'stubs/install-sh'
  $script:sha = '0123456789abcdef0123456789abcdef01234567'

  # Runs `zsh install.sh <args>` with a fully controlled environment (nothing inherited).
  function script:Invoke-Install {
    param([string[]]$Arguments = @('--dry-run', '--ref', 'main', '--owner', 'tester'), [hashtable]$Env = @{}, [string]$StubDir = $script:stubs, [string]$Version)
    $id = [guid]::NewGuid().ToString('N')
    $toolkit = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "tk-$id/autopilot")).FullName
    $home1 = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "home-$id")).FullName
    $sudoLog = Join-Path $TestDrive "sudo-$id.log"
    if ($Version) { Set-Content -LiteralPath (Join-Path $toolkit 'VERSION') -Value $Version }
    $e = @{
      PATH = "${StubDir}:/bin:/usr/bin"; AUTOPILOT_INSTALL_KEEP_PATH = '1'; AUTOPILOT_TOOLKIT = $toolkit
      HOME = $home1; STUB_SUDO_LOG = $sudoLog
    }
    foreach ($k in $Env.Keys) { $e[$k] = $Env[$k] }
    $r = Invoke-ApExternal -Name '/bin/zsh' -Arguments (@($script:installSh) + $Arguments) -Environment $e -CleanEnvironment
    [pscustomobject]@{
      Code = $r.ExitCode; Out = $r.StdOut; Err = $r.StdErr; All = $r.StdOut + $r.StdErr
      Toolkit = $toolkit; SudoLog = $sudoLog
    }
  }

  function script:Get-LauncherText([string]$Prefix, [string]$Pwsh) {
    $args1 = @('-c', 'source "$1"; launcher_text "$2" "${3:-}"', 'x', $script:installSh, $Prefix)
    if ($Pwsh) { $args1 += $Pwsh }
    $r = Invoke-ApExternal -Name '/bin/zsh' -Arguments $args1 -Environment @{ AUTOPILOT_INSTALL_NO_MAIN = '1'; PATH = '/bin:/usr/bin' } -CleanEnvironment
    $r.ExitCode | Should -Be 0 -Because $r.StdErr
    $r.StdOut
  }
}

Describe 'install.sh static checks' {
  It 'zsh -n install.sh exits 0' {
    $r = Invoke-ApExternal -Name '/bin/zsh' -Arguments @('-n', $script:installSh)
    $r.ExitCode | Should -Be 0 -Because $r.StdErr
  }
  It 'tools/lint.ps1 exits 0' {
    $r = Invoke-ApExternal -Name (Get-Process -Id $PID).Path -Arguments @('-NoProfile', '-File', (Join-Path $script:root 'tools/lint.ps1'))
    $r.ExitCode | Should -Be 0 -Because ($r.StdOut + $r.StdErr)
  }
}

Describe 'install.sh admin phase (dry run)' {
  It 'prints every action in order and runs nothing' {
    $r = Invoke-Install
    $r.Code | Should -Be 0 -Because $r.All
    $lines = @($r.Out -split "`n")
    $want = @(
      '+ brew install powershell'
      '+ brew install gh git colima docker ripgrep'
      "+ sudo sysadminctl -addUser agent -fullName 'autopilot agent' -password -"
      "+ sudo chown -R root:wheel $($r.Toolkit)"
      "+ sudo /opt/homebrew/bin/pwsh -c 'Install-Module powershell-yaml -Scope AllUsers -Force'"
      '+ sudo pmset -a sleep 0 disksleep 0 autorestart 1'
    )
    $at = -1
    foreach ($w in $want) {
      $i = [array]::IndexOf($lines, $w)
      $i | Should -BeGreaterThan $at -Because "missing or out of order: $w`n$($r.Out)"
      $at = $i
    }
    $lines | Where-Object { $_ -match 'Log in as agent' } | Should -Not -BeNullOrEmpty
    (@($lines | Where-Object { $_ -match 'Log in as agent' })[0]) | Should -Be ($lines | Where-Object { $_ -match 'Log in as agent' } | Select-Object -Last 1)
    [array]::IndexOf($lines, @($lines | Where-Object { $_ -match 'Log in as agent' })[0]) | Should -BeGreaterThan $at
    Test-Path -LiteralPath $r.SudoLog | Should -BeFalse -Because 'a dry run executes nothing'
  }
  It 'prints the toolkit writes as sudo tee lines' {
    $r = Invoke-Install
    $r.Out | Should -Match '(?m)^\+ sudo tee /usr/local/bin/autopilot$'
    $r.Out | Should -Match "(?m)^\+ sudo tee $([regex]::Escape($r.Toolkit))/VERSION$"
    $r.Out | Should -Match '(?m)^\+ sudo tee /etc/paths\.d/autopilot$'
  }
  It 'with no brew: exit 1 and prints the official Homebrew install line' {
    $d = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'nobrew')
    foreach ($f in Get-ChildItem $script:stubs | Where-Object Name -ne 'brew') { New-Item -ItemType SymbolicLink -Path (Join-Path $d $f.Name) -Target $f.FullName | Out-Null }
    $r = Invoke-Install -StubDir $d.FullName
    $r.Code | Should -Be 1
    $r.All | Should -Match 'raw\.githubusercontent\.com/Homebrew/install'
  }
  It 'macOS 12: exit 1 and mentions macOS 13' {
    $r = Invoke-Install -Env @{ STUB_MACOS = '12.7' }
    $r.Code | Should -Be 1
    $r.All | Should -Match 'macOS 13'
  }
  It 'with --ref v1 downloads by commit SHA, never refs/heads' {
    $r = Invoke-Install -Arguments @('--dry-run', '--ref', 'v1', '--owner', 'tester')
    $r.Code | Should -Be 0 -Because $r.All
    $r.Out | Should -Match ([regex]::Escape("codeload.github.com/tester/autopilot/tar.gz/$($script:sha)"))
    $r.Out | Should -Not -Match 'refs/heads'
  }
  It 'a failed commit lookup: exit 1 with a could-not-resolve message' {
    $r = Invoke-Install -Env @{ STUB_CURL_FAIL = '1' }
    $r.Code | Should -Be 1
    $r.All | Should -Match 'could not resolve'
  }
  It 'refuses a dangerous AUTOPILOT_TOOLKIT before any sudo line' {
    foreach ($bad in '/', '/usr', '/usr/local', '/tmp/../etc', 'relative/dir', '/tmp/autopilot/..', '/autopilot', '///autopilot') {
      $r = Invoke-Install -Env @{ AUTOPILOT_TOOLKIT = $bad }
      $r.Code | Should -Be 1 -Because $bad
      $r.Out | Should -Not -Match '\+ sudo rm' -Because $bad
    }
  }
  It 'rejects an unsafe ref' {
    $r = Invoke-Install -Arguments @('--dry-run', '--ref', 'a;b', '--owner', 'tester')
    $r.Code | Should -Be 1
  }
}

Describe 'install.sh user phase (dry run)' {
  It 'without pwsh: exit 1 and asks for an admin run' {
    $r = Invoke-Install -Env @{ STUB_GROUPS = 'staff'; STUB_USER = 'agent'; STUB_NO_PWSH = '1' } -Version 'main abc123'
    $r.Code | Should -Be 1
    $r.All | Should -Match 'run the same line once more as an admin user'
  }
  It 'as agent: installs Claude Code then runs setup' {
    $r = Invoke-Install -Env @{ STUB_GROUPS = 'staff'; STUB_USER = 'agent' } -Version 'main abc123'
    $r.Code | Should -Be 0 -Because $r.All
    $a = "+ /bin/zsh -c 'curl -fsSL https://claude.ai/install.sh | bash'"
    $b = '+ /usr/local/bin/autopilot setup'
    $lines = @($r.Out -split "`n")
    $lines | Should -Contain $a
    $lines | Should -Contain $b
    [array]::IndexOf($lines, $b) | Should -BeGreaterThan ([array]::IndexOf($lines, $a))
    $r.Out | Should -Not -Match 'codeload'
  }
  It 'a VERSION for another ref: exit 1 and asks for an admin run' {
    $r = Invoke-Install -Env @{ STUB_GROUPS = 'staff'; STUB_USER = 'agent' } -Version 'v1 abc123'
    $r.Code | Should -Be 1
    $r.All | Should -Match 'run the same line once more as an admin user'
  }
  It 'not agent but agent exists: exit 1 and says to log in as agent' {
    $r = Invoke-Install -Env @{ STUB_GROUPS = 'staff'; STUB_USER = 'someone'; STUB_USER_EXISTS = '1' } -Version 'main abc123'
    $r.Code | Should -Be 1
    $r.All | Should -Match 'log in as agent'
  }
  It 'no agent user and answer y: sets useCurrentAccount and goes on' {
    $r = Invoke-Install -Env @{ STUB_GROUPS = 'staff'; STUB_USER = 'someone'; AUTOPILOT_INSTALL_ANSWER = 'y' } -Version 'main abc123'
    $r.Code | Should -Be 0 -Because $r.All
    $r.Out | Should -Match '(?m)^\+ /usr/local/bin/autopilot state set useCurrentAccount true$'
    $r.Out | Should -Match '(?m)^\+ /usr/local/bin/autopilot setup$'
  }
  It 'no agent user and answer n: exit 1 with the admin-phase instruction' {
    $r = Invoke-Install -Env @{ STUB_GROUPS = 'staff'; STUB_USER = 'someone'; AUTOPILOT_INSTALL_ANSWER = 'n' } -Version 'main abc123'
    $r.Code | Should -Be 1
    $r.All | Should -Match 'admin'
    $r.Out | Should -Not -Match 'autopilot setup'
  }
}

Describe 'install.sh launcher' {
  It 'is a scrubbed-environment launcher with an absolute pwsh path' {
    $t = Get-LauncherText '/opt/homebrew'
    @($t -split "`n")[0] | Should -BeExactly '#!/bin/zsh -f'
    $t | Should -Match 'env -i'
    $t | Should -Not -Match 'AUTOPILOT_HOME'
    $t | Should -Match '/opt/homebrew/bin/pwsh -NoProfile -File /usr/local/lib/autopilot/autopilot\.ps1 "\$@"'
    $t | Should -Match '/usr/local/bin:/opt/homebrew/bin:'
  }
  It 'passes only the allowlisted variables to pwsh' {
    $stub = Join-Path $TestDrive 'fakepwsh'
    Set-Content -LiteralPath $stub -Value "#!/bin/zsh -f`n/usr/bin/env`nprint -r -- ARGS: `"`$@`""
    $launcher = Join-Path $TestDrive 'autopilot-launcher'
    Set-Content -LiteralPath $launcher -Value (Get-LauncherText '/opt/homebrew' $stub) -NoNewline
    Invoke-ApExternal -Name '/bin/chmod' -Arguments @('+x', $stub, $launcher) | Out-Null
    $r = Invoke-ApExternal -Name $launcher -Arguments @('setup') -CleanEnvironment -Environment @{
      AUTOPILOT_HOME = '/evil'; AUTOPILOT_TOOLKIT = '/evil2'; FOO = 'bar'; DOCKER_HOST = 'x'; HOME = '/home/someone'; TERM = 'xterm'
    }
    $r.ExitCode | Should -Be 0 -Because $r.StdErr
    $r.StdOut | Should -Not -Match 'AUTOPILOT_'
    $r.StdOut | Should -Not -Match 'FOO='
    $r.StdOut | Should -Not -Match 'DOCKER_HOST'
    $r.StdOut | Should -Not -Match '(?m)^HOME=/home/someone$'
    $r.StdOut | Should -Match '(?m)^TERM=xterm$'
    $r.StdOut | Should -Not -Match '(?m)^USER='
    $r.StdOut | Should -Match '(?m)^ARGS: -NoProfile -File /usr/local/lib/autopilot/autopilot\.ps1 setup$'
  }
  It 'I3: sets HOME from the user database and TMPDIR from the system, never from the caller' {
    $stub = Join-Path $TestDrive 'fakepwsh3'
    Set-Content -LiteralPath $stub -Value "#!/bin/sh`n/usr/bin/env"
    $launcher = Join-Path $TestDrive 'autopilot-launcher3'
    Set-Content -LiteralPath $launcher -Value (Get-LauncherText '/opt/homebrew' $stub) -NoNewline
    Invoke-ApExternal -Name '/bin/chmod' -Arguments @('+x', $stub, $launcher) | Out-Null
    $me = ([string](Invoke-ApExternal -Name '/usr/bin/id' -Arguments @('-un')).StdOut).Trim()
    $realHome = (([string](Invoke-ApExternal -Name '/usr/bin/dscl' -Arguments @('.', '-read', "/Users/$me", 'NFSHomeDirectory')).StdOut) -replace '^NFSHomeDirectory:\s*', '').Trim()
    $realTmp = ([string](Invoke-ApExternal -Name '/usr/bin/getconf' -Arguments @('DARWIN_USER_TEMP_DIR')).StdOut).Trim()
    $realHome | Should -Not -BeNullOrEmpty
    foreach ($envSet in @(@{ HOME = '/evil'; TMPDIR = '/evil-tmp' }, @{})) {
      $r = Invoke-ApExternal -Name $launcher -CleanEnvironment -Environment $envSet
      $r.ExitCode | Should -Be 0 -Because $r.StdErr
      $r.StdOut | Should -Match "(?m)^HOME=$([regex]::Escape($realHome))$"
      $r.StdOut | Should -Match "(?m)^TMPDIR=$([regex]::Escape($realTmp))$"
      $r.StdOut | Should -Not -Match '/evil'
      $r.StdOut | Should -Match "(?m)^PATH=.*:$([regex]::Escape($realHome))/\.local/bin:"
    }
  }
  It 'passes no variable the caller did not export (no COLUMNS, LINES or invented LOGNAME; LOGNAME kept only when it is the real user)' {
    $stub = Join-Path $TestDrive 'fakepwsh2'
    Set-Content -LiteralPath $stub -Value "#!/bin/sh`n/usr/bin/env"
    $launcher = Join-Path $TestDrive 'autopilot-launcher2'
    Set-Content -LiteralPath $launcher -Value (Get-LauncherText '/opt/homebrew' $stub) -NoNewline
    Invoke-ApExternal -Name '/bin/chmod' -Arguments @('+x', $stub, $launcher) | Out-Null
    $r = Invoke-ApExternal -Name $launcher -CleanEnvironment -Environment @{ HOME = '/home/someone' }
    $r.ExitCode | Should -Be 0 -Because $r.StdErr
    $r.StdOut | Should -Not -Match '(?m)^(COLUMNS|LINES|LOGNAME)='
    $r = Invoke-ApExternal -Name $launcher -CleanEnvironment -Environment @{ HOME = '/home/someone'; LOGNAME = [Environment]::UserName }
    $r.ExitCode | Should -Be 0 -Because $r.StdErr
    $r.StdOut | Should -Match "(?m)^LOGNAME=$([regex]::Escape([Environment]::UserName))"
  }

  It 'removes its download folder at exit, with no "parameter not set" noise' {
    $mark = Join-Path $TestDrive 'tmpmark'
    $code = 'm=$2; source "$1"; setopt err_exit no_unset; f() { make_tmp }; g() { : }; f; [[ -d $TMP_DIR ]] || { print -u2 "gone after make_tmp"; exit 3 }; print x > $TMP_DIR/file; g; [[ -f $TMP_DIR/file ]] || exit 4; print -r -- $TMP_DIR > "$m"; exit 0'
    $r = Invoke-ApExternal -Name '/bin/zsh' -Arguments @('-c', $code, 'x', $script:installSh, $mark) -Environment @{ AUTOPILOT_INSTALL_NO_MAIN = '1'; PATH = '/bin:/usr/bin' } -CleanEnvironment
    $r.ExitCode | Should -Be 0 -Because "$($r.StdErr) (3 = folder gone right after make_tmp)"
    $r.StdErr | Should -Not -Match 'parameter not set'
    $dir = (Get-Content -LiteralPath $mark -Raw).Trim()
    $dir | Should -Not -BeNullOrEmpty
    Test-Path -LiteralPath $dir | Should -BeFalse
  }
}
