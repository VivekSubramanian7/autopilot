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
    foreach ($c in 'setup','apply','doctor','test','run','resume','queue','lock','plan','scope','sweep','worktree','sandbox','map','state','help') { $out | Should -Match "\b$c\b" } }
}
