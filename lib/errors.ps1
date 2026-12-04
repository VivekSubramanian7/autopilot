#Requires -Version 7.4
function New-ApError {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Message)
  [System.Management.Automation.ErrorRecord]::new(
    [System.InvalidOperationException]::new($Message), $Id,
    [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
}
