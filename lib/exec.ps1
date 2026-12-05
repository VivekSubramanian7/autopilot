#Requires -Version 7.4
# Where a host command runs when its caller names no folder (Task 12 fix round 2): never the inherited current directory,
# which is wherever the agent last `cd`'d (gh starts git there, and git would read that folder's .git/config). The autopilot
# data dir when it exists (only autopilot writes there), else the file system root.
function Get-ApSafeWorkingDirectory {
  [CmdletBinding()]
  [OutputType([string])]
  param()
  $data = try { (Get-ApPaths).Home } catch { $null }
  if ($data -and (Test-Path -LiteralPath $data -PathType Container)) { return [IO.Path]::GetFullPath($data) }
  [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($HOME))
}

function New-ApProcessInfo {
  [CmdletBinding()]
  param([string]$Name, [string[]]$Arguments, [string]$WorkingDirectory, [hashtable]$Environment, [bool]$Redirect, [bool]$CleanEnvironment)
  $psi = [System.Diagnostics.ProcessStartInfo]::new($Name)
  foreach ($a in @($Arguments)) { $psi.ArgumentList.Add([string]$a) }
  $psi.WorkingDirectory = if ($WorkingDirectory) { $WorkingDirectory } else { Get-ApSafeWorkingDirectory }
  if ($CleanEnvironment) { $psi.Environment.Clear() }   # only what Environment names; nothing inherited
  if ($Environment) { foreach ($k in $Environment.Keys) { $psi.Environment[[string]$k] = [string]$Environment[$k] } }
  $psi.UseShellExecute = $false
  if ($Redirect) {
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
  }
  $psi
}

function Invoke-ApExternal {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Name,
    [string[]]$Arguments = @(),
    [string]$InputText,
    [string]$WorkingDirectory,
    [hashtable]$Environment,
    [switch]$CleanEnvironment
  )
  $psi = New-ApProcessInfo -Name $Name -Arguments $Arguments -WorkingDirectory $WorkingDirectory -Environment $Environment -Redirect $true -CleanEnvironment $CleanEnvironment.IsPresent
  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo = $psi
  try {
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if ($InputText) { $p.StandardInput.Write($InputText) }
    $p.StandardInput.Close()
    $p.WaitForExit()
    [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $outTask.GetAwaiter().GetResult(); StdErr = $errTask.GetAwaiter().GetResult() }
  }
  finally { $p.Dispose() }
}

function Invoke-ApExternalJson {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Name,
    [string[]]$Arguments = @(),
    [string]$InputText,
    [string]$WorkingDirectory,
    [hashtable]$Environment,
    [switch]$CleanEnvironment
  )
  $r = Invoke-ApExternal @PSBoundParameters
  if ($r.ExitCode -ne 0) {
    $msg = "$Name $($Arguments -join ' ') exited $($r.ExitCode): $($r.StdErr.Trim())"
    throw (New-ApError -Id 'ApExternalError' -Message (Protect-ApText $msg))
  }
  $r.StdOut | ConvertFrom-Json -Depth 100
}

function Invoke-ApInteractive {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Name,
    [string[]]$Arguments = @(),
    [string]$WorkingDirectory,
    [hashtable]$Environment
  )
  $psi = New-ApProcessInfo -Name $Name -Arguments $Arguments -WorkingDirectory $WorkingDirectory -Environment $Environment -Redirect $false
  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo = $psi
  try {
    [void]$p.Start()
    $p.WaitForExit()
    [int]$p.ExitCode
  }
  finally { $p.Dispose() }
}

# Runs a program, tees every stdout and stderr line (redacted) to LogPath and the console, and enforces a timeout. On timeout it
# kills the whole process tree and returns ExitCode 124. With -TailLines nothing is printed live; the last TailLines lines are
# printed at the end. Single-threaded: it polls the two line readers, so no event handlers run outside the runspace.
# -OnStarted runs once, right after the start, with the process id (Task 14A: the caller kills the process group later).
# -CleanEnvironment: the child gets only what -Environment names, nothing inherited (as Invoke-ApExternal).
# -OnExited runs once, as soon as the direct child has exited, while a leftover background process may still hold the pipes.
# It is the caller's chance to kill such leftovers; the pipes then reach EOF and the child's own exit code is returned. Without
# -OnExited, leftovers holding the pipes keep the read going until the deadline (exit 124), as before.
function Invoke-ApExternalStreaming {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Name,
    [string[]]$Arguments = @(),
    [string]$WorkingDirectory,
    [hashtable]$Environment,
    [Parameter(Mandatory)][timespan]$Timeout,
    [Parameter(Mandatory)][string]$LogPath,
    [int]$TailLines,
    [scriptblock]$OnStarted,
    [scriptblock]$OnExited,
    [switch]$CleanEnvironment
  )
  $logDir = Split-Path -Parent ([IO.Path]::GetFullPath($LogPath))
  if ($logDir) { [void](New-Item -ItemType Directory -Path $logDir -Force) }
  $psi = New-ApProcessInfo -Name $Name -Arguments $Arguments -WorkingDirectory $WorkingDirectory -Environment $Environment -Redirect $true -CleanEnvironment $CleanEnvironment.IsPresent
  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo = $psi
  $writer = [IO.StreamWriter]::new([IO.File]::Open([IO.Path]::GetFullPath($LogPath), [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite))
  $writer.AutoFlush = $true
  $tail = [System.Collections.Generic.Queue[string]]::new()
  $timedOut = $false
  try {
    [void]$p.Start()
    if ($OnStarted) { & $OnStarted $p.Id }
    $p.StandardInput.Close()
    $deadline = [DateTime]::UtcNow + $Timeout
    $readers = @($p.StandardOutput, $p.StandardError)
    $pending = @($readers[0].ReadLineAsync(), $readers[1].ReadLineAsync())
    $open = @($true, $true)
    $handle = {
      param([string]$Raw)
      $line = Protect-ApText $Raw
      $writer.WriteLine($line)
      if ($TailLines -gt 0) {
        $tail.Enqueue($line)
        while ($tail.Count -gt $TailLines) { [void]$tail.Dequeue() }
      } else { Write-Host $line }
    }
    $drainUntil = $null
    $exitedSeen = $false
    $kill = { try { $p.Kill($true) } catch { $null } }   # it may have exited just now
    while ($open[0] -or $open[1]) {
      $live = @(0, 1 | Where-Object { $open[$_] } | ForEach-Object { $pending[$_] })
      [void][System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]$live, 100)
      foreach ($i in 0, 1) {
        if (-not $open[$i] -or -not $pending[$i].IsCompleted) { continue }
        $line = $pending[$i].GetAwaiter().GetResult()
        if ($null -eq $line) { $open[$i] = $false; continue }
        & $handle $line
        $pending[$i] = $readers[$i].ReadLineAsync()
      }
      if ($OnExited -and -not $exitedSeen -and -not $timedOut -and $p.HasExited) {
        $exitedSeen = $true
        & $OnExited
      }
      # The deadline holds whether or not the direct child has exited: a grandchild may keep the pipes open.
      # A child that exited 0 while a grandchild held the pipes past the deadline counts as timed out (124).
      if (-not $timedOut -and [DateTime]::UtcNow -ge $deadline) {
        $timedOut = $true
        & $kill
        $drainUntil = [DateTime]::UtcNow.AddSeconds(1)   # then read what is left, for a bounded time only
      }
      if ($drainUntil -and [DateTime]::UtcNow -ge $drainUntil) { break }
    }
    if (-not $timedOut) {
      # The pipes are closed but the child may still run (it closed its stdio): wait only for what is left of the timeout.
      $remaining = [int][Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
      if (-not $p.WaitForExit($remaining)) { $timedOut = $true; & $kill }
    }
    if ($timedOut) { [void]$p.WaitForExit(2000) }
    if ($TailLines -gt 0) { foreach ($l in $tail) { Write-Host $l } }
    @{ ExitCode = $(if ($timedOut) { 124 } else { [int]$p.ExitCode }); TimedOut = $timedOut }
  }
  finally { $writer.Dispose(); $p.Dispose() }
}

# The environment for git and gh that autopilot runs on the agent's behalf: only these inherited variables, so nothing the
# agent exported (GIT_*, GH_*, BROWSER, EDITOR, PAGER, ...) reaches them. Use with -CleanEnvironment.
# Settings every host git gets, as GIT_CONFIG_COUNT/KEY/VALUE environment entries (git 2.31+), so argument lists stay as they
# are and the settings beat any repo or user config. gh gets them too: it starts git itself (`git remote -v`, `git config`,
# sometimes `git status`). No hooks, no fsmonitor, no submodules, only https and ssh, ssh as itself.   # spike: M7
# C1: the credential helper list is reset (an empty value) and holds only gh's, as `autopilot push` sets it, so no helper from
# a config file runs; core.askPass is empty, so no askpass program runs. Pairs in order: a key may repeat.
# include.path cannot be pinned (git follows includes while it reads each file); the pins win over anything included, the repo
# config is denyWrite for the sandbox and GIT_CONFIG_NOSYSTEM drops the system file.   # spike: M7
$script:ApHostGitConfig = @(
  , @('protocol.allow', 'never'); , @('protocol.https.allow', 'always'); , @('protocol.ssh.allow', 'always'); , @('core.sshCommand', 'ssh')
  , @('core.fsmonitor', 'false'); , @('core.hooksPath', '/dev/null'); , @('submodule.recurse', 'false')
  , @('credential.helper', ''); , @('credential.helper', '!gh auth git-credential'); , @('core.askPass', '')
)

function Get-ApGitHardEnv {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  # GIT_NO_REPLACE_OBJECTS: refs/replace/<sha> (sandbox-writable, also through packed-refs) would make git read another object
  # in place of <sha>: a checkout of a verified sha could write an agent's tree while rev-parse still shows the real sha.
  $e = @{ GIT_CONFIG_NOSYSTEM = '1'; GIT_NO_REPLACE_OBJECTS = '1' }
  $i = 0
  foreach ($pair in $script:ApHostGitConfig) { $e["GIT_CONFIG_KEY_$i"] = $pair[0]; $e["GIT_CONFIG_VALUE_$i"] = $pair[1]; $i++ }
  $e['GIT_CONFIG_COUNT'] = "$i"
  $e
}

# Get-ApHostEnv plus Get-ApGitHardEnv: the whole environment of a hardened host git or gh started with -CleanEnvironment.
function Get-ApHardHostEnv {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  $e = Get-ApHostEnv
  $g = Get-ApGitHardEnv
  foreach ($k in $g.Keys) { $e[$k] = $g[$k] }
  $e
}

function Get-ApHostEnv {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  $envOut = @{}
  foreach ($k in 'PATH', 'HOME', 'LANG', 'TMPDIR', 'SSH_AUTH_SOCK', 'USERPROFILE', 'SystemRoot', 'APPDATA', 'LOCALAPPDATA') {
    $v = [Environment]::GetEnvironmentVariable($k)
    if ($v) { $envOut[$k] = $v }
  }
  $envOut
}
