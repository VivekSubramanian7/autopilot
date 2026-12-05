#Requires -Version 7.4
# Step 06: the Docker host. The adapter knows how it starts and which job keeps it running (pre-flight F43).
function New-ApStepDockerHost {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'docker-host'; Number = 6; Title = 'Docker host'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'Builds and tests run in a container, so the Docker host must run for this user and start again by itself.'
    HelpSection = (Get-ApSetupHelpSection 'Docker host')
    Check = { $t = Test-ApDockerHost; [bool]($t.Ok -and $t.AutoStart) }
    Do = { Start-ApDockerHost -Workspace (Get-ApSetupWorkspace) }
    Verify = {
      $t = Test-ApDockerHost
      if (-not $t.Ok) { throw "The Docker host does not answer: $($t.Detail)" }
      $true
    }
  }
}
