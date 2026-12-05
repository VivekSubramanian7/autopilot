#Requires -Version 7.4
# Step 04: GitHub sign-in with a fine-grained PAT. The token goes from a hidden prompt straight to gh's stdin.

$script:ApPatUrl = 'https://github.com/settings/personal-access-tokens/new'

# The PAT permissions from the spec's Constraints, plus Administration when protect_main_on_github is on.
function Get-ApPatPermissionText {
  [CmdletBinding()]
  [OutputType([string[]])]
  param()
  $cfg = Read-ApSetupConfig
  $protect = $cfg -and $cfg['enforcement'] -is [System.Collections.IDictionary] -and $cfg['enforcement']['protect_main_on_github'] -eq $true
  $repos = @(Get-ApSetupRepos)
  $lines = @(
    'Create a fine-grained personal access token:'
    "  Repository access: only select repositories$(if ($repos.Count) { " ($($repos -join ', '))" } else { ' (the repos autopilot will work on)' })"
    '  Repository permissions:'
    '    Read and write: Contents, Issues, Pull requests'
    '    Read-only: Actions, Commit statuses (so fix_ci can read runs and failing logs)'
  )
  if ($protect) { $lines += '    Read and write: Administration (protect_main_on_github is on)' }
  $lines += '    Metadata: read-only (GitHub adds it by itself)'
  $lines += '  Do not grant: Workflows, so the agent cannot change .github/workflows'
  if (-not $protect) { $lines += '  Do not grant: Administration (only needed when protect_main_on_github is on)' }
  [string[]]$lines
}

# gh can read every configured repo; before the config exists (or with no repos yet), gh is signed in.
function Test-ApGitHubAccess {
  [CmdletBinding()]
  [OutputType([bool])]
  param([switch]$Throw)
  $repos = @(Get-ApSetupRepos)
  if (-not $repos.Count) {
    if (Test-ApSetupCommand -Name 'gh' -Arguments @('auth', 'status')) { return $true }
    if ($Throw) { throw 'gh auth status says gh is not signed in.' }
    return $false
  }
  foreach ($repo in $repos) {
    if (-not (Test-ApSetupCommand -Name 'gh' -Arguments @('repo', 'view', $repo, '--json', 'name'))) {
      if ($Throw) { throw "gh cannot read $repo. Check that the token covers this repo." }
      return $false
    }
  }
  $true
}

function New-ApStepGitHub {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param()
  @{
    Id = 'github'; Number = 4; Title = 'GitHub sign-in'; NeedsClaude = $false; Platforms = @('macos', 'windows')
    Why = 'The agent reads and writes issues and PRs through the GitHub CLI, signed in with a token limited to your repos.'
    HelpSection = (Get-ApSetupHelpSection 'GitHub sign-in')
    Check = { Test-ApGitHubAccess }
    Do = {
      foreach ($line in Get-ApPatPermissionText) { Write-Host $line }
      Write-Host "Opening $($script:ApPatUrl) in your browser..."
      Open-ApBrowser -Url $script:ApPatUrl
      $secret = Read-ApSecret -Prompt 'Paste the token here (it is not shown)'
      try {
        if (-not $secret -or $secret.Length -eq 0) { throw 'No token was entered.' }
        $r = Invoke-ApExternal -Name 'gh' -Arguments @('auth', 'login', '--with-token') -InputText ([System.Net.NetworkCredential]::new('', $secret).Password)
        if ($r.ExitCode -ne 0) { throw (Protect-ApText "gh auth login exited $($r.ExitCode): $("$($r.StdErr)".Trim())") }
      } finally {
        if ($secret) { $secret.Dispose() }
      }
    }
    Verify = { Test-ApGitHubAccess -Throw }
  }
}
