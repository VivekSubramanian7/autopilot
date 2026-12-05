#Requires -Version 7.4
# Step 09: apply the config (labels, schedule, generated files).
function New-ApStepApply {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'apply'; Number = 9; Title = 'Apply'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'apply turns the config into labels, the schedule and the files Claude Code reads.'
    HelpSection = (Get-ApSetupHelpSection 'Apply')
    Check = { $false }
    Do = {
      $code = Invoke-ApApply
      if ($code -ne 0) { throw "autopilot apply did not finish (exit $code); see the messages above." }
    }
    Verify = { $true }
  }
}
