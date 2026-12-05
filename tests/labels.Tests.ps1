BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Req([string]$Name, [string]$Color = '0E8A16', [string]$Desc = 'd') { @{ Name = $Name; Color = $Color; Description = $Desc } }
  function script:Ex([string]$Name, [string]$Color = '0E8A16', [string]$Desc = 'd') { [pscustomobject]@{ name = $Name; color = $Color; description = $Desc } }
  function script:Ok($Out = '', $Err = '') { [pscustomobject]@{ ExitCode = 0; StdOut = $Out; StdErr = $Err } }
  function script:Bad($Err) { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = $Err } }
}

Describe 'Get-ApRequiredLabels' {
  BeforeAll {
    $script:Cfg = Get-ApDefaultConfig
  }
  It 'returns the queue labels with the agreed colours' {
    $cfg = Get-ApRepoConfig -Config (Merge-ApHashtable -Base $script:Cfg -Override @{ repos = @(@{ name = 'o/r' }) }) -Repo 'o/r'
    $got = Get-ApRequiredLabels -RepoConfig $cfg
    ($got | ForEach-Object Name) | Should -Be @('agent', 'agent:working', 'agent:done', 'agent:failed', 'agent:reviewed', 'agent:planned', 'agent:needs-info', 'agent:replan')
    ($got | Where-Object Name -eq 'agent:failed').Color | Should -Be 'B60205'
    ($got | Where-Object Name -eq 'agent:planned').Color | Should -Be '0052CC'
    ($got | Where-Object Name -eq 'agent:needs-info').Color | Should -Be 'D876E3'
    ($got | Where-Object Name -eq 'agent:replan').Color | Should -Be 'E99695'
    $got | ForEach-Object { $_.Description | Should -Not -BeNullOrEmpty }
  }
  It 'adds plan-ok when approval is required and the scope label when set; uses the configured queue label' {
    $cfg = Get-ApRepoConfig -Config (Merge-ApHashtable -Base $script:Cfg -Override @{
        repos = @(@{ name = 'o/r' }); planning = @{ require_approval = $true }; pr_scope = @{ label = 'agent-help' }
        jobs = @{ issues_to_prs = @{ label = 'bot' } } }) -Repo 'o/r'
    $got = Get-ApRequiredLabels -RepoConfig $cfg
    $got[0].Name | Should -Be 'bot'
    ($got | Where-Object Name -eq 'plan-ok').Color | Should -Be '2EA44F'
    ($got | Where-Object Name -eq 'agent-help').Color | Should -Be '1D76DB'
  }
}

Describe 'Get-ApLabelChanges' {
  It 'creates a missing label' {
    $c = @(Get-ApLabelChanges -Repo 'o/r' -Existing @() -Required @(Req 'agent'))
    $c.Count | Should -Be 1
    $c[0].Area | Should -Be 'label'; $c[0].Action | Should -Be 'create'; $c[0].Repo | Should -Be 'o/r'; $c[0].Name | Should -Be 'agent'
    $c[0].To.Color | Should -Be '0E8A16'
  }
  It 'updates a wrong colour' {
    $c = @(Get-ApLabelChanges -Repo 'o/r' -Existing @(Ex 'agent' 'FFFFFF') -Required @(Req 'agent'))
    $c.Count | Should -Be 1
    $c[0].Action | Should -Be 'update'; $c[0].From.Color | Should -Be 'FFFFFF'; $c[0].To.Color | Should -Be '0E8A16'
  }
  It 'compares colours case-insensitively and treats a null description as empty' {
    @(Get-ApLabelChanges -Repo 'o/r' -Existing @(Ex 'agent' '0e8a16') -Required @(Req 'agent')).Count | Should -Be 0
    @(Get-ApLabelChanges -Repo 'o/r' -Existing @(Ex 'agent' '0E8A16' $null) -Required @(Req 'agent' '0E8A16' '')).Count | Should -Be 0
  }
  It 'updates a wrong description' {
    $c = @(Get-ApLabelChanges -Repo 'o/r' -Existing @(Ex 'agent' '0E8A16' 'old') -Required @(Req 'agent'))
    $c[0].Action | Should -Be 'update'
  }
  It 'Review Focus 5: Agent vs agent is an update that renames, not a create' {
    $c = @(Get-ApLabelChanges -Repo 'o/r' -Existing @(Ex 'Agent') -Required @(Req 'agent'))
    $c.Count | Should -Be 1
    $c[0].Action | Should -Be 'update'
    $c[0].From.Name | Should -Be 'Agent'
    $c[0].To.Name | Should -Be 'agent'
  }
  It 'plans nothing for identical labels' {
    @(Get-ApLabelChanges -Repo 'o/r' -Existing @(Ex 'agent') -Required @(Req 'agent')).Count | Should -Be 0
  }
  It 'never deletes an extra existing label' {
    $c = @(Get-ApLabelChanges -Repo 'o/r' -Existing @(Ex 'agent'; Ex 'bug' 'ff0000') -Required @(Req 'agent'))
    $c.Count | Should -Be 0
  }
}

Describe 'Get-ApLogIssueChange' {
  It 'plans a create when summaries are on and no issue is in state' {
    $c = Get-ApLogIssueChange -Repo 'o/r' -State @{ logIssues = @{} } -PostSummary $true
    $c.Area | Should -Be 'log-issue'; $c.Action | Should -Be 'create'; $c.Repo | Should -Be 'o/r'
  }
  It 'returns null when the issue is already in state' {
    Get-ApLogIssueChange -Repo 'o/r' -State @{ logIssues = @{ 'o/r' = 12 } } -PostSummary $true | Should -BeNullOrEmpty
  }
  It 'returns null when summaries are off' {
    Get-ApLogIssueChange -Repo 'o/r' -State @{ logIssues = @{} } -PostSummary $false | Should -BeNullOrEmpty
  }
}

Describe 'Invoke-ApChange' {
  It 'creates a label with an argument list' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
    $ch = @{ Area = 'label'; Action = 'create'; Repo = 'o/r'; Name = 'agent'; From = $null; To = (Req 'agent' '0E8A16' 'Say "hi" now') }
    $r = Invoke-ApChange -Change $ch
    $r.Finding | Should -BeNullOrEmpty
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter {
      $Name -eq 'gh' -and ($Arguments -join '|') -eq 'label|create|agent|--repo|o/r|--color|0E8A16|--description|Say "hi" now' }
  }
  It 'renames a label that differs only in case' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
    $ch = @{ Area = 'label'; Action = 'update'; Repo = 'o/r'; Name = 'agent'; From = (Req 'Agent'); To = (Req 'agent') }
    $null = Invoke-ApChange -Change $ch
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -ParameterFilter {
      ($Arguments -join '|') -eq 'label|edit|Agent|--repo|o/r|--name|agent|--color|0E8A16|--description|d' }
  }
  It 'returns an error finding with a redacted message when a label call fails, and does not throw' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'HTTP 403 token ghp_abcdefghijklmnopqrstuvwxyz0123' } }
    $ch = @{ Area = 'label'; Action = 'create'; Repo = 'o/r'; Name = 'agent'; From = $null; To = (Req 'agent') }
    $r = Invoke-ApChange -Change $ch
    $r.Result | Should -BeNullOrEmpty
    $r.Finding.Level | Should -Be 'error'
    $r.Finding.Message | Should -Match 'HTTP 403'
    $r.Finding.Message | Should -Not -Match 'ghp_'
  }
  It 'creates and pins the log issue and returns its number' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      if ($Arguments[1] -eq 'create') { [pscustomobject]@{ ExitCode = 0; StdOut = "https://github.com/o/r/issues/42`n"; StdErr = '' } } else { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
    }
    $r = Invoke-ApChange -Change @{ Area = 'log-issue'; Action = 'create'; Repo = 'o/r' }
    $r.Result | Should -Be 42
    $r.Finding | Should -BeNullOrEmpty
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Arguments[0] -eq 'issue' -and $Arguments[1] -eq 'create' -and $Arguments -contains 'autopilot log' } -Times 1
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { ($Arguments -join '|') -eq 'issue|pin|42|--repo|o/r' } -Times 1
  }
  It 'keeps the number and warns when the pin fails' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      if ($Arguments[1] -eq 'create') { [pscustomobject]@{ ExitCode = 0; StdOut = 'https://github.com/o/r/issues/42'; StdErr = '' } } else { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'pin limit reached' } }
    }
    $r = Invoke-ApChange -Change @{ Area = 'log-issue'; Action = 'create'; Repo = 'o/r' }
    $r.Result | Should -Be 42
    $r.Finding.Level | Should -Be 'warning'
    $r.Finding.Message | Should -Match 'pin'
  }
  It 'returns a null result and an error finding when the create fails' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'not signed in' } }
    $r = Invoke-ApChange -Change @{ Area = 'log-issue'; Action = 'create'; Repo = 'o/r' }
    $r.Result | Should -BeNullOrEmpty
    $r.Finding.Level | Should -Be 'error'
    $r.Finding.Message | Should -Match 'not signed in'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1
  }
  It 'throws on an unknown area' {
    { Invoke-ApChange -Change @{ Area = 'nope'; Action = 'create' } } | Should -Throw
  }
}
