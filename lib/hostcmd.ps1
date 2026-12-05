#Requires -Version 7.4
# Shared by the commands the agent runs outside the sandbox (post, push, label, read, merge, plan validate): the bodies folder,
# safe file reads, the repo check and gh with a clean environment. Errors are ApHostCmdError; the message is the stderr line.

function New-HcError([string]$Message) { New-ApError -Id 'ApHostCmdError' -Message $Message }

# The folder agents write post bodies to (with the Write tool), read only by autopilot.
function Get-ApBodiesDir {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  Join-Path ([string]$Config['workspace']) '.autopilot-bodies'
}

# The repo must be configured; returns its effective config.
function Get-HcRepoConfig($Config, [string]$Repo) {
  if ($Repo -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw (New-HcError "--repo must be <owner>/<repo>, got '$Repo'.") }
  try { Get-ApRepoConfig -Config $Config -Repo $Repo } catch { throw (New-HcError "Repo '$Repo' is not in the config.") }
}

function Assert-HcNumber([string]$Value, [string]$Option) {
  if ($Value -cnotmatch '^[1-9][0-9]{0,9}$') { throw (New-HcError "$Option must be a number, got '$Value'.") }
  [long]$Value
}

# gh on the agent's behalf: a fixed argument list and a clean environment (no GH_*, BROWSER, PAGER... from the agent).
function Invoke-HcGh([string[]]$Arguments, [string]$InputText) {
  # gh runs git itself, so it gets host git's hardening too; it runs in the safe folder (exec.ps1), never the agent's cwd.
  $p = @{ Name = 'gh'; Arguments = $Arguments; Environment = (Get-ApHardHostEnv); CleanEnvironment = $true }
  if ($PSBoundParameters.ContainsKey('InputText')) { $p.InputText = $InputText }
  Invoke-ApExternal @p
}

# Like Invoke-HcGh, but a non-zero exit throws ApExternalError (exit code 2 for the caller).
function Invoke-HcGhChecked([string[]]$Arguments, [string]$InputText) {
  $r = if ($PSBoundParameters.ContainsKey('InputText')) { Invoke-HcGh $Arguments $InputText } else { Invoke-HcGh $Arguments }
  if ($r.ExitCode -ne 0) {
    throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText "gh $($Arguments[0]) $($Arguments[1]) exited $($r.ExitCode): $(([string]$r.StdErr).Trim())"))
  }
  $r
}

# lstat of a path: @{ Regular; Ino; Dev; Links } (Windows: no UnixStat, so only "not a link and not a folder").
function Get-HcStat([string]$Path) {
  $i = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if (-not $i) { return $null }
  $st = $i.UnixStat
  if ($null -eq $st) { return @{ Regular = (-not $i.PSIsContainer -and -not $i.LinkTarget); Ino = 0; Dev = 0; Links = 1; Item = $i } }
  @{ Regular = (($st.Mode -band 0xF000) -eq 0x8000); Ino = $st.Inode; Dev = $st.DeviceId; Links = $st.HardlinkCount; Item = $i }
}

# Reads a file the agent named, at most 1 MB. It must be a regular file with one link. .NET has no O_NOFOLLOW or fstat, so
# the file is lstat-ed, opened, and lstat-ed again: the same dev/inode on both sides, and a seekable handle (a FIFO or device
# is not), or it is refused.   # spike: M7 (residual race between the first lstat and open)
function Read-HcSafeFile([string]$Path, [string]$Label) {
  $bad = "$Label must be a regular file (not a link, hard link, folder, FIFO or device)."
  $a = Get-HcStat $Path
  if (-not $a) { throw (New-HcError "$Label does not exist.") }
  if (-not $a.Regular -or $a.Links -ne 1 -or $a.Item.LinkTarget) { throw (New-HcError $bad) }
  if ($a.Item.Length -gt 1MB) { throw (New-HcError "$Label is larger than 1 MB.") }
  $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
  try {
    $b = Get-HcStat $Path
    if (-not $b -or -not $b.Regular -or $b.Links -ne 1 -or $b.Ino -ne $a.Ino -or $b.Dev -ne $a.Dev -or -not $fs.CanSeek) { throw (New-HcError $bad) }
    if ($fs.Length -gt 1MB) { throw (New-HcError "$Label is larger than 1 MB.") }
    $reader = [IO.StreamReader]::new($fs, [Text.UTF8Encoding]::new($false), $true)
    $reader.ReadToEnd()
  } finally { $fs.Dispose() }
}

# The path of a body file: a bare name in the real bodies folder, which must itself be a plain folder (not a link).
function Resolve-HcBodyPath($Config, [string]$Name) {
  if ($Name -cnotmatch '^[A-Za-z0-9._-]{1,80}$' -or $Name.Contains('..') -or $Name -eq '.') {
    throw (New-HcError "--file must be a bare file name in the bodies folder (letters, digits, '.', '_', '-'; at most 80), got '$Name'.")
  }
  $dirPath = Get-ApBodiesDir -Config $Config
  $dir = Get-Item -LiteralPath $dirPath -Force -ErrorAction SilentlyContinue
  if (-not $dir -or -not $dir.PSIsContainer -or $dir.LinkTarget) { throw (New-HcError "The bodies folder $dirPath is missing or is not a plain folder.") }
  Join-Path (Resolve-ApPathManual $dirPath).TrimEnd('/', '\') $Name
}

# Splits options where some may repeat (Multi) and some are flags (Flags). Returns @{ Options; Error }.
function ConvertFrom-HcArgs([string[]]$Arguments, [string[]]$Single, [string[]]$Multi = @(), [string[]]$Flags = @()) {
  $o = @{}
  for ($i = 0; $i -lt $Arguments.Count; $i++) {
    $a = $Arguments[$i]
    if ($a -cnotmatch '^--([a-z][a-z-]*)$') { return @{ Options = $o; Error = "unknown argument '$a'" } }
    $k = $Matches[1]
    if ($k -cin $Flags) { $o[$k] = $true; continue }
    if ($k -cnotin $Single -and $k -cnotin $Multi) { return @{ Options = $o; Error = "unknown argument '$a'" } }
    $i++
    if ($i -ge $Arguments.Count) { return @{ Options = $o; Error = "--$k needs a value" } }
    if ($k -cin $Multi) { if (-not $o.Contains($k)) { $o[$k] = [System.Collections.Generic.List[string]]::new() }; $o[$k].Add($Arguments[$i]) }
    elseif ($o.Contains($k)) { return @{ Options = $o; Error = "--$k given twice" } }
    else { $o[$k] = $Arguments[$i] }
  }
  @{ Options = $o; Error = $null }
}

# Runs a host command body: ApHostCmdError and ApConfigError exit 1, ApExternalError exits 2, anything else 2.
function Invoke-HcCommand([string]$Name, [scriptblock]$Body) {
  try { & $Body }
  catch {
    $code = switch ($_.FullyQualifiedErrorId) { 'ApHostCmdError' { 1 } 'ApConfigError' { 1 } default { 2 } }
    Write-Error -Message (Protect-ApText "autopilot ${Name}: $($_.Exception.Message)") -ErrorAction Continue
    $code
  }
}
