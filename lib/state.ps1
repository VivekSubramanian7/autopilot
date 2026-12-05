#Requires -Version 7.4
# Run state: one JSON file under the data dir. Later tasks add fields (Task 14, Task 14A); readers merge defaults, so older files stay valid.

function Get-ApDefaultState {
  @{ logIssues = @{}; managedDenyRules = @(); managedAllowRules = @(); managedAgentFiles = @(); lastAudit = @{}; schedule = $null; skippedSteps = @() }
}

function Read-ApState {
  [CmdletBinding()]
  param()
  $state = Get-ApDefaultState
  $path = (Get-ApPaths).State
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $state }
  try {
    $saved = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -DateKind String -Depth 100
  } catch {
    throw (New-ApError -Id 'ApStateError' -Message "Cannot read ${path}: $($_.Exception.Message)")
  }
  if ($saved -isnot [System.Collections.IDictionary]) {
    throw (New-ApError -Id 'ApStateError' -Message "Cannot read ${path}: the top level must be a map.")
  }
  foreach ($k in $saved.Keys) { $state[$k] = $saved[$k] }
  $state
}

function Save-ApState {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$State)
  $path = (Get-ApPaths).State
  $dir = Split-Path -Parent $path
  if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
  $json = ConvertTo-Json -InputObject $State -Depth 10
  Set-Content -LiteralPath $path -Value $json -Encoding utf8NoBOM
}
