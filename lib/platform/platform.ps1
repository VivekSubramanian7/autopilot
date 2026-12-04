#Requires -Version 7.4
function Get-ApPlatform {
  [CmdletBinding()]
  param()
  $name = if ($env:AUTOPILOT_PLATFORM) { $env:AUTOPILOT_PLATFORM }   # tests only
          elseif ($IsMacOS) { 'macos' }
          elseif ($IsWindows) { 'windows' }
          else { 'linux' }
  if ($name -notin 'macos', 'windows') { throw "unsupported OS: $name" }
  $name
}

$apAdapter = Join-Path $PSScriptRoot "$(Get-ApPlatform).ps1"
if (-not (Test-Path $apAdapter)) { throw "the $(Get-ApPlatform) platform layer isn't built yet" }
. $apAdapter
Remove-Variable apAdapter
