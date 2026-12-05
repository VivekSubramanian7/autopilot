#Requires -Version 7.4
# `autopilot setup`: the guided user phase (steps 03-10). The step objects live in lib/steps/; they are core and call the
# platform adapter for anything OS-specific. The shape of a step is described in lib/steps.ps1.

$script:ApConfigTemplatePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'templates/config.yaml'

# ---- small helpers the steps share (wrapped so tests can mock them) ----

function Open-ApBrowser {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Url)
  Start-Process $Url
}

function Read-ApSecret {
  [CmdletBinding()]
  [OutputType([securestring])]
  param([Parameter(Mandatory)][string]$Prompt)
  Read-Host -Prompt $Prompt -AsSecureString
}

# The config as Read-ApConfig gives it, or $null when it does not exist yet or cannot be read (step 08 reports why).
function Read-ApSetupConfig {
  [CmdletBinding()]
  param()
  $path = (Get-ApPaths).Config
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
  try { Read-ApConfig -Path $path } catch { $null }
}

# The workspace from the config, or the platform default before the config exists.
function Get-ApSetupWorkspace {
  [CmdletBinding()]
  [OutputType([string])]
  param()
  $cfg = Read-ApSetupConfig
  if ($cfg -and $cfg['workspace'] -is [string] -and -not [string]::IsNullOrWhiteSpace($cfg['workspace'])) { return $cfg['workspace'] }
  (Get-ApPlatformPaths).DefaultWorkspace
}

# The configured repo names (owner/repo), leaving out malformed entries and the template placeholder.
function Get-ApSetupRepos {
  [CmdletBinding()]
  [OutputType([string[]])]
  param()
  $cfg = Read-ApSetupConfig
  if (-not $cfg) { return [string[]]@() }
  [string[]]@(@($cfg['repos']) | Where-Object {
      $_ -is [System.Collections.IDictionary] -and $_['name'] -is [string] -and $_['name'] -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -and $_['name'] -ine 'owner/your-repo'
    } | ForEach-Object { $_['name'] })
}

# Runs a program for its exit code only; a program that cannot be started counts as a failure.
function Test-ApSetupCommand {
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][string]$Name, [string[]]$Arguments = @())
  try { (Invoke-ApExternal -Name $Name -Arguments $Arguments).ExitCode -eq 0 } catch { $false }
}

# ---- step list ----

function Select-ApPlatformSteps {
  [CmdletBinding()]
  [OutputType([hashtable[]])]
  param([Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$Steps, [Parameter(Mandatory)][string]$Platform)
  [hashtable[]]@($Steps | Where-Object { @($_.Platforms) -contains $Platform } | Sort-Object { [int]$_.Number })
}

# The text a step shows when it fails before Claude is available: where in the platform's guide to look.
function Get-ApSetupHelpSection {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][string]$Section)
  "See the troubleshooting guide, $((Get-ApPlatformDefaults).HelpDoc), section `"$Section`"."
}

function Get-ApSetupSteps {
  [CmdletBinding()]
  [OutputType([hashtable[]])]
  param()
  $all = @(
    New-ApStepUserTools
    New-ApStepGitHub
    New-ApStepClaude
    New-ApStepDockerHost
    New-ApStepAlwaysOn
    New-ApStepConfig
    New-ApStepApply
    New-ApStepTestOffer
  )
  Select-ApPlatformSteps -Steps $all -Platform (Get-ApPlatform)
}

# ---- the command ----

# Exit codes: 0 every step done or skipped, 1 a step failed or the user quit.
function Invoke-ApSetup {
  [CmdletBinding()]
  [OutputType([int])]
  param()
  $logDir = (Get-ApPaths).Logs
  [void][IO.Directory]::CreateDirectory($logDir)
  $log = Join-Path $logDir "setup-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
  $transcript = $false
  try {
    Start-Transcript -LiteralPath $log -Force | Out-Null
    $transcript = $true
  } catch {
    Write-Warning (Protect-ApText "autopilot setup: no transcript ($($_.Exception.Message)).")
  }
  try {
    $claudeReady = $false
    foreach ($step in @(Get-ApSetupSteps)) {
      $result = Invoke-ApStep -Step $step -ClaudeAvailable:$claudeReady
      $stepId = [string]$step.Id
      if ($result -eq 'failed') {
        Write-Host "Setup stopped at step $($step.Number) ($($step.Title)). Run ``autopilot setup`` again to continue."
        return 1
      }
      if ($result -eq 'skipped-by-user') {
        [void](Update-ApState -Mutate { param($s) $s.skippedSteps = [string[]]@(@($s.skippedSteps) + $stepId | Where-Object { $_ } | Select-Object -Unique) })
      } elseif (@((Read-ApState).skippedSteps) -contains $stepId) {
        [void](Update-ApState -Mutate { param($s) $s.skippedSteps = [string[]]@(@($s.skippedSteps) | Where-Object { $_ -and $_ -ne $stepId }) })
      }
      if ($stepId -eq 'claude' -and $result -in 'done', 'skipped-already') { $claudeReady = $true }
    }
    Write-Host 'Setup finished.'
    0
  } finally {
    if ($transcript) {
      try { Stop-Transcript | Out-Null } catch { Write-Verbose 'transcript already stopped' }
      if (Test-Path -LiteralPath $log -PathType Leaf) {
        Write-ApFileAtomic -Path $log -Text (Protect-ApText ([IO.File]::ReadAllText($log)))
      }
    }
  }
}
