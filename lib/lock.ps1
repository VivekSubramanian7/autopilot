#Requires -Version 7.4
# Single-run lock. The lock file holds { runId, startedAt, pid } and is created with FileMode.CreateNew, so exactly one
# run can acquire it. A stale lock (older than MaxAge, unreadable, or dated more than 5 minutes ahead) is deleted and
# the create is retried once; losing that retry means another run won the race. A lock is never overwritten in place.

$script:ApLockFutureSkew = [TimeSpan]::FromMinutes(5)

# Seam: creates the file exclusively. Returns $false when it already exists.
function New-ApLockFile {
  param([string]$Path, [string]$Json)
  try { $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None) }
  catch [IO.IOException] { if (Test-Path -LiteralPath $Path) { return $false }; throw }
  try {
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Json)
    $stream.Write($bytes, 0, $bytes.Length)
  } finally { $stream.Dispose() }
  $true
}

# Seam: removes a stale lock.
function Remove-ApLockFile {
  param([string]$Path)
  Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

# $true when the lock may be taken over: unreadable, no valid startedAt, too old, or too far in the future.
function Test-ApLockStale([string]$Path, [TimeSpan]$MaxAge, [DateTimeOffset]$Now) {
  try {
    $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    $lock = $text | ConvertFrom-Json -ErrorAction Stop
    $raw = $lock.startedAt
    $started = if ($raw -is [datetime]) { [DateTimeOffset]::new($raw) }
    elseif ($raw -is [string] -and $raw) { [DateTimeOffset]::Parse($raw, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) }
    else { return $true }
  } catch { return $true }
  $age = $Now - $started
  $age -gt $MaxAge -or $age -lt - $script:ApLockFutureSkew
}

function Enter-ApRunLock {
  [CmdletBinding()]
  [OutputType([bool])]
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][TimeSpan]$MaxAge,
    [Parameter(Mandatory)][DateTimeOffset]$Now,
    [Parameter(Mandatory)][string]$RunId
  )
  $json = [ordered]@{ runId = $RunId; startedAt = $Now.ToString('o', [cultureinfo]::InvariantCulture); pid = $PID } | ConvertTo-Json -Compress
  if (New-ApLockFile -Path $Path -Json $json) { return $true }
  if (-not (Test-ApLockStale $Path $MaxAge $Now)) { return $false }
  Remove-ApLockFile -Path $Path
  [bool](New-ApLockFile -Path $Path -Json $json)   # one retry; false means another run won the race
}

function Exit-ApRunLock {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path)
  Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

# Writes Runs/current atomically: a temp file in the same folder, then a move into place.
function Set-ApCurrentRun([string]$RunsDir, [string]$RunId) {
  [void](New-Item -ItemType Directory -Path $RunsDir -Force)
  $tmp = Join-Path $RunsDir ".current.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    Set-Content -LiteralPath $tmp -Value $RunId -NoNewline -Encoding utf8NoBOM
    Move-Item -LiteralPath $tmp -Destination (Join-Path $RunsDir 'current') -Force
  } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# autopilot lock acquire: 0 acquired, 3 held. autopilot lock release: 0.
function Invoke-ApLockCommand {
  [CmdletBinding()]
  param([Parameter(Mandatory)][ValidateSet('acquire', 'release')][string]$Action, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  $paths = Get-ApPaths
  if ($Action -eq 'release') { Exit-ApRunLock -Path $paths.Lock; return 0 }
  try {
    $config = Read-ApConfig -Path $paths.Config
    $maxAge = (ConvertFrom-ApDuration ([string]$config['run']['max_duration'])) + [TimeSpan]::FromMinutes(30)
    $runId = (Get-SchLocalTime $config['schedule'] $Now).ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
  } catch {
    Write-Error -Message (Protect-ApText "autopilot lock: $($_.Exception.Message)") -ErrorAction Continue
    return 1
  }
  if (-not (Enter-ApRunLock -Path $paths.Lock -MaxAge $maxAge -Now $Now -RunId $runId)) {
    Write-Error -Message 'autopilot lock: another run holds the lock.' -ErrorAction Continue
    return 3
  }
  try { Set-ApCurrentRun $paths.Runs $runId }
  catch {
    Exit-ApRunLock -Path $paths.Lock   # never keep a lock whose run id nobody can read
    Write-Error -Message (Protect-ApText "autopilot lock: cannot write Runs/current: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  Write-Host $runId
  0
}
