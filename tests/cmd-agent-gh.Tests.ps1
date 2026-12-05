BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force   # pre-flight F3
  function script:Run-Ap([string]$Command, [string[]]$Arguments) {
    $all = @(Invoke-ApCli -Command $Command -Arguments $Arguments 2>&1 6>&1)
    @{
      Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
      Out  = (@($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData }) -join "`n")
      Err  = (@($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_.Exception.Message }) -join "`n")
    }
  }
  function script:Gh { @($global:ApAgentGhCalls | ForEach-Object { $_.Args -join '|' }) }
}

Describe 'autopilot label, read and merge' {
  BeforeAll { $script:OldHome = $env:AUTOPILOT_HOME }
  AfterAll {
    if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome }
    Remove-Variable -Name ApAgentGhCalls, ApAgentGhOut -Scope Global -ErrorAction SilentlyContinue
  }
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config @"
version: 1
workspace: /ws
schedule:
  timezone: UTC
reviewers: [alice, bob]
pr_scope:
  label: agent-help
repos:
  - name: o/r
  - name: o/m
    merge:
      allowed: true
      require_label: ship-it
"@
    $global:ApAgentGhCalls = [System.Collections.Generic.List[object]]::new()
    $global:ApAgentGhOut = @{}
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      $global:ApAgentGhCalls.Add(@{ Name = $Name; Args = [string[]]$Arguments; Clean = [bool]$CleanEnvironment })
      $key = $Arguments[0..1] -join ' '
      $out = if ($global:ApAgentGhOut.ContainsKey($key)) { $global:ApAgentGhOut[$key] } else { '' }
      [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' }
    }
  }

  Context 'label' {
    It 'adds and removes agent labels with one fixed gh call and a clean environment' {
      $r = Run-Ap label @('--repo', 'o/r', '--target', '12', '--add', 'agent:done', '--remove', 'agent:failed', '--remove', 'agent:working')
      $r.Code | Should -Be 0
      Gh | Should -Be @('issue|edit|12|--repo|o/r|--add-label|agent:done|--remove-label|agent:failed|--remove-label|agent:working')
      $global:ApAgentGhCalls[0].Clean | Should -BeTrue
    }
    It 'refuses <_> with exit 1 and calls nothing' -ForEach 'plan-ok', 'agent', 'agent-help', 'bug' {
      (Run-Ap label @('--repo', 'o/r', '--target', '12', '--add', $_)).Code | Should -Be 1
      (Run-Ap label @('--repo', 'o/r', '--target', '12', '--remove', $_)).Code | Should -Be 1
      Gh | Should -BeNullOrEmpty
    }
    It 'removes agent:replan but never adds it' {
      (Run-Ap label @('--repo', 'o/r', '--target', '12', '--remove', 'agent:replan')).Code | Should -Be 0
      (Run-Ap label @('--repo', 'o/r', '--target', '12', '--add', 'agent:replan')).Code | Should -Be 1
    }
    It 'requests review from the configured reviewers, skipping the PR author' {
      $global:ApAgentGhOut['pr view'] = '{"author":{"login":"bob"}}'
      (Run-Ap label @('--repo', 'o/r', '--target', '12', '--request-review')).Code | Should -Be 0
      (Gh)[-1] | Should -Be 'pr|edit|12|--repo|o/r|--add-reviewer|alice'
    }
    It 'marks a PR ready' {
      (Run-Ap label @('--repo', 'o/r', '--target', '12', '--ready')).Code | Should -Be 0
      Gh | Should -Be @('pr|ready|12|--repo|o/r')
    }
    It 'refuses a repo that is not configured, and a call with nothing to do' {
      (Run-Ap label @('--repo', 'x/y', '--target', '12', '--add', 'agent:done')).Code | Should -Be 1
      (Run-Ap label @('--repo', 'o/r', '--target', '12')).Code | Should -Be 1
      Gh | Should -BeNullOrEmpty
    }
  }

  Context 'read' {
    It 'reads an issue with fixed fields from github.com, redacted' {
      $global:ApAgentGhOut['issue view'] = '{"number":12,"body":"token ghp_abcdefghijklmnopqrstuvwxyz0123"}'
      $r = Run-Ap read @('--repo', 'o/r', '--kind', 'issue', '--target', '12')
      $r.Code | Should -Be 0
      Gh | Should -Be @('issue|view|12|--repo|github.com/o/r|--json|number,title,state,author,labels,comments')
      $r.Out | Should -Not -Match 'ghp_'
    }
    It 'reads a PR, its diff and its files' {
      (Run-Ap read @('--repo', 'o/r', '--kind', 'pr', '--target', '3')).Code | Should -Be 0
      (Run-Ap read @('--repo', 'o/r', '--kind', 'pr-diff', '--target', '3')).Code | Should -Be 0
      (Run-Ap read @('--repo', 'o/r', '--kind', 'pr-files', '--target', '3')).Code | Should -Be 0
      Gh | Should -Be @('pr|view|3|--repo|github.com/o/r|--json|number,title,state,isDraft,author,labels,comments,headRefName,baseRefName',
        'pr|diff|3|--repo|github.com/o/r', 'pr|view|3|--repo|github.com/o/r|--json|files')
    }
    It 'reads the inline review comments with their ids' {
      $global:ApAgentGhOut['api --hostname'] = '[[{"id":7,"path":"a.ts","line":3,"body":"fix","user":{"login":"h"},"created_at":"x","in_reply_to_id":null,"extra":1}]]'
      $r = Run-Ap read @('--repo', 'o/r', '--kind', 'pr-review-comments', '--target', '3')
      $r.Code | Should -Be 0
      Gh | Should -Be @('api|--hostname|github.com|--paginate|--slurp|repos/o/r/pulls/3/comments')
      $j = $r.Out | ConvertFrom-Json
      $j[0].id | Should -Be 7
      $j[0].user | Should -Be 'h'
      $j[0].PSObject.Properties.Name | Should -Not -Contain 'extra'
    }
    It 'finds the log issue by its exact title, or says none' {
      $global:ApAgentGhOut['issue list'] = '[{"number":4,"title":"autopilot log 2"},{"number":5,"title":"autopilot log"}]'
      (Run-Ap read @('--repo', 'o/r', '--kind', 'log-issue')).Out | Should -Be '5'
      $global:ApAgentGhOut['issue list'] = '[]'
      (Run-Ap read @('--repo', 'o/r', '--kind', 'log-issue')).Out | Should -Be 'none'
    }
    It 'refuses an unknown kind and a missing target' {
      (Run-Ap read @('--repo', 'o/r', '--kind', 'secrets', '--target', '3')).Code | Should -Be 1
      (Run-Ap read @('--repo', 'o/r', '--kind', 'pr')).Code | Should -Be 1
      Gh | Should -BeNullOrEmpty
    }
  }

  Context 'merge' {
    BeforeEach {
      $script:Pr = @{ Number = 9; HeadRef = 'agent/issue-1-s1'; BaseRef = 'main'; IsDraft = $false; IsCrossRepository = $false; BehindBy = 0
        Labels = @('agent:done', 'ship-it'); Checks = @(@{ Name = 'ci'; Conclusion = 'SUCCESS' }); Comments = @(); Author = 'me'
        Commits = @(@{ Oid = 'abc999'; Date = '2026-12-01T00:00:00Z'; IsAgent = $true }); CreatedAt = '2026-12-01T00:00:00Z'; UpdatedAt = '2026-12-01T00:00:00Z' }
      $pr = $script:Pr
      Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith ({ @{ Repo = 'o/m'; HasWorkflows = $true; PullRequests = @($pr); DefaultBranch = 'main' } }.GetNewClosure())
    }
    It 'merges with the configured method, pinned to the checked head commit, never --admin or --auto' {
      $r = Run-Ap merge @('--repo', 'o/m', '--pr', '9')
      $r.Code | Should -Be 0
      Gh | Should -Be @('pr|merge|9|--repo|o/m|--squash|--match-head-commit|abc999')
    }
    It 'refuses when the merge rules do not hold (here: CI red), exit 3' {
      $script:Pr.Checks = @(@{ Name = 'ci'; Conclusion = 'FAILURE' })
      (Run-Ap merge @('--repo', 'o/m', '--pr', '9')).Code | Should -Be 3
      Gh | Should -BeNullOrEmpty
    }
    It 'refuses a PR that is not open' {
      (Run-Ap merge @('--repo', 'o/m', '--pr', '10')).Code | Should -Be 3
    }
    It 'refuses a repo where merge is not allowed, exit 1' {
      (Run-Ap merge @('--repo', 'o/r', '--pr', '9')).Code | Should -Be 1
      Gh | Should -BeNullOrEmpty
    }
  }
}
