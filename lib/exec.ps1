#Requires -Version 7.4
function New-ApProcessInfo {
  [CmdletBinding()]
  param([string]$Name, [string[]]$Arguments, [string]$WorkingDirectory, [hashtable]$Environment, [bool]$Redirect, [bool]$CleanEnvironment)
  $psi = [System.Diagnostics.ProcessStartInfo]::new($Name)
  foreach ($a in @($Arguments)) { $psi.ArgumentList.Add([string]$a) }
  if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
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
function Invoke-ApExternalStreaming {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Name,
    [string[]]$Arguments = @(),
    [string]$WorkingDirectory,
    [hashtable]$Environment,
    [Parameter(Mandatory)][timespan]$Timeout,
    [Parameter(Mandatory)][string]$LogPath,
    [int]$TailLines
  )
  $logDir = Split-Path -Parent ([IO.Path]::GetFullPath($LogPath))
  if ($logDir) { [void](New-Item -ItemType Directory -Path $logDir -Force) }
  $psi = New-ApProcessInfo -Name $Name -Arguments $Arguments -WorkingDirectory $WorkingDirectory -Environment $Environment -Redirect $true
  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo = $psi
  $writer = [IO.StreamWriter]::new([IO.File]::Open([IO.Path]::GetFullPath($LogPath), [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite))
  $writer.AutoFlush = $true
  $tail = [System.Collections.Generic.Queue[string]]::new()
  $timedOut = $false
  try {
    [void]$p.Start()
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
