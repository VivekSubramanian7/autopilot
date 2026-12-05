BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }   # pre-flight F3
Describe 'Get-ApPlatform' {
  AfterEach { Remove-Item Env:AUTOPILOT_PLATFORM -ErrorAction SilentlyContinue }
  It 'is macos on the Mac' -Skip:(-not $IsMacOS) { Get-ApPlatform | Should -Be 'macos' }
  It 'throws on anything else' { $env:AUTOPILOT_PLATFORM = 'linux'; { Get-ApPlatform } | Should -Throw -ExpectedMessage '*unsupported OS*' }
}
Describe 'macOS adapter' -Skip:(-not $IsMacOS) {
  It 'has the fixed toolkit and launcher' { $p = Get-ApPlatformPaths; $p.ToolkitDir | Should -Be '/usr/local/lib/autopilot'; $p.LauncherPath | Should -Be '/usr/local/bin/autopilot' }
  It 'defaults the workspace under home' { (Get-ApPlatformPaths).DefaultWorkspace | Should -Be (Join-Path $HOME 'agent/repos') }
  It 'denies the Keychains folder' { (Get-ApPlatformPaths).SecretReadDenyPaths | Should -Contain '~/Library/Keychains' }
  It 'denies the Docker-host tools' { (Get-ApPlatformDefaults).DenyCommands | Should -Be @('docker','colima','limactl','launchctl','sudo') }
  It 'points docker at Colima' { (Get-ApDockerContext).Env.DOCKER_HOST | Should -BeLike 'unix://*/.colima/default/docker.sock' }
}
Describe 'core has no OS checks' {
  It 'uses $IsMacOS/$IsWindows only in lib/platform' {
    Get-ChildItem "$PSScriptRoot/../lib" -Recurse -Filter *.ps1 |
      Where-Object { $_.FullName -notmatch '[\\/]lib[\\/]platform[\\/]' } |
      Select-String -Pattern '\$Is(MacOS|Windows|Linux)\b' | Should -BeNullOrEmpty
  }
}
Describe 'help' {
  It 'lists every command' { $out = Invoke-ApCli -Command help -Arguments @() 6>&1 | Out-String
    foreach ($c in 'setup','apply','doctor','test','run','resume','queue','lock','plan','scope','sweep','worktree','sandbox','map','state','help') { $out | Should -Match "(?m)^\s+$c\s" } }
  It 'returns 0 for help' { Invoke-ApCli -Command help -Arguments @() 6>$null | Should -Be 0 }
  It 'returns 1 for an unknown command' { Invoke-ApCli -Command bogus -Arguments @() 6>$null | Should -Be 1 }
}
Describe 'autopilot.ps1 argument passing' {
  BeforeAll { $script:ap = Join-Path $PSScriptRoot '../autopilot.ps1'; $env:AUTOPILOT_HOME = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'h')).FullName }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }
  It 'does not let -v or -c hijack help' {
    $out = & pwsh -NoProfile -File $script:ap help -v -c | Out-String
    $LASTEXITCODE | Should -Be 0
    $out | Should -Match '(?m)^\s+setup\s'
  }
  It 'passes flags after -- to Invoke-ApCli unchanged' {
    # Every command is wired now (Task 19A), so map's usage error, which echoes what it got, shows the arguments.
    $out = & pwsh -NoProfile -File $script:ap map run 12 -- echo -v hi -c 2>&1 | Out-String
    $out | Should -Match 'got: run 12 -- echo -v hi -c'
  }
  It 'does not bind -c to -Command' {
    $out = & pwsh -NoProfile -File $script:ap map --dry-run -c x 2>&1 | Out-String
    $out | Should -Match 'autopilot map:'
    $out | Should -Match 'got: --dry-run -c x'
  }
}
