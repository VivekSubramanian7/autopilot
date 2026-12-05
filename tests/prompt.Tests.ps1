BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force

  # The golden configs. Each starts from the defaults with one repo.
  function script:New-PromptConfig([string]$Name) {
    $c = Get-ApDefaultConfig
    $c.repos = @([ordered]@{ name = 'o/r' })
    $c.workspace = '/ws'   # the bodies folder is under the workspace; a fixed one keeps the goldens machine-independent
    switch ($Name) {
      'defaults' { }
      'merge' {
        $c.merge.allowed = $true
        $c.jobs.update_from_main.on = $true
        $c.reviewers = @('expert-login', 'second-login')
        $c.rules.extra_instructions = "Run npm run lint before pushing.`n"
      }
      'noreview' { $c.jobs.review_prs.on = $false }
      'opus-implementer' { $c.models.implementer = 'opus' }
      default { throw "unknown config $Name" }
    }
    $c
  }

  function script:Get-Golden([string]$RelPath, [string]$Actual) {
    $path = Join-Path $PSScriptRoot "golden/$RelPath"
    if ($env:AP_UPDATE_GOLDEN) {
      [void](New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force)
      Set-Content -LiteralPath $path -Value $Actual -NoNewline -Encoding utf8NoBOM
    }
    Get-Content -LiteralPath $path -Raw
  }

  # Literal substring checks: -BeLike treats backticks and brackets as wildcard syntax, and prompts are full of both.
  function script:Assert-Has([string]$Text, [string]$Part) { $Text.Contains($Part) | Should -BeTrue -Because "the text should contain: $Part" }
  function script:Assert-HasNot([string]$Text, [string]$Part) { $Text.Contains($Part) | Should -BeFalse -Because "the text should not contain: $Part" }

  function script:Get-AllText($Prompts) {
    @($Prompts.Run, $Prompts.Planner, $Prompts.Worker, $Prompts.Mapper) + @($Prompts.Agents.Values)
  }

  function script:Get-FrontMatter([string]$Text) {
    $lines = $Text -split "`n"
    $end = [array]::IndexOf($lines[1..($lines.Count - 1)], '---') + 1
    $fm = [ordered]@{}
    foreach ($l in $lines[1..($end - 1)]) { if ($l -match '^(\w+):\s*(.*)$') { $fm[$Matches[1]] = $Matches[2] } }
    $fm
  }
}

Describe 'New-ApPrompts golden files' {
  # Set AP_UPDATE_GOLDEN=1 to rewrite the golden files, then read the diff.
  It 'renders the <Prompt> prompt for the <Config> config exactly as the golden file' -ForEach @(
    foreach ($cfg in 'defaults', 'merge', 'noreview') { foreach ($p in 'Run', 'Planner', 'Worker', 'Mapper') { @{ Config = $cfg; Prompt = $p } } }
  ) {
    $actual = (New-ApPrompts -Config (New-PromptConfig $Config))[$Prompt]
    $actual | Should -BeExactly (Get-Golden "prompt-$Config-$($Prompt.ToLowerInvariant()).md" $actual)
  }

  It 'renders the agent definition files for the <_> config exactly as the golden folder' -ForEach 'defaults', 'opus-implementer' {
    $agents = (New-ApPrompts -Config (New-PromptConfig $_)).Agents
    foreach ($name in $agents.Keys) {
      $agents[$name] | Should -BeExactly (Get-Golden "agents-$_/$name.md" $agents[$name]) -Because $name
    }
    $files = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot "golden/agents-$_") -File | ForEach-Object { $_.BaseName } | Sort-Object)
    $files | Should -Be @($agents.Keys)
  }
}

Describe 'New-ApPrompts output shape' {
  BeforeAll { $script:p = New-ApPrompts -Config (New-PromptConfig 'defaults') }

  It 'returns Run, Planner, Worker, Mapper and Agents' {
    @($p.Keys) | Should -Be @('Run', 'Planner', 'Worker', 'Mapper', 'Agents')
  }

  It 'returns the six agents with their keys sorted' {
    @($p.Agents.Keys) | Should -Be @('explorer', 'implementer', 'implementer-escalation', 'knowledge', 'planner', 'reviewer')
  }

  It 'is deterministic: the same config renders the same bytes' {
    $again = New-ApPrompts -Config (New-PromptConfig 'defaults')
    foreach ($k in 'Run', 'Planner', 'Worker', 'Mapper') { $again[$k] | Should -BeExactly $p[$k] }
    foreach ($k in $p.Agents.Keys) { $again.Agents[$k] | Should -BeExactly $p.Agents[$k] }
  }

  It 'contains no dates, no placeholders and no template markers' {
    foreach ($t in Get-AllText $p) {
      $t | Should -Not -Match '\d{4}-\d{2}-\d{2}'
      $t | Should -Not -Match '\{\{'
      $t | Should -Not -Match '<!-- (job:|/job|if:|/if)'
      $t | Should -Not -Match "`r"
    }
  }

  It 'contains no platform-specific wording' {
    foreach ($t in Get-AllText $p) { $t | Should -Not -Match '(?i)macos|windows|launchd|keychain|homebrew|seatbelt|cloudroom' }
  }

  It 'throws on a placeholder the renderer does not know' {
    $dir = Join-Path $TestDrive 'tpl'
    Copy-Item -Path (Join-Path $PSScriptRoot '../templates') -Destination $dir -Recurse
    Add-Content -LiteralPath (Join-Path $dir 'run-prompt.md') -Value 'Oops {{no_such_value}}'
    { New-ApPrompts -Config (New-PromptConfig 'defaults') -TemplateDir $dir } | Should -Throw '*no_such_value*'
  }
}

Describe 'Agent definition files' {
  BeforeAll { $script:cfg = New-PromptConfig 'defaults'; $script:p = New-ApPrompts -Config $cfg }

  # Ruling: Claude Code needs '---' on line 1, so the managed marker is a YAML comment on the first line inside the front matter.
  It '<_> starts with front matter whose first line is the managed marker, then name, description, model and tools' -ForEach 'explorer', 'implementer', 'implementer-escalation', 'knowledge', 'planner', 'reviewer' {
    $text = $p.Agents[$_]
    ($text -split "`n")[0] | Should -BeExactly '---'
    ($text -split "`n")[1] | Should -BeExactly '# <!-- managed by autopilot -->'
    ($text -split "`n")[1] | Should -BeExactly $ApAgentManagedLine
    $fmText = ($text -split "(?m)^---\n", 3)[1]
    { ConvertFrom-Yaml $fmText } | Should -Not -Throw
    (ConvertFrom-Yaml $fmText).name | Should -BeExactly $_
    $fm = Get-FrontMatter $text
    @($fm.Keys) | Should -Be @('name', 'description', 'model', 'tools')
    $fm.name | Should -BeExactly $_
    $fm.description | Should -Not -BeNullOrEmpty
  }

  It 'takes each model from models' {
    $map = @{ explorer = 'explorer'; implementer = 'implementer'; 'implementer-escalation' = 'implementer_escalation'; knowledge = 'knowledge'; planner = 'planner'; reviewer = 'reviewer' }
    foreach ($name in $map.Keys) { (Get-FrontMatter $p.Agents[$name]).model | Should -BeExactly $cfg.models[$map[$name]] -Because $name }
  }

  It 'gives the explorer neither Edit nor Write' {
    $tools = (Get-FrontMatter $p.Agents.explorer).tools -split ',\s*'
    $tools | Should -Not -Contain 'Edit'
    $tools | Should -Not -Contain 'Write'
    $tools | Should -Contain 'Read'
  }

  It 'gives every worker agent the same tools (one shared, cacheable tool set)' {
    $sets = @('implementer', 'implementer-escalation', 'reviewer', 'knowledge' | ForEach-Object { (Get-FrontMatter $p.Agents[$_]).tools })
    @($sets | Select-Object -Unique).Count | Should -Be 1
  }

  It 'uses the planner prompt for the planner and the worker prompt for the workers' {
    $p.Agents.planner.EndsWith($p.Planner) | Should -BeTrue
    foreach ($n in 'implementer', 'implementer-escalation', 'reviewer', 'knowledge') { $p.Agents[$n].EndsWith($p.Worker) | Should -BeTrue -Because $n }
    $p.Agents.explorer | Should -Match '(?i)read-only'
  }

  It 'changes only implementer.md when only models.implementer changes' {
    $d = (New-ApPrompts -Config (New-PromptConfig 'opus-implementer')).Agents
    $changed = @($p.Agents.Keys | Where-Object { $p.Agents[$_] -cne $d[$_] })
    $changed | Should -Be @('implementer')
  }
}

Describe 'Prompt content' {
  BeforeAll {
    $script:p = New-ApPrompts -Config (New-PromptConfig 'defaults')
    $script:m = New-ApPrompts -Config (New-PromptConfig 'merge')
    $script:n = New-ApPrompts -Config (New-PromptConfig 'noreview')
  }

  It 'mapper: drafts .autopilot/Dockerfile when there is none (pre-flight F32)' {
    Assert-Has $p.Mapper '.autopilot/Dockerfile'
    Assert-Has $p.Mapper '.devcontainer/'
    Assert-Has $p.Mapper 'docs/features'
  }

  It 'planner: never edits code and posts the plan marker with a yaml fence' {
    Assert-Has $p.Planner 'Never edit code'
    Assert-Has $p.Planner '<!-- autopilot:plan -->'
    Assert-Has $p.Planner '```yaml'
    Assert-Has $p.Planner 'autopilot plan validate --repo'
    Assert-Has $p.Planner '<!-- autopilot:note plan=invalid -->'
    Assert-Has $p.Planner '## Plan errors'
    Assert-Has $p.Planner 'at most 6 stories'
  }

  It 'worker: story PR body lines, never a closing keyword' {
    Assert-Has $p.Worker 'Autopilot-Story: #<n>/<story-id>'
    Assert-Has $p.Worker 'Part of #<n>'
    $p.Worker | Should -Not -Match 'Closes #'
  }

  It 'worker: the exact markers and the commit trailer' {
    foreach ($s in '<!-- autopilot:note -->', '<!-- autopilot:note story=<id> result=done -->', '<!-- autopilot:review -->', 'Autopilot-Run: <run-id>') {
      Assert-Has $p.Worker "$s"
    }
  }

  It 'worker: reads the brief sections by their real names' {
    foreach ($s in '## Workspace', '## Story', '## Jobs', '## Knowledge', 'No sandbox') { Assert-Has $p.Worker "$s" }
  }

  It 'worker: one never-call list on every OS' {
    Assert-Has $p.Worker 'Never call `docker`, `colima`, `limactl`, `wsl`, `launchctl` or `sudo`'
  }

  It 'planner, worker and mapper carry the fixed safety paragraph' {
    foreach ($t in $p.Planner, $p.Worker, $p.Mapper) { Assert-Has $t "$ApSafetyParagraph" }
  }

  It 'merge off: says never merge and has no merge section' {
    $p.Worker | Should -Match 'never merge'
    Assert-HasNot $p.Worker '### merge'
    Assert-HasNot $p.Worker 'autopilot merge'
  }

  It 'merge on: has the merge section with the configured method' {
    Assert-Has $m.Worker '### merge'
    Assert-Has $m.Worker 'autopilot merge --repo <owner/repo> --pr <n>'
    Assert-Has $m.Worker '(`--squash`)'
    Assert-Has $m.Worker '### update_from_main'
    Assert-HasNot $p.Worker '### update_from_main'
  }

  It 'review_prs off everywhere: no review section' {
    Assert-HasNot $n.Worker '### review_prs'
    Assert-Has $p.Worker '### review_prs'
  }

  It 'includes a job section when the job is on in any repo' {
    $c = New-PromptConfig 'noreview'
    $c.repos = @([ordered]@{ name = 'o/r' }, [ordered]@{ name = 'o/s'; jobs = @{ review_prs = @{ on = $true } } })
    Assert-Has (New-ApPrompts -Config $c).Worker '### review_prs'
  }

  It 'fills in reviewers and extra instructions' {
    Assert-Has $m.Worker 'autopilot label --repo <owner/repo> --target <n> --request-review'
    Assert-Has $m.Worker '(expert-login,second-login)'
    Assert-Has $m.Worker 'Run npm run lint before pushing.'
    Assert-HasNot $p.Worker '--request-review'
  }

  It 'lists per-repo values that differ between repos' {
    $c = New-PromptConfig 'defaults'
    $c.repos = @([ordered]@{ name = 'o/r' }, [ordered]@{ name = 'o/s'; jobs = @{ issues_to_prs = @{ branch_prefix = 'bot/' } } })
    $w = (New-ApPrompts -Config $c).Worker
    Assert-Has $w '`<branch_prefix>issue-<n>-<story-id>`'
    Assert-Has $w '`branch_prefix` is `agent/` in o/r, `bot/` in o/s'
    Assert-Has $p.Worker '`agent/issue-<n>-<story-id>`'
  }

  It 'run lead: the steps come in the brief''s order' {
    $steps = 'autopilot lock acquire', 'autopilot queue --phase plan --json', 'autopilot queue --json', '<!-- autopilot:summary -->',
      'autopilot worktree prepare --item <run-id>/<index>', 'autopilot scope --repo', 'autopilot sweep', 'autopilot lock release'
    # Each step must appear after the one before it (the plan phase also prepares worktrees, so search onwards).
    $from = 0
    foreach ($step in $steps) {
      $at = $p.Run.IndexOf($step, $from, [StringComparison]::Ordinal)
      $at | Should -BeGreaterOrEqual 0 -Because "'$step' should follow the step before it"
      $from = $at + $step.Length
    }
  }

  It 'run lead: names the agent per item, the escalation model and the limits' {
    foreach ($s in '`planner`', '`implementer-escalation`', '`reviewer`', '`knowledge`', '`implementer`', '`model` is `opus`', '45m', '4h', 'up to 1 story items', 'exit code 3', 'exit code 2', 'exit code 5', 'exit code 4') {
      $p.Run.Contains($s, [StringComparison]::OrdinalIgnoreCase) | Should -BeTrue -Because $s
    }
  }

  It 'run lead: summary steps are absent when post_summary is off' {
    $c = New-PromptConfig 'defaults'
    $c.run.post_summary = $false
    Assert-HasNot (New-ApPrompts -Config $c).Run '<!-- autopilot:summary -->'
  }
}

Describe 'Fix round 1' {
  BeforeAll {
    $script:p = New-ApPrompts -Config (New-PromptConfig 'defaults')
    function script:Get-Section([string]$Text, [string]$From, [string]$To) {
      $a = $Text.IndexOf($From, [StringComparison]::Ordinal); $b = $Text.IndexOf($To, $a + 1, [StringComparison]::Ordinal)
      $a | Should -BeGreaterOrEqual 0; $b | Should -BeGreaterThan $a
      $Text.Substring($a, $b - $a)
    }
  }

  It 'run lead: checks what the worker already posted before marking an item failed, so a failure is never counted twice' {
    Assert-Has $p.Run 'autopilot read --repo <owner/repo> --kind issue --target <number>'
    Assert-Has $p.Run 'autopilot read --repo <owner/repo> --kind pr --target <number>'
    Assert-Has $p.Run 'Only if the worker left no `result=` note and no `agent:done` or `agent:failed` label of its own'
    Assert-Has $p.Run '"no result line"'
    Assert-Has $p.Worker 'A `result=done` note names the pull request you opened, as `PR #<number>`.'
    # the timeout / missing-line path goes through that check
    Assert-Has (Get-Section $p.Run '## Step 5' '## Step 6') 'mark it failed (after the check above)'
  }

  It 'run lead: an abandon note goes only on a story issue; PR abandons are recorded in the summary only (controller ruling)' {
    $stop = Get-Section $p.Run '## Step 6' '## Step 7'
    Assert-Has $stop '<!-- autopilot:note story=<story-id> -->'
    Assert-HasNot $stop '`<!-- autopilot:note -->`'
    Assert-Has $stop 'post nothing on GitHub'
  }

  It 'worker: sandbox exit codes 5, 6 and 124 mean autopilot''s outcome only with an autopilot sandbox: line' {
    Assert-Has $p.Worker 'only when stderr has a line starting `autopilot sandbox:`'
    Assert-Has $p.Worker 'Without that line, the exit code is the command''s own result'
    Assert-Has $p.Worker 'Exit code 1 or 2 with an `autopilot sandbox:` line means the sandbox itself failed'
  }

  It 'worker: reads CLAUDE.md from the brief''s Knowledge list instead of assuming it is loaded' {
    Assert-HasNot $p.Worker 'already loaded'
    Assert-Has $p.Worker 'Read the repo''s `CLAUDE.md` (listed under `## Knowledge`) first, if it exists.'
  }
}

Describe 'Controller rulings' {
  BeforeAll { $script:p = New-ApPrompts -Config (New-PromptConfig 'defaults') }

  It 'ruling 1: every posted comment, review and reply starts with an autopilot marker' {
    foreach ($t in $p.Run, $p.Planner, $p.Worker) { Assert-Has $t 'Every comment, review and reply you post starts with an `<!-- autopilot:` marker' }
    # The needs-info / duplicate / won't-fix comment, and replies on review threads, are marked.
    $p.Planner | Should -Match '(?s)needs-info.*<!-- autopilot:note -->'
    $p.Worker | Should -Match '(?s)reply.*review thread.*<!-- autopilot:note -->'
  }

  It 'ruling 2: the reviewer submits exactly one COMMENT review that holds every inline comment' {
    Assert-Has $p.Worker 'exactly one review'
    Assert-Has $p.Worker '"event": "COMMENT"'
    Assert-Has $p.Worker '"comments": ['
    Assert-Has $p.Worker 'autopilot post --repo <owner/repo> --kind review --target <n> --file <run-id>-<index>-review.json'
    Assert-Has $p.Worker 'Never post inline comments outside that review'
  }

  It 'ruling 3: re-planning posts a new plan comment and never edits one' {
    Assert-Has $p.Planner 'Never edit an existing plan comment'
    Assert-Has $p.Planner 'post a new plan comment'
  }

  It 'ruling 4: workers never touch .git, git worktree/config/submodule, or paths outside the worktree' {
    foreach ($s in '`.git` file', '`git worktree`', '`git config`', '`git submodule`', 'outside your worktree') { Assert-Has $p.Worker "$s" }
  }
}

Describe 'Task 12 rulings 2: every GitHub write goes through autopilot post' {
  BeforeAll {
    $script:p = New-ApPrompts -Config (New-PromptConfig 'defaults')
    $script:m = New-ApPrompts -Config (New-PromptConfig 'merge')
  }

  It 'no prompt passes a body by heredoc, stdin or a gh body file' {
    foreach ($t in (Get-AllText $p) + (Get-AllText $m)) {
      foreach ($bad in '<<', '--body-file', '--input', 'on stdin', '-F body', 'gh issue comment', 'gh pr comment', 'gh pr create', '--method POST', '--method PATCH') {
        Assert-HasNot $t $bad
      }
    }
  }

  It 'run lead: posts failure notes and the summary, and updates the summary, through autopilot post' {
    Assert-Has $p.Run 'autopilot post --repo <owner/repo> --kind issue-comment --target <log-issue> --file <run-id>-summary-<owner>__<repo>.md'
    Assert-Has $p.Run 'autopilot post --repo <owner/repo> --kind summary-update --target <log-issue> --comment-id <id> --file <run-id>-summary-<owner>__<repo>.md'
    Assert-Has $p.Run '/ws/.autopilot-bodies/'
  }

  It 'planner: validates the plan file in the bodies folder, then posts that same file' {
    Assert-Has $p.Planner 'autopilot plan validate --repo <owner/repo> --file <run-id>-<index>-plan.md'
    Assert-Has $p.Planner 'autopilot post --repo <owner/repo> --kind issue-comment --target <n> --item <run-id>/<index> --file <run-id>-<index>-plan.md'
  }

  It 'worker: opens the story PR, replies on review threads and notes through autopilot post' {
    Assert-Has $p.Worker 'autopilot post --repo <owner/repo> --kind pr-create --item <run-id>/<index> --base <default branch> --head agent/issue-<n>-<story-id> --title "<story title>" --file <run-id>-<index>-pr.md'
    Assert-Has $p.Worker 'autopilot post --repo <owner/repo> --kind review-reply --target <n> --comment-id <comment-id> --file <run-id>-<index>-reply-<comment-id>.md'
    Assert-Has $p.Worker 'autopilot post --repo <owner/repo> --kind pr-comment --target <n> --file <run-id>-<index>-note.md'
    Assert-Has $p.Worker 'autopilot post --repo <owner/repo> --kind issue-comment --target <n> --file <run-id>-<index>-note.md'
    Assert-Has $p.Worker '<!-- autopilot:pr -->'
  }

  It 'every agent that posts can write its body files' {
    foreach ($name in 'implementer', 'implementer-escalation', 'knowledge', 'planner', 'reviewer') {
      (Get-FrontMatter $p.Agents[$name]).tools | Should -Match '\bWrite\b' -Because $name
    }
  }
}

Describe 'Task 12 rulings 3: agents reach GitHub only through autopilot commands' {
  BeforeAll {
    $script:p = New-ApPrompts -Config (New-PromptConfig 'defaults')
    $script:m = New-ApPrompts -Config (New-PromptConfig 'merge')
  }

  It 'worker: pushes with autopilot push, never git push' {
    Assert-Has $p.Worker 'autopilot push --item <run-id>/<index>'
    Assert-HasNot $p.Worker 'git push'
  }
  It 'worker: every git command it is told to run names the worktree with -C' {
    # The run lead starts outside the workspace, so plain `git` would run in the wrong folder.
    # Forbidden-command mentions (git worktree/config/submodule/push/fetch/pull) are the only exceptions.
    foreach ($text in $p.Worker, $m.Worker) {
      $cmds = [regex]::Matches($text, '`(git [^`]*)`') | ForEach-Object { $_.Groups[1].Value }
      $cmds | Should -Not -BeNullOrEmpty
      $bad = @($cmds | Where-Object { $_ -notmatch '^git -C <worktree>( |$)' -and $_ -notmatch '^git (worktree|config|submodule|push|fetch|pull)\b' })
      $bad | Should -BeNullOrEmpty -Because 'every git command must start with git -C <worktree>'
    }
    Assert-Has $p.Worker 'Always pass `-C <worktree>`'
    Assert-Has $p.Planner 'git` command takes `-C <worktree>`'
  }
  It 'worker: update_from_main merges origin/<base> that prepare already fetched' {
    Assert-Has $m.Worker '`autopilot worktree prepare` already fetched `origin/<base branch>`'
    Assert-HasNot $m.Worker 'git fetch'
  }
  It 'reads and labels go through autopilot read and autopilot label' {
    Assert-Has $p.Run 'autopilot read --repo <owner/repo> --kind log-issue'
    Assert-Has $p.Run 'autopilot label --repo <owner/repo> --target <number> --add <label>'
    Assert-Has $p.Planner 'autopilot label --repo <owner/repo> --target <n> --add agent:planned --remove agent:replan --remove agent:needs-info'
    Assert-Has $p.Worker 'autopilot read --repo <owner/repo> --kind pr-review-comments --target <n>'
    Assert-Has $p.Worker 'autopilot read --repo <owner/repo> --kind pr-diff --target <n>'
  }
  It 'the run lead uses only autopilot and the clock' {
    Assert-Has $p.Run 'You use only `autopilot` and the clock'
  }
}
