#Requires -Version 7.4
function Get-ApPaths {
  [CmdletBinding()]
  param()
  $plat = Get-ApPlatformPaths
  $home_ = if ($env:AUTOPILOT_HOME) { $env:AUTOPILOT_HOME } else { $plat.DataDir }
  $toolkit = if ($env:AUTOPILOT_TOOLKIT) { $env:AUTOPILOT_TOOLKIT } else { $plat.ToolkitDir }
  @{
    Home      = $home_
    Config    = Join-Path $home_ 'config.yaml'
    State     = Join-Path $home_ 'state.json'
    Generated = Join-Path $home_ 'generated'
    Runs      = Join-Path $home_ 'runs'
    Logs      = Join-Path $home_ 'logs'
    Lock      = Join-Path $home_ 'run.lock'
    Toolkit   = $toolkit
    Temp      = $plat.TempDir
  }
}
