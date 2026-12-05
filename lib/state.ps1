#Requires -Version 7.4
# Run state: one JSON file under the data dir. Later tasks add fields (Task 14A); readers merge defaults, so older files stay valid.
# Shape: agentUser, useCurrentAccount, logIssues {repo: number}, managedDenyRules, managedAllowRules, managedAgentFiles,
# lastAudit {repo: ISO time}, schedule (what Invoke-ApScheduleChange returned: {Platform, Id}), skippedSteps,
# and the run fields `autopilot run` keeps (Task 14A): paused, pausedAt (ISO time), consecutiveFailures, lastRun {at, exitCode, log}.
# Every read-modify-write goes through Update-ApState, which holds <data>/state.lock while it re-reads, changes and saves.

# How long Update-ApState waits for the state lock, and when a held lock counts as stale (controller ruling 3).
$script:ApStateLockWait = [TimeSpan]::FromSeconds(5)
$script:ApStateLockStale = [TimeSpan]::FromSeconds(30)

function Get-ApDefaultState {
  @{
    agentUser = $null; useCurrentAccount = $false
    logIssues = @{}; managedDenyRules = @(); managedAllowRules = @(); managedAgentFiles = @(); lastAudit = @{}; schedule = $null; skippedSteps = @()
    paused = $false; pausedAt = $null; consecutiveFailures = 0; lastRun = $null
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

# Takes <data>/state.lock (CreateNew, every 100 ms for up to 5 s; a lock older than 30 s is renamed aside and replaced, as
# the run lock does), re-reads the state, runs Mutate on it, saves it atomically and releases the lock. Returns the saved state.
# Mutate gets the state as its only argument and changes it in place. The locals here are prefixed so a caller's scriptblock,
# which sees this scope, never finds one of them in place of its own variable.
function Update-ApState {
  [CmdletBinding()]
  param([Parameter(Mandatory)][scriptblock]$Mutate)
  $apStLock = Join-Path (Get-ApPaths).Home 'state.lock'
  [void][IO.Directory]::CreateDirectory((Split-Path -Parent ([IO.Path]::GetFullPath($apStLock))))
  $apStUntil = [DateTime]::UtcNow + $script:ApStateLockWait
  $apStError = $null
  while ($true) {
    # The lock changes hands quickly: it can vanish between a failed create and the check that follows, which surfaces as an
    # IOException. That is one more busy try, not a failure.
    try { if (Enter-ApRunLock -Path $apStLock -MaxAge $script:ApStateLockStale -Now ([DateTimeOffset]::UtcNow) -RunId "state:$PID") { break } }
    catch { $apStError = $_.Exception.Message }
    if ([DateTime]::UtcNow -ge $apStUntil) {
      $why = if ($apStError) { $apStError } else { 'it is held by another autopilot process. Try again.' }
      throw (New-ApError -Id 'ApStateError' -Message "Cannot lock the state ($apStLock): $why")
    }
    Start-Sleep -Milliseconds 100
  }
  try {
    $apStState = Read-ApState
    [void](& $Mutate $apStState)
    Save-ApState -State $apStState
    $apStState
  } finally { Exit-ApRunLock -Path $apStLock }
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
    $name = [string]$entry['name']   # the config's spelling: the queue looks it up by that
    $at = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    [void](Update-ApState -Mutate {
        param($State)
        if ($State['lastAudit'] -isnot [System.Collections.IDictionary]) { $State['lastAudit'] = @{} }
        $State['lastAudit'][$name] = $at
      })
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
    $on = ($Value -ceq 'true')
    [void](Update-ApState -Mutate { param($State) $State['useCurrentAccount'] = $on })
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
