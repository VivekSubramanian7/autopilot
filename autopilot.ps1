#Requires -Version 7.4
# No param block: a bound/advanced script would let common parameters and prefix matching hijack user flags (-v, -c, ...).
# The CLI boundary: every error autopilot writes reaches stderr as one plain line (the message only: no error view, no
# source location, no colour, no wrapping), redacted. Workers read autopilot's own exit codes by those lines.
$PSStyle.OutputRendering = 'PlainText'
try {
  Import-Module (Join-Path $PSScriptRoot 'Autopilot.psd1') -Force
  $Command = if ($args.Count) { [string]$args[0] } else { 'help' }
  $rest = [string[]]@($args | Select-Object -Skip 1)
  # 2>&1 streams: each error is written the moment it arrives. Write-Host output goes straight to stdout, unchanged.
  # The command's return value (its exit code) is the only int that comes through.
  $code = Invoke-ApCli -Command $Command -Arguments $rest 2>&1 | ForEach-Object {
    if ($_ -is [System.Management.Automation.ErrorRecord]) { [Console]::Error.WriteLine((Protect-ApText $_.Exception.Message)) }
    elseif ($_ -is [int]) { $_ }
    else { [Console]::Out.WriteLine([string]$_) }
  } | Select-Object -Last 1
  exit $(if ($code -is [int]) { $code } else { 1 })
} catch {
  $text = $_.Exception.Message
  if (Get-Command Protect-ApText -ErrorAction SilentlyContinue) { $text = Protect-ApText $text }
  [Console]::Error.WriteLine("autopilot: $text")
  exit 1
}
