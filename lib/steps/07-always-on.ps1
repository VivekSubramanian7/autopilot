#Requires -Version 7.4
# Step 07: always on. The user phase never runs an admin command; it prints it. Staying logged in and logging in after a
# restart are guided only, never set silently (pre-flight F43, F44).

function Test-ApAlwaysOn {
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)]$Status)
  ($Status.SleepNever -eq $true) -and ($Status.AutoRestart -eq $true) -and ($Status.FastUserSwitching -eq $true)
}

function New-ApStepAlwaysOn {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'always-on'; Number = 7; Title = 'Always on'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'Scheduled runs only happen while the computer is awake and the agent user is logged in.'
    HelpSection = (Get-ApSetupHelpSection 'Always on')
    Check = {
      $s = Get-ApAlwaysOnStatus
      Write-Host 'Keeping the agent user logged in (guided; autopilot never changes this for you):'
      Write-Host $s.GuideText
      Test-ApAlwaysOn -Status $s
    }
    Do = {
      $s = Get-ApAlwaysOnStatus
      if (-not (Test-ApAlwaysOn -Status $s)) {
        Write-Host 'Some power settings are missing. Run this as an admin user, then press Enter:'
        Write-Host "  $($s.AdminCommand)"
        [void](Read-Host 'Press Enter when done')
      }
    }
    Verify = { Test-ApAlwaysOn -Status (Get-ApAlwaysOnStatus) }
  }
}
