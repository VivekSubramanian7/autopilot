BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Cfg {
    param([string[]]$Repos = @('o/r'), [string[]]$Branches = @('main'), [string[]]$Reviewers = @(), $RepoOverride = @{})
    $c = Get-ApDefaultConfig
    $c['repos'] = @($Repos | ForEach-Object { $e = [ordered]@{ name = $_ }; foreach ($k in $RepoOverride.Keys) { $e[$k] = $RepoOverride[$k] }; $e })
    $c['pr_scope']['base_branches'] = $Branches
    $c['reviewers'] = $Reviewers
    $c
  }
  # Routes by the gh arguments: a hashtable of "needle" -> @{Exit; Out; Err}; unmatched calls succeed.
  function script:Route($Routes) {
    $script:routes = $Routes
    $script:calls = [System.Collections.Generic.List[string]]::new()
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      $line = $Arguments -join ' '
      $script:calls.Add($line)
      foreach ($k in $script:routes.Keys) {
        if ($line -like "*$k*") { $r = $script:routes[$k]; return [pscustomobject]@{ ExitCode = $r.Exit; StdOut = [string]$r.Out; StdErr = [string]$r.Err } }
      }
      [pscustomobject]@{ ExitCode = 0; StdOut = '{"isPrivate":true}'; StdErr = '' }
    }
  }
  $script:nf = @{ Exit = 1; Out = ''; Err = 'gh: Not Found (HTTP 404)' }
  function script:Online($Config) { @(Test-ApConfigOnline -Config $Config) }
}

Describe 'Test-ApConfigOnline' {
  BeforeEach { $script:calls = $null }

  It 'returns nothing for a healthy private repo' {
    Route @{}
    Online (Cfg -Reviewers @('alice')) | Should -BeNullOrEmpty
  }
  It 'errors on repos[i] when the repo cannot be resolved' {
    Route @{ 'repo view o/r' = @{ Exit = 1; Out = ''; Err = 'GraphQL: Could not resolve to a Repository with the name o/r.' } }
    $f = @(Online (Cfg))
    $f.Count | Should -Be 1
    $f[0].Level | Should -Be 'error'
    $f[0].Path | Should -Be 'repos[0]'
  }
  It 'errors on a public repo without allow_public' {
    Route @{ 'repo view' = @{ Exit = 0; Out = '{"isPrivate":false}'; Err = '' } }
    $f = @(Online (Cfg))
    $f[0].Level | Should -Be 'error'
    $f[0].Path | Should -Be 'repos[0]'
  }
  It 'warns on a public repo with allow_public' {
    Route @{ 'repo view' = @{ Exit = 0; Out = '{"isPrivate":false}'; Err = '' } }
    $f = @(Online (Cfg -RepoOverride @{ allow_public = $true }))
    $f.Count | Should -Be 1
    $f[0].Level | Should -Be 'warning'
    $f[0].Path | Should -Be 'repos[0]'
  }
  It 'errors on pr_scope.base_branches for a missing branch' {
    Route @{ 'branches/gone' = $script:nf }
    $f = @(Online (Cfg -Branches @('main', 'gone')))
    $f.Count | Should -Be 1
    $f[0].Level | Should -Be 'error'
    $f[0].Path | Should -Be 'pr_scope.base_branches'
    $f[0].Message | Should -BeLike '*gone*'
  }
  It 'URL-encodes slashes in branch names' {
    Route @{}
    Online (Cfg -Branches @('release/1.0')) | Out-Null
    $script:calls | Should -Contain 'api repos/o/r/branches/release%2F1.0'
  }
  It 'warns on reviewers for an unknown user' {
    Route @{ 'users/ghost' = $script:nf }
    $f = @(Online (Cfg -Reviewers @('alice', 'ghost')))
    $f.Count | Should -Be 1
    $f[0].Level | Should -Be 'warning'
    $f[0].Path | Should -Be 'reviewers'
    $f[0].Message | Should -BeLike '*ghost*'
  }
  It 'checks a team reviewer through the org teams endpoint' {
    Route @{ 'teams/gone' = $script:nf }
    $f = @(Online (Cfg -Reviewers @('acme/core', 'acme/gone')))
    $script:calls | Should -Contain 'api orgs/acme/teams/core'
    $f.Count | Should -Be 1
    $f[0].Level | Should -Be 'warning'
    $f[0].Path | Should -Be 'reviewers'
  }
  It 'reports one github error and stops on a non-404 failure' {
    Route @{ 'repo view' = @{ Exit = 4; Out = ''; Err = 'To get started with GitHub CLI, please run: gh auth login ghp_abcdefghijklmnopqrstuvwxyz' } }
    $f = @(Online (Cfg -Repos @('o/a', 'o/b') -Reviewers @('alice')))
    $f.Count | Should -Be 1
    $f[0].Level | Should -Be 'error'
    $f[0].Path | Should -Be 'github'
    $f[0].Message | Should -Not -BeLike '*ghp_abcdef*'
    $script:calls.Count | Should -Be 1
  }
  It 'stops after a later non-404 failure with no per-item cascade' {
    Route @{ 'branches/' = @{ Exit = 1; Out = ''; Err = 'HTTP 403: API rate limit exceeded' } }
    $f = @(Online (Cfg -Repos @('o/a', 'o/b') -Branches @('main', 'dev') -Reviewers @('alice')))
    $f.Count | Should -Be 1
    $f[0].Path | Should -Be 'github'
    @($script:calls | Where-Object { $_ -like '*users/*' }).Count | Should -Be 0
  }
  It 'skips repos with an invalid name shape' {
    Route @{}
    $c = Cfg
    $c['repos'] = @([ordered]@{ name = 5 }, 'junk')
    Online $c | Should -BeNullOrEmpty
    $script:calls.Count | Should -Be 0
  }
}
