#Requires -Version 7.4
# Load order: errors first, then the other core files, then the platform layer.
$lib = Join-Path $PSScriptRoot 'lib'
. (Join-Path $lib 'errors.ps1')
foreach ($f in Get-ChildItem -Path $lib -Filter *.ps1 -File | Where-Object Name -ne 'errors.ps1' | Sort-Object Name) { . $f.FullName }
$steps = Join-Path $lib 'steps'
if (Test-Path $steps) { foreach ($f in Get-ChildItem -Path $steps -Filter *.ps1 -File | Sort-Object Name) { . $f.FullName } }
. (Join-Path $lib 'platform/platform.ps1')
Export-ModuleMember -Function *-Ap* -Variable Ap*
