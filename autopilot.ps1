#Requires -Version 7.4
# No param block: a bound/advanced script would let common parameters and prefix matching hijack user flags (-v, -c, ...).
Import-Module (Join-Path $PSScriptRoot 'Autopilot.psd1') -Force
$Command = if ($args.Count) { [string]$args[0] } else { 'help' }
$rest = [string[]]@($args | Select-Object -Skip 1)
exit (Invoke-ApCli -Command $Command -Arguments $rest)
