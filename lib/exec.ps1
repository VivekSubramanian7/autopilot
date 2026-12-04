#Requires -Version 7.4
function New-ApProcessInfo {
  [CmdletBinding()]
  param([string]$Name, [string[]]$Arguments, [string]$WorkingDirectory, [hashtable]$Environment, [bool]$Redirect)
  $psi = [System.Diagnostics.ProcessStartInfo]::new($Name)
  foreach ($a in @($Arguments)) { $psi.ArgumentList.Add([string]$a) }
  if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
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
    [hashtable]$Environment
  )
  $psi = New-ApProcessInfo -Name $Name -Arguments $Arguments -WorkingDirectory $WorkingDirectory -Environment $Environment -Redirect $true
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
    [hashtable]$Environment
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
