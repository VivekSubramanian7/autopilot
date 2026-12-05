#Requires -Version 7.4
# Step 10: offer a dry run. `autopilot test` (Invoke-ApTest) runs it when it is loaded; otherwise this prints the command.
function New-ApStepTestOffer {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'test-offer'; Number = 10; Title = 'Test (offer)'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'A dry run against one repo shows what the agent would do, without changing anything.'
    HelpSection = (Get-ApSetupHelpSection 'Test')
    Check = { $false }
    Do = {
      Write-Host 'Run a dry run now?'
      $choice = Read-ApChoice -Options @('Run test now', 'Later')
      $test = Get-Command -Name 'Invoke-ApTest' -CommandType Function -ErrorAction SilentlyContinue
      if ($choice -eq 'Run test now' -and $test) { [void](& $test); return }
      Write-Host 'When you are ready, run: autopilot test'
    }
    Verify = { $true }
  }
}
