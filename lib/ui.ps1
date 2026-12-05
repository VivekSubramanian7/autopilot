# Terminal UI helpers. Everything goes to the host, never the pipeline.
function Write-ApStepResult {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][hashtable]$Step,
    [switch]$Ok,
    [Parameter(Mandatory)][string]$Message
  )
  $mark = if ($Ok) { '✓' } else { '✗' }
  Write-Host "$mark Step $($Step.Number): $($Step.Title) - $Message"
}

# Shows a numbered menu and returns the chosen option text, or $null when input is not interactive or not a valid answer.
function Read-ApChoice {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][string[]]$Options, [string]$Prompt = 'Choose')
  if ([Console]::IsInputRedirected) { return $null }
  for ($i = 0; $i -lt $Options.Count; $i++) { Write-Host "  $($i + 1)) $($Options[$i])" }
  $answer = Read-Host "$Prompt [1-$($Options.Count)]"
  $n = 0
  if ([int]::TryParse(([string]$answer).Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $Options[$n - 1] }
  $null
}
