#Requires -Version 7.4
# Step 08: the config. Copy the template, open it in the editor, validate offline, online and for this platform.
# Setup also needs at least one reviewer (an earlier task's rule); that check lives here, not in Test-ApConfig.

# Returns the problems that keep the config from passing (errors only; warnings are printed with -Show).
function Get-ApSetupConfigProblems {
  [CmdletBinding()]
  [OutputType([string[]])]
  param([switch]$Show)
  $path = (Get-ApPaths).Config
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return [string[]]@("$path does not exist.") }
  try { $cfg = Read-ApConfig -Path $path } catch { return [string[]]@($_.Exception.Message) }
  $problems = [System.Collections.Generic.List[string]]::new()
  $findings = @(Test-ApConfig -Config $cfg)
  if (-not @($findings | Where-Object { $_.Level -eq 'error' }).Count) { $findings += @(Test-ApConfigOnline -Config $cfg) }
  $findings += @(Test-ApPlatformConfig -Config $cfg)
  foreach ($f in $findings) {
    if ($Show) { Write-Host (Protect-ApText "  $($f.Level): $($f.Path): $($f.Message)") }
    if ($f.Level -eq 'error') { $problems.Add("$($f.Path): $($f.Message)") }
  }
  $reviewers = @(@($cfg['reviewers']) | Where-Object { $_ -is [string] -and -not [string]::IsNullOrWhiteSpace($_) })
  if (-not $reviewers.Count) {
    $problems.Add("reviewers is empty. Add at least one GitHub login under reviewers in $path (for example: reviewers: [your-login]).")
  }
  [string[]]$problems.ToArray()
}

function New-ApStepConfig {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'config'; Number = 8; Title = 'Config'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'The config says which repos the agent works on, when it runs and who reviews its PRs.'
    HelpSection = (Get-ApSetupHelpSection 'Config')
    Check = { @(Get-ApSetupConfigProblems).Count -eq 0 }
    Do = {
      $path = (Get-ApPaths).Config
      if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent ([IO.Path]::GetFullPath($path))))
        Copy-Item -LiteralPath $script:ApConfigTemplatePath -Destination $path
        Write-Host "Copied the config template to $path."
      }
      Write-Host "Edit ${path}: add your repos and at least one reviewer, then save."
      Invoke-ApEditFile -Path $path
    }
    Verify = {
      $problems = @(Get-ApSetupConfigProblems -Show)
      if ($problems.Count) { throw ($problems -join ' ') }
      $true
    }
  }
}
