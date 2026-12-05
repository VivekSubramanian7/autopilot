BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force   # pre-flight F3
  function script:Ok($Out = '') { [pscustomobject]@{ ExitCode = 0; StdOut = $Out; StdErr = '' } }
  function script:Post([string[]]$Arguments) {
    $all = @(Invoke-ApCli -Command post -Arguments $Arguments 2>&1 6>&1)
    @{
      Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
      Out  = @($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
      Err  = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_.Exception.Message })
    }
  }
  function script:Body([string]$Name, [string]$Text) {
    $p = Join-Path $script:Bodies $Name
    [IO.File]::WriteAllText($p, $Text)
    $p
  }
  # The gh call autopilot made: its argument list joined with '|', and its stdin.
  function script:GhCall { $script:Calls[-1] }
  # Writes run r1's work queue (pr-create and plan posts name their item).
  function script:Queue([object[]]$Items) {
    $dir = Join-Path (Get-ApPaths).Runs 'r1'
    [void](New-Item -ItemType Directory -Path $dir -Force)
    Set-Content (Join-Path $dir 'queue-work.json') (ConvertTo-Json @{ runId = 'r1'; phase = 'work'; items = @($Items) } -Depth 5)
  }
  $script:StoryItem = @{ index = 2; repo = 'o/r'; number = 5; kind = 'story'; storyId = 's1'; jobs = @('implement_story'); branch = 'agent/issue-5-s1'; defaultBranch = 'main' }
}

Describe 'autopilot post' {
  BeforeAll { $script:OldHome = $env:AUTOPILOT_HOME }
  AfterAll {
    if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome }
    Remove-Variable -Name ApPostTestCalls, ApPostTestSummaryBody -Scope Global -ErrorAction SilentlyContinue
  }
  BeforeEach {
    $global:ApPostTestSummaryBody = $null
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:Ws = Join-Path $root 'ws'
    $script:Bodies = Join-Path $Ws '.autopilot-bodies'
    [void](New-Item -ItemType Directory -Path $Bodies -Force)
    $env:AUTOPILOT_HOME = Join-Path $root 'home'
    [void](New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME)
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $Ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    # A global, because a closure would lose the mock's bound parameters.
    $script:Calls = $global:ApPostTestCalls = [System.Collections.Generic.List[object]]::new()
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith {
      $global:ApPostTestCalls.Add(@{ Name = $Name; Args = ($Arguments -join '|'); Input = $InputText; Clean = [bool]$CleanEnvironment; Env = $Environment })
      if ($Arguments[0] -eq 'api' -and $Arguments -notcontains '--method') {
        $body = if ($global:ApPostTestSummaryBody) { $global:ApPostTestSummaryBody } else { "<!-- autopilot:summary -->`nRun r0" }
        [pscustomobject]@{ ExitCode = 0; StdOut = (ConvertTo-Json @{ body = $body; issue_url = 'https://api.github.com/repos/o/r/issues/9' }); StdErr = '' }
      }
      elseif ($Arguments[0] -eq 'api') { [pscustomobject]@{ ExitCode = 0; StdOut = '{"id":77,"html_url":"https://github.com/o/r/pull/5#discussion_r77"}'; StdErr = '' } }
      else { [pscustomobject]@{ ExitCode = 0; StdOut = "https://github.com/o/r/issues/5#issuecomment-99`n"; StdErr = '' } }
    }
  }

  It 'issue-comment: posts the body on stdin, prints the URL and deletes the file' {
    $f = Body 'r1-2-note.md' "<!-- autopilot:note -->`nDone."
    $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'r1-2-note.md')
    $r.Code | Should -Be 0
    $r.Out | Should -Contain 'https://github.com/o/r/issues/5#issuecomment-99'
    (GhCall).Name | Should -Be 'gh'
    (GhCall).Clean | Should -BeTrue
    (GhCall).Env.Keys | Should -Not -Contain 'GH_HOST'
    (GhCall).Args | Should -Be 'issue|comment|5|--repo|o/r|--body-file|-'
    (GhCall).Input | Should -Be "<!-- autopilot:note -->`nDone."
    Test-Path $f | Should -BeFalse
  }
  It 'pr-comment' {
    $null = Body 'n.md' '<!-- autopilot:note -->'
    (Post @('--repo', 'o/r', '--kind', 'pr-comment', '--target', '5', '--file', 'n.md')).Code | Should -Be 0
    (GhCall).Args | Should -Be 'pr|comment|5|--repo|o/r|--body-file|-'
  }
  It 'pr-create: needs base, head and title; --draft is optional' {
    Queue @($script:StoryItem)
    $null = Body 'pr.md' "<!-- autopilot:pr -->`nAutopilot-Story: #5/s1`nPart of #5"
    (Post @('--repo', 'o/r', '--kind', 'pr-create', '--item', 'r1/2', '--file', 'pr.md', '--base', 'main', '--head', 'agent/issue-5-s1', '--title', 'Round totals', '--draft')).Code | Should -Be 0
    (GhCall).Args | Should -Be 'pr|create|--repo|o/r|--base|main|--head|agent/issue-5-s1|--title=Round totals|--body-file|-|--draft'
    $null = Body 'pr2.md' '<!-- autopilot:pr -->'
    $r = Post @('--repo', 'o/r', '--kind', 'pr-create', '--item', 'r1/2', '--file', 'pr2.md', '--base', 'main', '--head', 'agent/issue-5-s1')
    $r.Code | Should -Be 1
    ($r.Err -join ' ') | Should -Match '--title'
  }
  It 'review: posts the checked JSON payload to the reviews endpoint' {
    $null = Body 'rv.json' '{"event":"COMMENT","body":"<!-- autopilot:review -->\nsum","comments":[{"path":"a.ts","line":3,"side":"RIGHT","body":"<!-- autopilot:review -->\nx"}]}'
    $r = Post @('--repo', 'o/r', '--kind', 'review', '--target', '5', '--file', 'rv.json')
    $r.Code | Should -Be 0
    (GhCall).Args | Should -Be 'api|--method|POST|repos/o/r/pulls/5/reviews|--input|-'
    $sent = (GhCall).Input | ConvertFrom-Json
    $sent.event | Should -Be 'COMMENT'
    $sent.comments[0].path | Should -Be 'a.ts'
  }
  It 'review-reply: wraps the plain body in JSON' {
    $null = Body 'rr.md' "<!-- autopilot:note -->`nFixed."
    (Post @('--repo', 'o/r', '--kind', 'review-reply', '--target', '5', '--comment-id', '123', '--file', 'rr.md')).Code | Should -Be 0
    (GhCall).Args | Should -Be 'api|--method|POST|repos/o/r/pulls/5/comments/123/replies|--input|-'
    ((GhCall).Input | ConvertFrom-Json).body | Should -Be "<!-- autopilot:note -->`nFixed."
  }
  It 'summary-update: checks the comment is the summary on that issue, then patches it by id' {
    $null = Body 's.md' "<!-- autopilot:summary -->`nRun r1"
    (Post @('--repo', 'o/r', '--kind', 'summary-update', '--target', '9', '--comment-id', '456', '--file', 's.md')).Code | Should -Be 0
    $script:Calls[0].Args | Should -Be 'api|repos/o/r/issues/comments/456'
    (GhCall).Args | Should -Be 'api|--method|PATCH|repos/o/r/issues/comments/456|--input|-'
    ((GhCall).Input | ConvertFrom-Json).body | Should -Be "<!-- autopilot:summary -->`nRun r1"
  }
  It 'review-reply and summary-update need --comment-id' {
    $null = Body 'rr.md' '<!-- autopilot:note -->'
    (Post @('--repo', 'o/r', '--kind', 'review-reply', '--target', '5', '--file', 'rr.md')).Code | Should -Be 1
    $script:Calls.Count | Should -Be 0
  }
  It 'refuses a file name with a path or ..: <_>' -ForEach @('../x.md', 'a/b.md', '..', '.', 'x y.md', ('a' * 81)) {
    $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', $_)
    $r.Code | Should -Be 1
    $r.Err[0] | Should -BeLike 'autopilot post:*'
    $script:Calls.Count | Should -Be 0
  }
  It 'refuses a symbolic link, even to a marked file' {
    $target = Join-Path $TestDrive 'outside.md'
    Set-Content $target '<!-- autopilot:note -->'
    [void](New-Item -ItemType SymbolicLink -Path (Join-Path $Bodies 'l.md') -Target $target)
    $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'l.md')
    $r.Code | Should -Be 1
    ($r.Err -join ' ') | Should -Match 'regular file'
    $script:Calls.Count | Should -Be 0
  }
  It 'refuses a FIFO without opening it' -Skip:($IsWindows) {
    & mkfifo (Join-Path $Bodies 'p.md')
    (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'p.md')).Code | Should -Be 1
  }
  It 'refuses a bodies folder that is a link' {
    $other = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $other)
    Set-Content (Join-Path $other 'n.md') '<!-- autopilot:note -->'
    Remove-Item -LiteralPath $Bodies -Recurse -Force
    [void](New-Item -ItemType SymbolicLink -Path $Bodies -Target $other)
    (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'n.md')).Code | Should -Be 1
    $script:Calls.Count | Should -Be 0
  }
  It 'refuses a file over 1 MB' {
    $null = Body 'big.md' ('<!-- autopilot:note -->' + ('x' * 1048577))
    (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'big.md')).Code | Should -Be 1
  }
  It 'refuses an unmarked body and keeps the file' {
    $f = Body 'u.md' 'Hello'
    $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'u.md')
    $r.Code | Should -Be 1
    ($r.Err -join ' ') | Should -Match '<!-- autopilot:'
    Test-Path $f | Should -BeTrue
    $script:Calls.Count | Should -Be 0
  }
  It 'refuses a review with an extra key' {
    $null = Body 'rv.json' '{"event":"COMMENT","body":"<!-- autopilot:review -->","comments":[],"extra":1}'
    $r = Post @('--repo', 'o/r', '--kind', 'review', '--target', '5', '--file', 'rv.json')
    $r.Code | Should -Be 1
    ($r.Err -join ' ') | Should -Match 'extra'
  }
  It 'refuses an extra key in a review comment' {
    $null = Body 'rv.json' '{"event":"COMMENT","body":"<!-- autopilot:review -->","comments":[{"path":"a","line":1,"body":"<!-- autopilot:review -->","position":2}]}'
    (Post @('--repo', 'o/r', '--kind', 'review', '--target', '5', '--file', 'rv.json')).Code | Should -Be 1
  }
  It 'refuses a review whose event is <_>' -ForEach 'APPROVE', 'REQUEST_CHANGES' {
    $null = Body 'rv.json' ('{"event":"' + $_ + '","body":"<!-- autopilot:review -->","comments":[]}')
    (Post @('--repo', 'o/r', '--kind', 'review', '--target', '5', '--file', 'rv.json')).Code | Should -Be 1
    $script:Calls.Count | Should -Be 0
  }
  It 'refuses a review with an unmarked inline comment' {
    $null = Body 'rv.json' '{"event":"COMMENT","body":"<!-- autopilot:review -->","comments":[{"path":"a","line":1,"body":"plain"}]}'
    (Post @('--repo', 'o/r', '--kind', 'review', '--target', '5', '--file', 'rv.json')).Code | Should -Be 1
  }
  It 'redacts secrets before sending and warns on stderr' {
    $null = Body 'n.md' "<!-- autopilot:note -->`ntoken ghp_abcdefghijklmnopqrstuvwxyz0123"
    $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'n.md')
    $r.Code | Should -Be 0
    (GhCall).Input | Should -Not -Match 'ghp_'
    (GhCall).Input | Should -Match '\[REDACTED\]'
    ($r.Err -join ' ') | Should -Match 'redact'
  }
  It 'refuses a repo that is not in the config' {
    $null = Body 'n.md' '<!-- autopilot:note -->'
    (Post @('--repo', 'x/y', '--kind', 'issue-comment', '--target', '5', '--file', 'n.md')).Code | Should -Be 1
    $script:Calls.Count | Should -Be 0
  }
  It 'refuses an unknown kind and a bad target' {
    $null = Body 'n.md' '<!-- autopilot:note -->'
    (Post @('--repo', 'o/r', '--kind', 'merge', '--target', '5', '--file', 'n.md')).Code | Should -Be 1
    (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', 'x', '--file', 'n.md')).Code | Should -Be 1
  }
  It 'summary-update refuses a comment that is not a summary' {
    $global:ApPostTestSummaryBody = 'a human comment'
    $null = Body 's.md' '<!-- autopilot:summary -->'
    (Post @('--repo', 'o/r', '--kind', 'summary-update', '--target', '9', '--comment-id', '456', '--file', 's.md')).Code | Should -Be 1
    @($script:Calls | Where-Object { $_.Args -like '*PATCH*' }).Count | Should -Be 0
  }
  It 'summary-update refuses a summary on another issue' {
    $null = Body 's.md' '<!-- autopilot:summary -->'
    (Post @('--repo', 'o/r', '--kind', 'summary-update', '--target', '19', '--comment-id', '456', '--file', 's.md')).Code | Should -Be 1
    @($script:Calls | Where-Object { $_.Args -like '*PATCH*' }).Count | Should -Be 0
  }
  It 'redacts a secret in the PR title and passes it as one --title= argument' {
    Queue @($script:StoryItem)
    $null = Body 'pr.md' '<!-- autopilot:pr -->'
    $r = Post @('--repo', 'o/r', '--kind', 'pr-create', '--item', 'r1/2', '--file', 'pr.md', '--base', 'main', '--head', 'agent/issue-5-s1', '--title', 'leak ghp_abcdefghijklmnopqrstuvwxyz0123')
    $r.Code | Should -Be 0
    (GhCall).Args | Should -BeLike '*|--title=leak `[REDACTED`]|*'
    ($r.Err -join ' ') | Should -Match 'redact'
  }
  It 'refuses a hard-linked body file' -Skip:($IsWindows) {
    $other = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).md"
    Set-Content $other '<!-- autopilot:note -->'
    [void](New-Item -ItemType HardLink -Path (Join-Path $Bodies 'h.md') -Target $other)
    (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'h.md')).Code | Should -Be 1
    $script:Calls.Count | Should -Be 0
  }
  Context 'M2: pr-create is bound to its item: --head is the item''s branch and --base its default branch' {
    BeforeEach {
      Queue @(
        $script:StoryItem
        @{ index = 3; repo = 'o/r'; number = 0; kind = 'audit'; jobs = @('audit_knowledge'); branch = '_detached-r1-3'; defaultBranch = 'main' }
        @{ index = 4; repo = 'o/r'; number = 8; kind = 'pr'; jobs = @('review_pr'); branch = 'feature/x'; defaultBranch = 'main' }
        @{ index = 5; repo = 'o/other'; number = 5; kind = 'story'; storyId = 's1'; jobs = @('implement_story'); branch = 'agent/issue-5-s1'; defaultBranch = 'main' }
      )
      $null = Body 'pr.md' '<!-- autopilot:pr -->'
      $script:PrArgs = @('--repo', 'o/r', '--kind', 'pr-create', '--file', 'pr.md', '--title', 'T')
    }
    It 'refuses pr-create without --item, and calls nothing' {
      $r = Post ($script:PrArgs + @('--base', 'main', '--head', 'agent/issue-5-s1'))
      $r.Code | Should -Be 1
      ($r.Err -join ' ') | Should -Match '--item'
      $script:Calls.Count | Should -Be 0
    }
    It 'refuses a story''s pr-create whose head is not the story branch (for example a human''s branch)' {
      $r = Post ($script:PrArgs + @('--item', 'r1/2', '--base', 'main', '--head', 'feature/x'))
      $r.Code | Should -Be 1
      ($r.Err -join ' ') | Should -Match 'agent/issue-5-s1'
      $script:Calls.Count | Should -Be 0
    }
    It 'refuses a base other than the item''s default branch' {
      $r = Post ($script:PrArgs + @('--item', 'r1/2', '--base', 'release', '--head', 'agent/issue-5-s1'))
      $r.Code | Should -Be 1
      ($r.Err -join ' ') | Should -Match 'main'
      $script:Calls.Count | Should -Be 0
    }
    It 'a knowledge audit: head must be the prefix, knowledge- and a yyyyMMdd date' {
      (Post ($script:PrArgs + @('--item', 'r1/3', '--base', 'main', '--head', 'agent/knowledge-20261205'))).Code | Should -Be 0
      (GhCall).Args | Should -BeLike '*|--base|main|--head|agent/knowledge-20261205|*'
      $null = Body 'pr.md' '<!-- autopilot:pr -->'
      (Post ($script:PrArgs + @('--item', 'r1/3', '--base', 'main', '--head', 'agent/issue-5-s1'))).Code | Should -Be 1
      $script:Calls.Count | Should -Be 1
    }
    It 'refuses an item that opens no pull request (a review) and an item of another repo' {
      (Post ($script:PrArgs + @('--item', 'r1/4', '--base', 'main', '--head', 'feature/x'))).Code | Should -Be 1
      (Post ($script:PrArgs + @('--item', 'r1/5', '--base', 'main', '--head', 'agent/issue-5-s1'))).Code | Should -Be 1
      $script:Calls.Count | Should -Be 0
    }
  }
  Context 'I1: plan markers are bound to plan items, and posting one withdraws plan-ok' {
    BeforeEach {
      $dir = Join-Path (Get-ApPaths).Runs 'r1'
      [void](New-Item -ItemType Directory -Path $dir -Force)
      $items = @(
        @{ index = 1; repo = 'o/r'; number = 5; kind = 'issue'; jobs = @('plan_issue') }
        @{ index = 2; repo = 'o/r'; number = 5; kind = 'story'; storyId = 's1'; jobs = @('implement_story') }
      )
      Set-Content (Join-Path $dir 'queue-plan.json') (ConvertTo-Json @{ runId = 'r1'; phase = 'plan'; items = @($items[0]) } -Depth 5)
      Set-Content (Join-Path $dir 'queue-work.json') (ConvertTo-Json @{ runId = 'r1'; phase = 'work'; items = @($items[1]) } -Depth 5)
      $script:plan = "<!-- autopilot:plan -->`n``````yaml`nstories: []`n``````"
    }
    It 'a plan item: removes plan-ok from the issue first, then posts the plan' {
      $f = Body 'p.md' $script:plan
      $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--item', 'r1/1', '--file', 'p.md')
      $r.Code | Should -Be 0
      $script:Calls.Count | Should -Be 2
      $script:Calls[0].Args | Should -Be 'issue|edit|5|--repo|o/r|--remove-label|plan-ok'
      $script:Calls[0].Clean | Should -BeTrue
      $script:Calls[1].Args | Should -Be 'issue|comment|5|--repo|o/r|--body-file|-'
      Test-Path $f | Should -BeFalse
    }
    It 'refuses a plan marker without --item, and calls nothing' {
      Body 'p.md' $script:plan | Out-Null
      (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'p.md')).Code | Should -Be 1
      $script:Calls.Count | Should -Be 0
    }
    It 'refuses a plan marker from an item that does not plan (a story worker)' {
      Body 'p.md' "<!-- autopilot:plan   -->`nx" | Out-Null
      $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--item', 'r1/2', '--file', 'p.md')
      $r.Code | Should -Be 1
      ($r.Err -join ' ') | Should -Match 'plan'
      $script:Calls.Count | Should -Be 0
    }
    It 'refuses a plan marker for another issue or repo than the item''s, or an unknown item' {
      Body 'p.md' $script:plan | Out-Null
      (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '6', '--item', 'r1/1', '--file', 'p.md')).Code | Should -Be 1
      (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--item', 'r1/9', '--file', 'p.md')).Code | Should -Be 1
      (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--item', 'nonsense', '--file', 'p.md')).Code | Should -Be 1
      $script:Calls.Count | Should -Be 0
    }
    It 'refuses a plan marker in any kind but issue-comment' {
      Body 'p.md' $script:plan | Out-Null
      (Post @('--repo', 'o/r', '--kind', 'pr-comment', '--target', '5', '--item', 'r1/1', '--file', 'p.md')).Code | Should -Be 1
      $script:Calls.Count | Should -Be 0
    }
    It 'posts nothing when removing plan-ok fails (exit 2)' {
      Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { $global:ApPostTestCalls.Add(@{ Args = ($Arguments -join '|') }); [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'HTTP 502' } }
      $f = Body 'p.md' $script:plan
      (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--item', 'r1/1', '--file', 'p.md')).Code | Should -Be 2
      @($script:Calls | Where-Object { $_.Args -like 'issue|comment|*' }).Count | Should -Be 0
      Test-Path $f | Should -BeTrue
    }
    It 'a non-plan body still needs no --item' {
      Body 'n.md' '<!-- autopilot:note -->' | Out-Null
      (Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'n.md')).Code | Should -Be 0
      $script:Calls.Count | Should -Be 1
    }
  }
  It 'exits 2 and keeps the file when gh fails' {
    Mock Invoke-ApExternal -ModuleName Autopilot -MockWith { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'HTTP 502' } }
    $f = Body 'n.md' '<!-- autopilot:note -->'
    $r = Post @('--repo', 'o/r', '--kind', 'issue-comment', '--target', '5', '--file', 'n.md')
    $r.Code | Should -Be 2
    ($r.Err -join ' ') | Should -Match 'HTTP 502'
    Test-Path $f | Should -BeTrue
  }
}

Describe 'the bodies folder' {
  BeforeAll { $script:OldHome = $env:AUTOPILOT_HOME }
  AfterAll { if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome } }
  It 'is created by autopilot lock acquire, so agents can write their bodies before the first post' {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $ws = Join-Path $root 'ws'
    [void](New-Item -ItemType Directory -Path $ws -Force)
    $env:AUTOPILOT_HOME = Join-Path $root 'home'
    [void](New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME)
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    Invoke-ApLockCommand -Action acquire 6>$null | Should -Be 0
    Test-Path -LiteralPath (Join-Path $ws '.autopilot-bodies') -PathType Container | Should -BeTrue
    Invoke-ApLockCommand -Action release | Should -Be 0
  }
}
