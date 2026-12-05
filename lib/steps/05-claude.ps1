#Requires -Version 7.4
# Step 05: Claude sign-in. Both commands are from spike M1; change them here when it has run.
$script:ApClaudeStatusArgs = @('auth', 'status')   # spike: M1 (exit 0 = signed in, no browser)
$script:ApClaudeLoginArgs = @('auth', 'login')     # spike: M1 (interactive sign-in)

# Signed in, and with the setup-token fallback on, the stored token can be read (its value is never printed).
function Test-ApClaudeSignedIn {
  [CmdletBinding()]
  [OutputType([bool])]
  param()
  if (-not (Test-ApSetupCommand -Name 'claude' -Arguments $script:ApClaudeStatusArgs)) { return $false }
  if (-not (Get-ApPlatformDefaults).UseSetupToken) { return $true }
  try { [void](Get-ApClaudeAuthEnv); $true } catch { $false }
}

function New-ApStepClaude {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'claude'; Number = 5; Title = 'Claude sign-in'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'Scheduled runs use your Claude login; it has to work without a browser once setup is over.'
    HelpSection = (Get-ApSetupHelpSection 'Claude sign-in')
    Check = { Test-ApClaudeSignedIn }
    Do = {
      if (-not (Test-ApSetupCommand -Name 'claude' -Arguments $script:ApClaudeStatusArgs)) {
        Write-Host 'Starting the Claude sign-in. Follow the prompts, then come back here.'
        $code = Invoke-ApInteractive -Name 'claude' -Arguments $script:ApClaudeLoginArgs
        if ($code -ne 0) { throw "claude $($script:ApClaudeLoginArgs -join ' ') exited $code." }
      }
      $defaults = Get-ApPlatformDefaults
      if ($defaults.UseSetupToken) {
        Write-Host 'Scheduled runs need a long-lived token. claude setup-token prints one: copy it.'
        $code = Invoke-ApInteractive -Name 'claude' -Arguments @('setup-token')
        if ($code -ne 0) { throw "claude setup-token exited $code." }
        Write-Host 'Now paste the token when asked for the password below. autopilot never sees it.'
        $store = $defaults.ClaudeTokenStore
        if (-not $store -or -not $store.Name) { throw 'This platform layer does not provide ClaudeTokenStore, so the Claude token cannot be stored.' }
        $code = Invoke-ApInteractive -Name $store.Name -Arguments $store.Arguments
        if ($code -ne 0) { throw "Storing the token ($($store.Name)) exited $code." }
      }
    }
    Verify = { Test-ApClaudeSignedIn }
  }
}
