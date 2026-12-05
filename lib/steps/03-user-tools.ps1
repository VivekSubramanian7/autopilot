#Requires -Version 7.4
# Step 03: the tools. Machine-wide tools come from the admin phase; the user phase only installs Claude Code (pre-flight F42).

# The required tools whose version command fails. A claude found in ~/.local/bin (where the native installer puts it) is
# added to this process's PATH.
function Get-ApMissingTools {
  [CmdletBinding()]
  [OutputType([string[]])]
  param()
  $missing = [System.Collections.Generic.List[string]]::new()
  foreach ($tool in @((Get-ApPlatformDefaults).RequiredTools)) {
    if (Test-ApSetupCommand -Name $tool -Arguments @('--version')) { continue }
    if ($tool -eq 'claude') {
      $bin = Join-Path $HOME '.local/bin'
      $local = Join-Path $bin 'claude'
      if ((Test-Path -LiteralPath $bin -PathType Container) -and (Test-ApSetupCommand -Name $local -Arguments @('--version'))) {
        $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH
        continue
      }
    }
    $missing.Add($tool)
  }
  [string[]]$missing.ToArray()
}

# The agent shell's sandbox tool, when sandbox.agent_shell resolves on and the tool is not there (pre-flight F46).
function Get-ApMissingAgentShellTool {
  [CmdletBinding()]
  [OutputType([string])]
  param()
  $defaults = Get-ApPlatformDefaults
  $cfg = Read-ApSetupConfig
  $on = if ($cfg -and $cfg['sandbox'] -is [System.Collections.IDictionary]) { $cfg['sandbox']['agent_shell'] -eq $true }
        else { [bool]($defaults.AgentShell -and $defaults.AgentShellSupported) }
  if (-not $on -or -not $defaults.AgentShellTool) { return '' }
  if (Test-Path -LiteralPath $defaults.AgentShellTool -PathType Leaf) { return '' }
  [string]$defaults.AgentShellTool
}

function New-ApStepUserTools {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'user-tools'; Number = 3; Title = 'Tools'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'autopilot drives git, the GitHub CLI, Claude Code, PowerShell, Docker and ripgrep; each must answer its version command.'
    HelpSection = (Get-ApSetupHelpSection 'Tools')
    Check = { (@(Get-ApMissingTools).Count -eq 0) -and -not (Get-ApMissingAgentShellTool) }
    Do = {
      $missing = @(Get-ApMissingTools)
      if ($missing -contains 'claude') {
        $installer = (Get-ApPlatformDefaults).ClaudeInstaller
        if (-not $installer -or -not $installer.Name) { throw 'This platform layer does not provide ClaudeInstaller, so Claude Code cannot be installed here.' }
        Write-Host "Installing Claude Code with Anthropic's installer..."
        $code = Invoke-ApInteractive -Name $installer.Name -Arguments $installer.Arguments
        if ($code -ne 0) { throw "The Claude Code installer exited $code." }
        $missing = @(Get-ApMissingTools)
        if ($missing -contains 'claude') { throw 'claude still does not answer `claude --version` after the installer ran. Open a new terminal and run setup again.' }
      }
      $machine = @($missing | Where-Object { $_ -ne 'claude' })
      $shellTool = Get-ApMissingAgentShellTool
      if ($shellTool) { $machine += $shellTool }
      if ($machine.Count) {
        Write-Host "Missing: $($machine -join ', '). These are installed machine-wide, never in this phase."
        Write-Host 'To install them, run the one line once more as an admin user, then run setup again here.'
        throw "Missing machine-wide tools: $($machine -join ', ')."
      }
    }
    Verify = { (@(Get-ApMissingTools).Count -eq 0) -and -not (Get-ApMissingAgentShellTool) }
  }
}
