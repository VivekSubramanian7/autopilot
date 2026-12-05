#Requires -Version 7.4
# Single-run lock. The lock file holds { runId, startedAt, pid } and is created with FileMode.CreateNew, so exactly one
# run can acquire it. A stale lock (older than MaxAge, unreadable, or dated more than 5 minutes ahead) is deleted and
# the create is retried once; losing that retry means another run won the race. A lock is never overwritten in place:
# a stale lock is renamed aside, and renamed back if it turns out to be a fresh one.

$script:ApLockFutureSkew = [TimeSpan]::FromMinutes(5)
$script:ApLockCorruptGrace = [TimeSpan]::FromSeconds(60)

# Seam: writes the lock content.
function Write-ApLockStream([IO.Stream]$Stream, [byte[]]$Bytes) {
  $Stream.Write($Bytes, 0, $Bytes.Length)
  $Stream.Flush()
}

# Seam: creates the file exclusively. Returns $false when it already exists. A failed write removes the half-made file.
function New-ApLockFile {
  param([string]$Path, [string]$Json)
  try { $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None) }
  catch [IO.IOException] { if (Test-Path -LiteralPath $Path) { return $false }; throw }
  try {
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Json)
    Write-ApLockStream $stream $bytes
  } catch {
    $stream.Dispose()
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    throw
  }
  $stream.Dispose()
  $true
}

# Seam: renames a stale lock aside to a unique name. Never overwrites.
function Move-ApLockAside {
  param([string]$Path, [string]$Tomb)
  [IO.File]::Move($Path, $Tomb, $false)
}

# Judges the lock file. Returns @{ State = 'free'|'held'|'stale'; Bytes }.
#  free:  the file is gone.
#  held:  a live lock, or one that cannot be read right now (sharing or permission error never counts as stale).
#  stale: older than MaxAge, dated over 5 minutes ahead, or empty/unparseable with a filesystem last-write time over
#         60 seconds old (a fresh empty file is a lock still being written).
function Get-ApLockState([string]$Path, [TimeSpan]$MaxAge, [DateTimeOffset]$Now) {
  try {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $written = [IO.File]::GetLastWriteTimeUtc($Path)
  } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return @{ State = 'free'; Bytes = $null } }
  catch { return @{ State = 'held'; Bytes = $null } }
  $started = $null
  try {
    $raw = ([Text.UTF8Encoding]::new($false).GetString($bytes) | ConvertFrom-Json -ErrorAction Stop).startedAt
    $started = if ($raw -is [datetime]) { [DateTimeOffset]::new($raw) }
    elseif ($raw -is [string] -and $raw) { [DateTimeOffset]::Parse($raw, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) }
  } catch { $started = $null }
  if ($null -eq $started) {
    $old = ([DateTime]::UtcNow - $written) -gt $script:ApLockCorruptGrace
    return @{ State = $(if ($old) { 'stale' } else { 'held' }); Bytes = $bytes }
  }
  $age = $Now - $started
  $stale = $age -gt $MaxAge -or $age -lt - $script:ApLockFutureSkew
  @{ State = $(if ($stale) { 'stale' } else { 'held' }); Bytes = $bytes }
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
  $judged = Get-ApLockState $Path $MaxAge $Now
  if ($judged.State -eq 'held') { return $false }
  if ($judged.State -eq 'free') { return [bool](New-ApLockFile -Path $Path -Json $json) }

  # Stale: rename it aside (never delete or overwrite in place), check we moved the bytes we judged, then create once.
  $tomb = "$Path.stale-$([guid]::NewGuid().ToString('N'))"
  try { Move-ApLockAside -Path $Path -Tomb $tomb }
  catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return [bool](New-ApLockFile -Path $Path -Json $json) }
  catch { return $false }
  $same = $false
  try { $same = [Linq.Enumerable]::SequenceEqual([byte[]][IO.File]::ReadAllBytes($tomb), [byte[]]$judged.Bytes) } catch { $same = $false }
  if ($same) {
    Remove-Item -LiteralPath $tomb -Force -ErrorAction SilentlyContinue
    return [bool](New-ApLockFile -Path $Path -Json $json)   # one retry; false means another run won the race
  }
  # We took a fresh lock by mistake: put it back, unless a new lock already exists.
  try { [IO.File]::Move($tomb, $Path, $false) }
  catch { Remove-Item -LiteralPath $tomb -Force -ErrorAction SilentlyContinue }
  $false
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
    [IO.File]::Move($tmp, (Join-Path $RunsDir 'current'), $true)   # one rename: readers never see it missing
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
    # Agents write post bodies here (`autopilot post`); the sandbox may write inside it but not create it in the workspace.
    $bodies = Get-ApBodiesDir -Config $config
    if (-not (Test-Path -LiteralPath $bodies -PathType Container)) { [void](New-Item -ItemType Directory -Path $bodies -Force) }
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
