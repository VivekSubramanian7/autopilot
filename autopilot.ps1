#Requires -Version 7.4
param(
  [Parameter(Position = 0)][string]$Command = 'help',
  [Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments
)
Import-Module (Join-Path $PSScriptRoot 'Autopilot.psd1') -Force
if ($null -eq $Arguments) { $Arguments = @() }
exit (Invoke-ApCli -Command $Command -Arguments $Arguments)
