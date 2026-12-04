#Requires -Version 7.4
# Installs the development dependencies for the current user.
$ErrorActionPreference = 'Stop'
$needed = @(
  @{ Name = 'Pester';           MinimumVersion = '6.2.0' }
  @{ Name = 'powershell-yaml' }
  @{ Name = 'PSScriptAnalyzer' }
)
foreach ($m in $needed) {
  $have = Get-Module -ListAvailable -Name $m.Name |
    Where-Object { -not $m.MinimumVersion -or $_.Version -ge [version]$m.MinimumVersion } |
    Select-Object -First 1
  if ($have) { Write-Host "ok   $($m.Name) $($have.Version)"; continue }
  Write-Host "installing $($m.Name)..."
  $p = @{ Name = $m.Name; Scope = 'CurrentUser'; Force = $true; AllowPrerelease = ($m.Name -eq 'Pester') }
  if ($m.MinimumVersion) { $p.MinimumVersion = $m.MinimumVersion }
  Install-Module @p
}
