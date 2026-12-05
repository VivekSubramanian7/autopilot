#Requires -Version 7.4
# Run state: one JSON file under the data dir. Later tasks add fields (Task 14A); readers merge defaults, so older files stay valid.
# Shape: agentUser, useCurrentAccount, logIssues {repo: number}, managedDenyRules, managedAllowRules, managedAgentFiles,
# lastAudit {repo: ISO time}, schedule (what Invoke-ApScheduleChange returned: {Platform, Id}), skippedSteps.

function Get-ApDefaultState {
  @{
    agentUser = $null; useCurrentAccount = $false
    logIssues = @{}; managedDenyRules = @(); managedAllowRules = @(); managedAgentFiles = @(); lastAudit = @{}; schedule = $null; skippedSteps = @()
  }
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

# Atomic (a temp file, then a move), and never with a secret in it.
function Save-ApState {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$State)
  $path = (Get-ApPaths).State
  $json = ConvertTo-Json -InputObject $State -Depth 10
  if (Test-ApContainsSecret $json) { throw (New-ApError -Id 'ApStateError' -Message "Refusing to write ${path}: the state appears to contain a secret.") }
  Write-ApFileAtomic -Path $path -Text $json
}

# ---- autopilot state ----

# `autopilot state audited --repo <r>`: the knowledge audit of a configured repo is done now (the worker runs it).
function Invoke-ApStateAuditedCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][string]$Repo, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  try {
    $config = Read-ApCommandConfig
    $entry = @($config['repos']) | Where-Object { $_ -is [System.Collections.IDictionary] -and [string]$_['name'] -ieq $Repo } | Select-Object -First 1
    if ($Repo -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or -not $entry) {
      Write-Error -Message (Protect-ApText "autopilot state: repo '$Repo' is not in the config.") -ErrorAction Continue
      return 1
    }
    $state = Read-ApState
    if ($state['lastAudit'] -isnot [System.Collections.IDictionary]) { $state['lastAudit'] = @{} }
    $state['lastAudit'][[string]$entry['name']] = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)   # the config's spelling: the queue looks it up by that
    Save-ApState -State $state
  } catch {
    Write-Error -Message (Protect-ApText "autopilot state: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  0
}

# `autopilot state set <key> <value>`: only useCurrentAccount (true or false) may be set (plan decision).
function Invoke-ApStateSetCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][AllowEmptyString()][string]$Key, [Parameter(Mandatory)][AllowEmptyString()][string]$Value)
  if ($Key -cne 'useCurrentAccount') {
    Write-Error -Message "autopilot state set: '$Key' cannot be set. Only useCurrentAccount can." -ErrorAction Continue
    return 1
  }
  if ($Value -cnotin 'true', 'false') {
    Write-Error -Message "autopilot state set: useCurrentAccount must be true or false, got '$Value'." -ErrorAction Continue
    return 1
  }
  try {
    $state = Read-ApState
    $state['useCurrentAccount'] = ($Value -ceq 'true')
    Save-ApState -State $state
  } catch {
    Write-Error -Message (Protect-ApText "autopilot state: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  0
}

# `autopilot state` prints the state; `state audited` and `state set` change it.
function Invoke-ApStateCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Arguments)
  $usage = 'usage: autopilot state | autopilot state audited --repo <owner/repo> | autopilot state set useCurrentAccount true|false'
  if ($Arguments.Count -eq 0) {
    try { Write-Host (ConvertTo-Json -InputObject (Read-ApState) -Depth 10) }
    catch { Write-Error -Message (Protect-ApText "autopilot state: $($_.Exception.Message)") -ErrorAction Continue; return 2 }
    return 0
  }
  $rest = [string[]]@($Arguments | Select-Object -Skip 1)
  switch -CaseSensitive ($Arguments[0]) {
    'audited' { return (Invoke-ApCliWithOptions 'state audited' $rest @('repo') @() { param($o) Invoke-ApStateAuditedCommand -Repo $o.repo }) }
    'set' {
      if ($rest.Count -ne 2) { Write-Error -Message "autopilot state: $usage" -ErrorAction Continue; return 1 }
      return (Invoke-ApStateSetCommand -Key $rest[0] -Value $rest[1])
    }
  }
  Write-Error -Message "autopilot state: $usage" -ErrorAction Continue
  1
}
