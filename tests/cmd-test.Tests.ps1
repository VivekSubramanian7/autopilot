BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
}

Describe 'Invoke-ApTest' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    $script:log = [System.Collections.Generic.List[string]]::new()
    $script:polls = 0
    $script:timeline = @()          # one entry per poll: @{ Labels; Comments; Prs }
    $script:registry = $true
    $script:planBody = "<!-- autopilot:plan -->`n``````yaml`nstories:`n  - id: s1`n``````"
    Mock Start-ApTestSleep -ModuleName Autopilot {}
    Mock Read-ApChoice -ModuleName Autopilot { $null }
    Mock Invoke-ApExternal -ModuleName Autopilot {
      $a = $Arguments -join ' '
      $t = $script:timeline
      $ok = { param($out) [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' } }
      if ($a -like 'api repos/o/r/contents/*') {
        if ($script:registry) { return (& $ok '{"content":"ZmVhdHVyZXM6IFtdCg=="}') }
        return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'HTTP 404: Not Found' }
      }
      if ($a -eq 'api user') { return (& $ok '{"login":"bot"}') }
      if ($a -like 'issue create*') { $script:log.Add($a); return (& $ok 'https://github.com/o/r/issues/7') }
      if ($a -like 'issue view*') {
        $i = [math]::Min($script:polls, $t.Count - 1); $script:polls++
        $e = $t[$i]
        $json = @{ labels = @($e.Labels | ForEach-Object { @{ name = $_ } }); comments = @($e.Comments | ForEach-Object { @{ author = @{ login = 'bot' }; body = $_; createdAt = '2026-12-01T00:00:00Z'; url = '' } }) } | ConvertTo-Json -Depth 6
        return (& $ok $json)
      }
      if ($a -like 'pr list*') {
        $e = $t[[math]::Max(0, [math]::Min($script:polls, $t.Count) - 1)]
        $json = ConvertTo-Json -InputObject @($e.Prs | ForEach-Object { @{ number = $_; state = 'OPEN'; headRefName = 'agent/issue-7-s1' } }) -Depth 4
        return (& $ok $json)
      }
      $script:log.Add($a)
      & $ok ''
    }
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'exits 1 with the hint and creates no issue when the repo has no registry' {
    $script:registry = $false
    $out = Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(5)) 6>&1 | Out-String
    $out | Should -Match 'autopilot map'
    $script:log | Where-Object { $_ -like 'issue create*' } | Should -BeNullOrEmpty
    (Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(5)) 6>$null) | Should -Be 1
  }

  It 'files the issue with the title, body and label, and succeeds on plan, story PR and a done note' {
    $script:timeline = @(
      @{ Labels = @('agent'); Comments = @(); Prs = @() },
      @{ Labels = @('agent', 'agent:planned'); Comments = @($script:planBody); Prs = @() },
      @{ Labels = @('agent', 'agent:planned'); Comments = @($script:planBody); Prs = @(12) },
      @{ Labels = @('agent', 'agent:planned'); Comments = @($script:planBody, "<!-- autopilot:note story=s1 result=done -->`nPR #12"); Prs = @(12) })
    $out = @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(30)) 6>&1)
    $out[-1] | Should -Be 0
    $text = ($out | Out-String)
    $text | Should -Match 'posted a plan'
    $text | Should -Match 'agent:planned'
    $text | Should -Match 'story PR is open on agent/issue-7-s1'
    $text | Should -Match 'reported the story done'
    $text | Should -Match 'stories:'
    $create = $script:log | Where-Object { $_ -like 'issue create*' }
    $create | Should -Match '--title autopilot test \d{8}-\d{4}'
    $create | Should -Match 'autopilot-test\.md'
    $create | Should -Match 'hello from autopilot'
    $create | Should -Match '--label agent'
    Should -Invoke Start-ApTestSleep -ModuleName Autopilot -Times 3 -Exactly
  }

  It 'prints each transition once' {
    $script:timeline = @(
      @{ Labels = @('agent'); Comments = @($script:planBody); Prs = @() },
      @{ Labels = @('agent'); Comments = @($script:planBody); Prs = @() },
      @{ Labels = @('agent'); Comments = @($script:planBody, "<!-- autopilot:note story=s1 result=done -->`nPR #12"); Prs = @(12) })
    $text = (Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(30)) 6>&1 | Out-String)
    ([regex]::Matches($text, 'posted a plan')).Count | Should -Be 1
  }

  It 'fails on agent:failed and shows the last handoff note, redacting secrets' {
    $script:timeline = @(
      @{ Labels = @('agent'); Comments = @(); Prs = @() },
      @{ Labels = @('agent', 'agent:failed'); Comments = @("<!-- autopilot:note -->`nstuck with ghp_abcdefghijklmnopqrstuvwxyz0123456789"); Prs = @() })
    $out = @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(30)) 6>&1)
    $out[-1] | Should -Be 1
    $text = ($out | Out-String)
    $text | Should -Match 'agent:failed'
    $text | Should -Match 'stuck with'
    $text | Should -Not -Match 'ghp_abcdefghijklmnopqrstuvwxyz0123456789'
  }

  It 'fails on a result=failed note without further sleeps, and never counts it as success' {
    $script:timeline = @(@{ Labels = @('agent'); Comments = @("<!-- autopilot:note story=s1 result=failed -->`nbuild broke"); Prs = @() })
    $out = @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(30)) 6>&1)
    $out[-1] | Should -Be 1
    $text = ($out | Out-String)
    $text | Should -Match 'reported the story failed'
    $text | Should -Match 'build broke'
    $text | Should -Not -Match 'Success'
    Should -Invoke Start-ApTestSleep -ModuleName Autopilot -Times 0 -Exactly
  }

  It 'ignores unmarked comments claiming done' {
    $script:timeline = @(@{ Labels = @('agent'); Comments = @("autopilot-result: done pr=12", "result=done"); Prs = @() })
    $out = @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(2)) 6>&1)
    $out[-1] | Should -Be 1
    ($out | Out-String) | Should -Match 'Timed out'
  }

  It 'fails on agent:needs-info' {
    $script:timeline = @(@{ Labels = @('agent', 'agent:needs-info'); Comments = @("<!-- autopilot:note -->`nwhich file?"); Prs = @() })
    $out = @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(30)) 6>&1)
    $out[-1] | Should -Be 1
    ($out | Out-String) | Should -Match 'which file\?'
  }

  It 'times out with a mocked sleep' {
    $script:timeline = @(@{ Labels = @('agent'); Comments = @(); Prs = @() })
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $out = @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(3)) 6>&1)
    $sw.Elapsed.TotalSeconds | Should -BeLessThan 1
    $out[-1] | Should -Be 1
    ($out | Out-String) | Should -Match 'Timed out'
    Should -Invoke Start-ApTestSleep -ModuleName Autopilot -Times 3 -Exactly
  }

  It 'defaults the repo to the first configured repo' {
    $script:timeline = @(@{ Labels = @('agent'); Comments = @("<!-- autopilot:note story=s1 result=done -->"); Prs = @(12) })
    @(Invoke-ApTest -Timeout ([TimeSpan]::FromMinutes(3)) 6>$null)[-1] | Should -Be 0
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -ParameterFilter { $Arguments[0] -eq 'issue' -and $Arguments[1] -eq 'create' -and $Arguments -contains 'o/r' }
  }

  Context 'cleanup' {
    BeforeEach {
      $script:timeline = @(@{ Labels = @('agent'); Comments = @("<!-- autopilot:note story=s1 result=done -->"); Prs = @(12) })
    }
    It 'does nothing after no answer' {
      @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(3)) 6>$null)[-1] | Should -Be 0
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'pr' -and $Arguments[1] -eq 'close' }
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { $Arguments -contains 'DELETE' }
    }
    It 'does nothing when the answer is to leave them' {
      Mock Read-ApChoice -ModuleName Autopilot { 'Leave them' }
      Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(3)) 6>$null | Out-Null
      Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { $Arguments[1] -eq 'close' }
    }
    It 'closes the PR and the issue, then deletes the branch, after a yes' {
      Mock Read-ApChoice -ModuleName Autopilot { 'Clean up (close the PR and issue, delete the branch)' }
      Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(3)) 6>$null | Out-Null
      $script:log | Where-Object { $_ -notlike 'issue create*' } | Should -Be @(
        'pr close 12 --repo o/r', 'issue close 7 --repo o/r', 'api -X DELETE repos/o/r/git/refs/heads/agent/issue-7-s1')
    }
    It 'reports a failed cleanup step, keeps going and never throws' {
      Mock Read-ApChoice -ModuleName Autopilot { 'Clean up (close the PR and issue, delete the branch)' }
      Mock Invoke-ApExternal -ModuleName Autopilot { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'boom' } } -ParameterFilter { $Arguments[0] -eq 'pr' -and $Arguments[1] -eq 'close' }
      $out = @(Invoke-ApTest -Repo 'o/r' -Timeout ([TimeSpan]::FromMinutes(3)) 6>&1)
      $out[-1] | Should -Be 0
      ($out | Out-String) | Should -Match 'Could not clean up PR #12'
      $script:log | Should -Contain 'api -X DELETE repos/o/r/git/refs/heads/agent/issue-7-s1'
    }
  }
}
