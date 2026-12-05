#Requires -Version 7.4
# Lints install.sh: `zsh -n`, and shellcheck when it is installed (best effort). Task 17 adds install.ps1 later.
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot '../install.sh'
$failed = $false
& /bin/zsh -n $script
if ($LASTEXITCODE -ne 0) { Write-Host 'lint: zsh -n install.sh failed'; $failed = $true } else { Write-Host 'ok   zsh -n install.sh' }
if (Get-Command shellcheck -ErrorAction SilentlyContinue) {
  & shellcheck -s bash -S error $script
  if ($LASTEXITCODE -ne 0) { Write-Host 'lint: shellcheck failed'; $failed = $true } else { Write-Host 'ok   shellcheck install.sh' }
}
else { Write-Host 'note: shellcheck is not installed; skipped' }
exit ($failed ? 1 : 0)
