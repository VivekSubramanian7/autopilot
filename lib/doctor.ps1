#Requires -Version 7.4
# `autopilot doctor` (Task 18): a read-only health check. Every check becomes a row @{ Check; Ok; Level; Hint }; a not-OK row is
# an error unless it is a warning. Doctor never changes anything: no Do of a setup step, no Invoke-ApChange,
# Invoke-ApScheduleChange, Invoke-ApApply or Update-ApState. The only write is the toolkit probe, which is removed at once.
# Each probe runs in its own try/catch (Invoke-ApDoctorProbe), so one failing probe gives one not-OK row, never a crash.

# Setup steps whose Check is always false: apply is covered by the apply-plan row, and the test offer has nothing to check.
$script:ApDoctorSkipSteps = @('apply', 'test-offer')
# runs.log outcomes that mean scheduled runs cannot start (lib/run.ps1, Add-ApRunsLogLine).
$script:ApDoctorRunsLogProblems = @{
  'skipped:no-auth'       = @{ Check = 'Claude sign-in missing for scheduled runs'; Hint = 'Run `autopilot setup` (step 5).' }
  'skipped:no-run-prompt' = @{ Check = 'The last scheduled run found no run prompt'; Hint = 'Run `autopilot apply`.' }
  'skipped:setup-error'   = @{ Check = 'The last scheduled run could not read the config or state'; Hint = 'Fix the config or state rows above, then run `autopilot doctor` again.' }
}

function New-ApDoctorRow {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param(
    [Parameter(Mandatory, Position = 0)][string]$Check,
    [Parameter(Mandatory, Position = 1)][bool]$Ok,
    [Parameter(Position = 2)][AllowEmptyString()][string]$Hint = '',
    [ValidateSet('error', 'warning')][string]$Level = 'error',
    [switch]$Info   # keep the hint on an OK row: it is information (image: none, no run yet)
  )
  @{ Check = $Check; Ok = $Ok; Level = $Level; Hint = $(if ($Ok -and -not $Info) { '' } else { $Hint }) }
}

# Runs one probe. Its rows pass through; an exception becomes one not-OK row whose hint is the redacted message. Host output
# of the probe (a step's Check may print) is dropped.
function Invoke-ApDoctorProbe {
  [CmdletBinding()]
  param([Parameter(Mandatory, Position = 0)][string]$Check, [Parameter(Mandatory, Position = 1)][scriptblock]$Probe)
  try { @(& $Probe 6>$null) | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.Contains('Check') } }
  catch { New-ApDoctorRow $Check $false (Protect-ApText "The check itself failed: $($_.Exception.Message)") }
}

function Get-DocFindingText($Findings) {
  (@($Findings) | ForEach-Object { "$($_.Path): $($_.Message)" }) -join '; '
}

# Creates <Dir>/.doctor-probe and removes it again. 'writable' when the create worked, 'read-only' when access is denied,
# 'leftover' when a .doctor-probe is already there (never deleted: doctor did not create it).
function Test-DocWritable([string]$Dir) {
  $probe = Join-Path $Dir '.doctor-probe'
  $created = $false
  try {
    $fs = [IO.File]::Open($probe, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    $created = $true
    $fs.Dispose()
    'writable'
  } catch [UnauthorizedAccessException] {
    'read-only'
  } catch [IO.IOException] {
    if (Test-Path -LiteralPath $probe) { 'leftover' } else { throw }
  } finally {
    if ($created) { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
  }
}

# The open issues and PRs carrying a label: @{ Kind; Number; UpdatedAt }.
function Get-DocLabelled([string]$Repo, [string]$Label) {
  foreach ($kind in 'issue', 'pr') {
    $list = Invoke-GhJson -Arguments @($kind, 'list', '--repo', $Repo, '--label', $Label, '--state', 'open', '--limit', '200', '--json', 'number,updatedAt')
    foreach ($i in @($list | Where-Object { $null -ne $_ })) { @{ Kind = $kind; Number = [int]$i.number; UpdatedAt = [string]$i.updatedAt } }
  }
}

function Format-DocRefs([string]$Repo, $Items) {
  (@($Items) | ForEach-Object { "https://github.com/$Repo/$(if ($_.Kind -eq 'pr') { 'pull' } else { 'issues' })/$($_.Number)" }) -join ' '
}

# Worktrees of the main clone whose PR is merged or closed (and not open again), as Remove-ApWorktrees decides "finished".
function Get-DocFinishedWorktrees($Snapshot, [string]$Clone) {
  if (-not (Test-Path -LiteralPath $Clone -PathType Container)) { return }
  $open = @(@($Snapshot['PullRequests']) | Where-Object { $_ })
  $done = @(@(@($Snapshot['StoryPrs']) | Where-Object { $_ -and $_['State'] -in 'merged', 'closed' }) + @(@($Snapshot['MergedSince']) | Where-Object { $_ }))
  foreach ($wt in @(Get-WtWorktrees $Clone)) {
    $isOpen = $wt.Branch -and @($open | Where-Object { -not $_['IsCrossRepository'] -and $_['HeadRef'] -ceq $wt.Branch }).Count
    if ($isOpen) { continue }
    $byBranch = $wt.Branch -and @($done | Where-Object { -not $_['IsCrossRepository'] -and $_['HeadRef'] -ceq $wt.Branch }).Count
    $byFolder = $wt.Folder -cmatch '^(?:fork-)?pr-(\d+)$' -and @($done | Where-Object { [int]$_['Number'] -eq [int]$Matches[1] }).Count
    if ($byBranch -or $byFolder) { $wt.Path }
  }
}

# Issues whose plan is invalid and already failed twice (a plan=invalid note since the newest plan), as the queue decides.
function Get-DocStoppedPlans($Snapshot, $RepoConfig) {
  $registry = Read-ApRegistry -Text $Snapshot['RegistryText']
  foreach ($issue in @($Snapshot['Issues'])) {
    $plan = Get-ApPlanFromComments -Comments @($issue.Comments)
    if (-not $plan.Found) { continue }
    $found = Test-ApPlan -Plan $plan -Registry $registry -RepoFiles ([string[]]@($Snapshot['RepoFiles'])) -MaxStories ([int]$RepoConfig['planning']['max_stories'])
    if (@($plan.Errors).Count + @($found).Count -eq 0) { continue }
    $planAt = ConvertTo-ApTime $plan.CreatedAt
    $flagged = @(@($issue.Comments) | Where-Object { $_.IsAgentNote -and $_.NoteAttrs['plan'] -ceq 'invalid' -and (ConvertTo-ApTime $_.CreatedAt) -ge $planAt }).Count
    if ($flagged) { [int]$issue.Number }
  }
}

# The registry rows of one repo, from its snapshot (the default branch on GitHub).
function Get-DocRegistryRows([string]$Repo, $Snapshot, $RepoConfig) {
  $text = $Snapshot['RegistryText']
  if ($null -eq $text) {
    New-ApDoctorRow "${Repo}: knowledge map ($($RepoConfig['knowledge']['registry'])) exists" $false "Run ``autopilot map $Repo``."
    return
  }
  $registry = Read-ApRegistry -Text $text
  New-ApDoctorRow "${Repo}: the knowledge map reads without errors" (@($registry.Errors).Count -eq 0) (Get-DocFindingText $registry.Errors)
  $files = [string[]]@($Snapshot['RepoFiles'])
  $missing = [System.Collections.Generic.List[string]]::new()
  foreach ($id in @($registry.Features.Keys | Sort-Object)) {
    $f = $registry.Features[$id]
    foreach ($p in @($f.Paths)) {
      if (-not @($files | Where-Object { Test-ApPathOverlap $p $_ }).Count) { $missing.Add("$id path $p") }
    }
    $card = if ($f.Card) { [string]$f.Card } else { "$($RepoConfig['knowledge']['cards_dir'])/$id.md" }
    if ($files -cnotcontains $card) { $missing.Add("$id card $card") }
  }
  $hint = if ($missing.Count) { "Missing: $($missing -join ', '). Run ``autopilot map $Repo``." } else { '' }
  New-ApDoctorRow "${Repo}: every knowledge map path and card exists" ($missing.Count -eq 0) $hint
}

# Everything doctor finds: @{ Rows; Models; InFlight; Waiting }.
function Get-ApDoctorReport {
  [CmdletBinding()]
  param([DateTimeOffset]$Now = [DateTimeOffset]::UtcNow, [switch]$Quick)
  $rows = [System.Collections.Generic.List[object]]::new()
  $add = { param($r) foreach ($x in @($r)) { if ($x) { $rows.Add($x) } } }
  $report = @{ Rows = $rows; Models = [ordered]@{}; InFlight = @(); Waiting = @() }
  $paths = Get-ApPaths

  # ---- setup steps (Check only, never Do) ----
  & $add (Invoke-ApDoctorProbe 'Setup steps' {
      foreach ($step in @(Get-ApSetupSteps)) {
        if ([string]$step.Id -in $script:ApDoctorSkipSteps) { continue }
        Invoke-ApDoctorProbe "Setup step $($step.Number): $($step.Title)" {
          New-ApDoctorRow "Setup step $($step.Number): $($step.Title)" ([bool](& $step.Check)) "Run ``autopilot setup`` (step $($step.Number))."
        }
      }
    })

  # ---- state ----
  # Probes hand values back through $ctx (they run in a child scope, so plain assignments would stay there).
  $ctx = @{ State = $null; Config = $null; Snap = $null; Defaults = $null; Repo = $null }
  & $add (Invoke-ApDoctorProbe 'The run state can be read' { $ctx.State = Read-ApState; New-ApDoctorRow 'The run state can be read' $true })
  $state = if ($null -ne $ctx.State) { $ctx.State } else { Get-ApDefaultState }
  foreach ($id in @($state['skippedSteps'] | Where-Object { $_ })) {
    & $add (New-ApDoctorRow "Setup step '$id' was skipped" $false 'Run `autopilot setup` to finish it.')
  }
  $useCurrent = [bool]$state['useCurrentAccount']
  if ($useCurrent) {
    & $add (New-ApDoctorRow 'The agent runs in your own account (useCurrentAccount)' $false 'It can reach everything you can. A separate agent user is safer: see the install guide.' -Level warning)
  } else {
    & $add (Invoke-ApDoctorProbe 'The agent user' {
        $name = if ($state['agentUser']) { [string]$state['agentUser'] } else { 'agent' }
        $u = Test-ApAgentUser -Name $name
        New-ApDoctorRow "The agent user '$name' exists" ([bool]$u.Exists) "Create the user '$name' (see the install guide), or run ``autopilot state set useCurrentAccount true``."
        New-ApDoctorRow "The agent user '$name' is not an admin" (-not $u.IsAdmin) "Remove '$name' from the admin group."
        New-ApDoctorRow "Doctor runs as the agent user '$name'" ([bool]$u.IsCurrent) "Log in as '$name' and run ``autopilot doctor`` there."
      })
  }
  & $add (New-ApDoctorRow 'Scheduled runs are not paused' (-not $state['paused']) $(if ($state['paused']) {
        $log = if ($state['lastRun'] -is [System.Collections.IDictionary]) { [string]$state['lastRun']['log'] } else { '' }
        "Check the last run log$(if ($log) { " ($log)" }), then run ``autopilot resume``."
      }))

  # ---- the last run ----
  & $add (Invoke-ApDoctorProbe 'The last run' {
      $runsLog = Join-Path $paths.Logs 'runs.log'
      if (Test-Path -LiteralPath $runsLog -PathType Leaf) {
        $line = [string](Get-Content -LiteralPath $runsLog -Tail 1)
        $outcome = if ($line -match '^\S+\s+(\S+)') { $Matches[1] } else { '' }
        $problem = $script:ApDoctorRunsLogProblems[$outcome]
        if ($problem) { New-ApDoctorRow $problem.Check $false $problem.Hint }
        else { New-ApDoctorRow 'The last scheduled run started' $true $(if ($outcome) { "runs.log: $outcome" }) -Info }
      }
    })

  # ---- config-independent: platform defaults, Docker, the toolkit ----
  # The spike-pending items (DenyRulesHonoured, ModelPinning) are warnings: the safeguards still exist, only weaker.
  $ctx.Defaults = @{}
  & $add (Invoke-ApDoctorProbe 'The platform defaults can be read' { $ctx.Defaults = Get-ApPlatformDefaults })
  $defaults = $ctx.Defaults
  & $add (New-ApDoctorRow 'Deny rules are honoured by headless Claude' ([bool]$defaults.DenyRulesHonoured) 'Enforcement is prompt-only on this computer.' -Level warning)
  & $add (New-ApDoctorRow 'Model pinning works for agents' ([bool]$defaults.ModelPinning) "All agents run on the run lead's model." -Level warning)
  # I4: under the setup-token fallback, CLAUDE_CODE_OAUTH_TOKEN is in Claude's environment, so its shell children may see it.   # spike: M1
  & $add (New-ApDoctorRow 'The Claude token is kept out of the agent''s shell' (-not $defaults.UseSetupToken) "The setup-token fallback is in use: the Claude token is visible to the agent's shell; prefer the Keychain login." -Level warning)

  # ---- Docker and the toolkit ----
  & $add (Invoke-ApDoctorProbe 'The Docker host runs' {
      $d = Test-ApDockerHost
      New-ApDoctorRow 'The Docker host runs' ([bool]$d.Ok) $(if (-not $d.Ok) { "$($d.Detail) Run ``autopilot setup`` (step 6)." })
    })
  & $add (Invoke-ApDoctorProbe 'The agent cannot change the toolkit' {
      $dir = [string]$paths.Toolkit
      if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return (New-ApDoctorRow 'The toolkit folder exists' $false "No $dir. Run install.sh again.") }
      $probe = Test-DocWritable $dir
      $hint = switch ($probe) {
        'writable' { "$dir is writable: the agent could change its own sandbox wrapper. Run install.sh again as an admin." }
        'leftover' { "Remove $(Join-Path $dir '.doctor-probe'); it shows the folder was writable. Then run install.sh again as an admin." }
      }
      New-ApDoctorRow 'The agent cannot change the toolkit' ($probe -eq 'read-only') $hint
    })

  # ---- config ----
  & $add (Invoke-ApDoctorProbe 'The config can be read' {
      if (-not (Test-Path -LiteralPath $paths.Config -PathType Leaf)) {
        return (New-ApDoctorRow 'The config exists' $false "No $($paths.Config). Run ``autopilot setup`` (step 8).")
      }
      $ctx.Config = Read-ApConfig -Path $paths.Config
      New-ApDoctorRow 'The config can be read' $true
    })
  $config = $ctx.Config
  if ($null -ne $config) {
    & $add (Invoke-ApDoctorProbe 'The models table' {
        if ($config['models'] -isnot [System.Collections.IDictionary]) { return (New-ApDoctorRow 'The config has a models section' $false 'Add a models: section, or remove the broken one.') }
        foreach ($k in @($config['models'].Keys)) { $report.Models[[string]$k] = [string]$config['models'][$k] }
      })

    & $add (Invoke-ApDoctorProbe 'The config is valid' {
        $bad = @(Test-ApConfig -Config $config | Where-Object { $_.Level -eq 'error' })
        New-ApDoctorRow 'The config is valid' ($bad.Count -eq 0) (Get-DocFindingText $bad)
      })
    & $add (Invoke-ApDoctorProbe 'The config matches GitHub' {
        $found = @(Test-ApConfigOnline -Config $config)
        $bad = @($found | Where-Object { $_.Level -eq 'error' })
        New-ApDoctorRow 'The config matches GitHub' ($bad.Count -eq 0) (Get-DocFindingText $bad)
        # Warnings stay warnings: a public repo with allow_public: true, a reviewer GitHub does not know (pre-flight F45).
        foreach ($w in @($found | Where-Object { $_.Level -eq 'warning' })) { New-ApDoctorRow "$($w.Path): $($w.Message)" $false '' -Level warning }
      })
    & $add (Invoke-ApDoctorProbe 'The config suits this computer' {
        $bad = @(Test-ApPlatformConfig -Config $config | Where-Object { $_.Level -eq 'error' })
        New-ApDoctorRow 'The config suits this computer' ($bad.Count -eq 0) (Get-DocFindingText $bad)
      })

    # ---- apply, schedule, prompts ----
    & $add (Invoke-ApDoctorProbe 'Everything is applied' {
        $plan = Get-ApApplyPlan -Config $config -State $state
        $errors = @($plan.Findings | Where-Object { $_.Level -eq 'error' })
        $pending = @($plan.Changes).Count + @($plan.PromptDiffs).Count
        $hint = @(
          if ($pending) { "$pending change(s) waiting. Run ``autopilot apply``." }
          if ($errors.Count) { Get-DocFindingText $errors }
        ) -join ' '
        New-ApDoctorRow 'Everything is applied' ($pending -eq 0 -and $errors.Count -eq 0) $hint
      })
    & $add (Invoke-ApDoctorProbe 'The schedule' {
        $s = Get-ApSchedulerStatus -State $state
        New-ApDoctorRow 'The schedule is registered and loaded' ([bool]($s.Registered -and $s.Loaded)) 'Run `autopilot apply`.'
        New-ApDoctorRow 'The schedule matches the config' ($null -eq (Get-ApScheduleChange -Config $config)) 'Run `autopilot apply`.'
        $code = if ($state['lastRun'] -is [System.Collections.IDictionary] -and $null -ne $state['lastRun']['exitCode']) { [int]$state['lastRun']['exitCode'] }
                else { $s.LastExitStatus }
        $log = if ($state['lastRun'] -is [System.Collections.IDictionary]) { [string]$state['lastRun']['log'] } else { '' }
        if ($null -eq $code) { New-ApDoctorRow 'The last run succeeded' $true 'No run yet.' -Info }
        else { New-ApDoctorRow 'The last run succeeded' ([int]$code -eq 0) $(if ([int]$code -ne 0) { "It exited $code.$(if ($log) { " See $log." })" }) }
      })
    & $add (Invoke-ApDoctorProbe 'The run prompt exists' {
        New-ApDoctorRow 'The run prompt exists' (Test-Path -LiteralPath (Join-Path $paths.Generated 'run-prompt.md') -PathType Leaf) 'Run `autopilot apply`.'
      })

    # ---- enforcement and agents ----
    & $add (Invoke-ApDoctorProbe 'The agent definitions are current' {
        $agents = (New-ApPrompts -Config $config).Agents
        $dir = Get-ApplyAgentsDir
        $stale = @($agents.Keys | Where-Object {
            $p = Join-Path $dir "$_.md"
            -not (Test-Path -LiteralPath $p -PathType Leaf) -or [IO.File]::ReadAllText($p) -cne [string]$agents[$_]
          })
        New-ApDoctorRow 'The agent definitions are current' ($stale.Count -eq 0) $(if ($stale.Count) { "Out of date: $($stale -join ', '). Run ``autopilot apply``." })
      })
    & $add (Invoke-ApDoctorProbe 'The agent shell sandbox' {
        $block = Get-ApAgentShellSandboxSettings -Config $config
        if ($null -eq $block) { return }
        $tool = [string]$defaults.AgentShellTool
        New-ApDoctorRow "The agent shell sandbox tool exists ($tool)" ([bool]($tool -and (Test-Path -LiteralPath $tool -PathType Leaf))) 'Reinstall the system tool, or set sandbox.agent_shell: false.'
        New-ApDoctorRow "Claude Code's sandbox settings are current" ($null -eq (Get-ApSandboxSettingsChange -SettingsJson (Get-ApplySettingsJson) -Config $config)) 'Run `autopilot apply`.'
      })

    # ---- per repo ----
    $snapshots = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($repoEntry in @(@($config['repos']) | Where-Object { $_ -is [System.Collections.IDictionary] })) {
      $repo = [string]$repoEntry['name']
      $ctx.Repo = $null
      & $add (Invoke-ApDoctorProbe "${repo}: the config can be used" {
          $ctx.Repo = @{
            Rc = (Get-ApRepoConfig -Config $config -Repo $repo)
            Stale = (ConvertFrom-ApDuration ([string]$config['stale_after']))
            Clone = (Join-Path ([string]$config['workspace']) ($repo -replace '/', '__'))
          }
        })
      if ($null -eq $ctx.Repo) { continue }
      $rc = $ctx.Repo.Rc; $stale = $ctx.Repo.Stale; $clone = $ctx.Repo.Clone
      # -Quick (Ask Claude) leaves out the slow probes: the gh label lists and the sandbox build.
      if (-not $Quick) {
      & $add (Invoke-ApDoctorProbe "${repo}: agent labels" {
          $failed = @(Get-DocLabelled $repo 'agent:failed')
          New-ApDoctorRow "${repo}: no agent:failed issues or PRs ($($failed.Count))" ($failed.Count -eq 0) $(if ($failed.Count) { "Read the failure notes, fix or reply, then remove the label: $(Format-DocRefs $repo $failed)" })
          $old = @(Get-DocLabelled $repo 'agent:working' | Where-Object { (ConvertTo-ApTime $_.UpdatedAt) -lt $Now - $stale })
          New-ApDoctorRow "${repo}: no stale agent:working issues or PRs ($($old.Count))" ($old.Count -eq 0) $(if ($old.Count) { "Older than stale_after ($($config['stale_after'])); check them and remove the label: $(Format-DocRefs $repo $old)" })
        })
      & $add (Invoke-ApDoctorProbe "${repo}: the sandbox builds" {
          if (-not (Test-Path -LiteralPath $clone -PathType Container)) { return (New-ApDoctorRow "${repo}: the main clone exists" $false "No $clone. Run ``autopilot apply``.") }
          try {
            $image = Invoke-ApSandboxBuild -Repo $repo -WorktreePath $clone
            New-ApDoctorRow "${repo}: the sandbox builds" $true "image: $image" -Info
          } catch {
            if ($_.FullyQualifiedErrorId -ne 'ApNoSandbox') { throw }
            New-ApDoctorRow "${repo}: the sandbox builds" $true (Protect-ApText "image: none ($($_.Exception.Message)); tests rely on CI.") -Info
          }
        })
      }
      $ctx.Snap = $null
      & $add (Invoke-ApDoctorProbe "${repo}: GitHub can be read" {
          $ctx.Snap = Get-ApRepoSnapshot -Repo $repo -RepoConfig $rc -Now $Now -Since ($Now - [timespan]::FromDays(7))
          New-ApDoctorRow "${repo}: GitHub can be read" $true
        })
      $snap = $ctx.Snap
      if ($null -eq $snap) { continue }
      $snapshots.Add($snap)
      & $add (Invoke-ApDoctorProbe "${repo}: knowledge map" { Get-DocRegistryRows $repo $snap $rc })
      & $add (Invoke-ApDoctorProbe "${repo}: finished worktrees are removed" {
          $left = @(Get-DocFinishedWorktrees $snap $clone)
          New-ApDoctorRow "${repo}: finished worktrees are removed" ($left.Count -eq 0) $(if ($left.Count) { "Left over: $($left -join ', '). Run ``autopilot sweep``." })
        })
      & $add (Invoke-ApDoctorProbe "${repo}: no issue stopped after two invalid plans" {
          $stopped = @(Get-DocStoppedPlans $snap $rc)
          New-ApDoctorRow "${repo}: no issue stopped after two invalid plans" ($stopped.Count -eq 0) $(if ($stopped.Count) {
              "Fix the issue text or the knowledge map, then comment on: $((@($stopped) | ForEach-Object { "https://github.com/$repo/issues/$_" }) -join ' ')"
            })
        })
    }

    # ---- lanes ----
    if ($snapshots.Count) {
      & $add (Invoke-ApDoctorProbe 'Lanes' {
          $flight = @(foreach ($s in $snapshots) {
              Get-ApInFlight -Snapshot $s -BranchPrefix ([string](Get-ApRepoConfig -Config $config -Repo $s.Repo)['jobs']['issues_to_prs']['branch_prefix'])
            })
          $sel = Select-ApRunnableStories -Config $config -Snapshots ([hashtable[]]$snapshots.ToArray()) -Now $Now
          $report.InFlight = $flight
          $report.Waiting = @($sel.Waiting)
          $twice = @($sel.Waiting | Where-Object { $_.Reason -eq 'failed-twice' })
          New-ApDoctorRow 'No story stopped after two failures' ($twice.Count -eq 0) $(if ($twice.Count) {
              "Read the failure notes, then comment on the issue: $((@($twice) | ForEach-Object { "https://github.com/$($_.Repo)/issues/$($_.Issue) (story $($_.StoryId))" }) -join ' ')"
            })
        })
    }
  }

  # ---- the platform's own rows (they run without a config too) ----
  & $add (Invoke-ApDoctorProbe 'Platform checks' {
      Get-ApPlatformDoctorRows -Config $(if ($null -ne $config) { $config } else { @{} }) -State $state
    })
  $report
}

function Get-ApDoctorRows {
  [CmdletBinding()]
  param([DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  @((Get-ApDoctorReport -Now $Now).Rows)
}

# The report as plain lines: one ✓/✗/! line per row with its hint indented below, then the Models and Lanes tables.
function Format-DocReport($Report) {
  foreach ($r in $Report.Rows) {
    $mark = if ($r.Ok) { '✓' } elseif ($r.Level -eq 'warning') { '!' } else { '✗' }
    Protect-ApText "$mark $($r.Check)"
    if ($r.Hint) { Protect-ApText "    $($r.Hint)" }
  }
  if ($Report.Models.Count) {
    ''
    'Models:'
    foreach ($k in $Report.Models.Keys) { '  {0,-24}{1}' -f $k, $Report.Models[$k] }
  }
  ''
  'Lanes:'
  if (-not @($Report.InFlight).Count -and -not @($Report.Waiting).Count) { '  (none)' }
  foreach ($f in @($Report.InFlight)) {
    $id = if ($f.Issue) { "#$($f.Issue)/$($f.StoryId)" } else { 'PR' }
    Protect-ApText "  in flight  $($f.Repo) $id ($($f.Why)) touches $(@($f.Touch) -join ', ')"
  }
  foreach ($w in @($Report.Waiting)) {
    $by = if (@($w.BlockedBy).Count) { ", blocked by $(@($w.BlockedBy) -join ', ')" } else { '' }
    Protect-ApText "  waiting    $($w.Repo) #$($w.Issue)/$($w.StoryId) ($($w.Reason)$by)"
  }
}

# The doctor output as plain text (for Ask Claude's help context).
function Get-ApDoctorText {
  [CmdletBinding()]
  [OutputType([string])]
  param([DateTimeOffset]$Now = [DateTimeOffset]::UtcNow, [switch]$Quick)
  (@(Format-DocReport (Get-ApDoctorReport -Now $Now -Quick:$Quick)) -join "`n")
}

# Exit code: 0 when no error row is not OK (warnings do not count), else 1.
function Invoke-ApDoctor {
  [CmdletBinding()]
  [OutputType([int])]
  param([DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  try { $report = Get-ApDoctorReport -Now $Now }
  catch {
    Write-Error -Message (Protect-ApText "autopilot doctor: $($_.Exception.Message)") -ErrorAction Continue
    return 1
  }
  foreach ($line in @(Format-DocReport $report)) { Write-Host $line }
  $bad = @($report.Rows | Where-Object { -not $_.Ok -and $_.Level -ne 'warning' })
  if ($bad.Count) { Write-Host "`n$($bad.Count) problem(s) found."; return 1 }
  Write-Host "`nNo problems found."
  0
}
