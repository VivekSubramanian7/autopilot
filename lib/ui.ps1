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

function Test-ApInputRedirected { [CmdletBinding()] param() [Console]::IsInputRedirected }

# Shows a numbered menu and returns the chosen option text. An invalid answer asks again. Returns $null when input is
# redirected or ends (Read-Host gives $null).
function Read-ApChoice {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][string[]]$Options, [string]$Prompt = 'Choose')
  if (Test-ApInputRedirected) { return $null }
  for ($i = 0; $i -lt $Options.Count; $i++) { Write-Host "  $($i + 1)) $($Options[$i])" }
  while ($true) {
    $answer = Read-Host "$Prompt [1-$($Options.Count)]"
    if ($null -eq $answer) { return $null }
    $n = 0
    if ([int]::TryParse(([string]$answer).Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $Options[$n - 1] }
    Write-Host "Please type a number from 1 to $($Options.Count)."
  }
}
