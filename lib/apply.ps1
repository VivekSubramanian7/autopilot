#Requires -Version 7.4
# `autopilot apply`: validate the config, plan every change, print the plan, ask, execute it in order and save state.
# Planning only reads (GitHub, settings.json, the generated files, the schedule); Invoke-ApChange (change.ps1) writes.

# Execution order. Prompts are not Invoke-ApChange changes: apply writes them itself, at their place in this order.
$script:ApApplyOrder = @('clone', 'bodies', 'label', 'log-issue', 'prompt', 'agent-def', 'claude-deny', 'claude-allow', 'claude-sandbox', 'ruleset', 'schedule')
$script:ApPromptFiles = [ordered]@{ Run = 'run-prompt.md'; Planner = 'planner-prompt.md'; Worker = 'worker-prompt.md'; Mapper = 'mapper-prompt.md' }
$script:ApRunInProgress = 'a run is in progress; re-run `autopilot apply` after it'
$script:ApOwnerOnly = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'

# ---- small seams (tests mock these) ----

function Test-ApStdinInteractive {
  [CmdletBinding()]
  [OutputType([bool])]
  param()
  -not [Console]::IsInputRedirected
}

# Y/n: an empty answer is yes.
function Read-ApConfirm {
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][string]$Prompt)
  $answer = Read-Host -Prompt $Prompt
  [string]$answer -match '^\s*(?:y|yes)?\s*$'
}

# Mode 700. A platform without Unix modes (Windows) keeps its default ACL.
function Set-ApOwnerOnlyMode([string]$Path) {
  try { [IO.File]::SetUnixFileMode($Path, $script:ApOwnerOnly) } catch [PlatformNotSupportedException] { $null }
}

function Test-ApOwnerOnlyMode([string]$Path) {
  try { [IO.File]::GetUnixFileMode($Path) -eq $script:ApOwnerOnly } catch [PlatformNotSupportedException] { $true }
}

# A managed agent definition: front matter first, then the marker as its first line (Task 9 ruling). A marker on line 1 counts too.
function Test-ApManagedAgentText([string]$Text) {
  $lines = @($Text -split '\r?\n')
  ($lines.Count -ge 2 -and $lines[0] -ceq '---' -and $lines[1].Trim() -ceq $ApAgentManagedLine) -or
  ($lines[0].Trim() -ceq $ApAgentManagedLine.TrimStart('#', ' '))
}

function Get-ApplyAgentsDir { Join-Path (Split-Path -Parent (Get-ApPlatformPaths).ClaudeSettingsPath) 'agents' }

function Get-ApplySettingsJson {
  $path = (Get-ApPlatformPaths).ClaudeSettingsPath
  if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) } else { '' }
}

# True while run.lock is held and not stale (pre-flight F39: reloading the LaunchAgent would kill the run).
function Test-ApplyRunInProgress([System.Collections.IDictionary]$Config) {
  $maxAge = (ConvertFrom-ApDuration ([string]$Config['run']['max_duration'])) + [TimeSpan]::FromMinutes(30)
  (Get-ApLockState (Get-ApPaths).Lock $maxAge ([DateTimeOffset]::UtcNow)).State -eq 'held'
}

# `git diff --no-index --color` between the existing file and the new text (in a temporary file).
function Get-ApplyTextDiff([string]$Path, [string]$Text) {
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "new file: $Path" }
  $tmp = Join-Path (Get-ApPaths).Temp "autopilot-apply-$([guid]::NewGuid().ToString('N')).md"
  try {
    [IO.File]::WriteAllText($tmp, $Text, [Text.UTF8Encoding]::new($false))
    $r = Invoke-ApExternal -Name 'git' -Arguments @('diff', '--no-index', '--color', '--', $Path, $tmp) -Environment (Get-ApHardHostEnv) -CleanEnvironment
    if ($r.ExitCode -gt 1) { return "changed: $Path (git diff exited $($r.ExitCode))" }
    $r.StdOut.TrimEnd()
  } finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  }
}

# ---- planning ----

# The ruleset change for one repo: none when a ruleset named like ours exists with the same target and rules. GitHub adds
# default parameters to rules it returns, so only the parameters we send are compared.
function Get-ApplyRulesetChange([string]$Repo, $Findings) {
  $payload = Get-ApRulesetPayload
  try {
    $have = @(Expand-GhPage (Invoke-GhJson -Arguments @('api', '--paginate', '--slurp', "repos/$Repo/rulesets"))) |
      Where-Object { [string]$_.name -ceq $payload.name } | Select-Object -First 1
    if (-not $have) { return @{ Area = 'ruleset'; Action = 'create'; Repo = $Repo; To = $payload } }
    $detail = Invoke-GhJson -Arguments @('api', "repos/$Repo/rulesets/$($have.id)")
  } catch {
    $level = if ($_.Exception.Message -match 'HTTP 40[134]') { 'warning' } else { 'error' }
    $Findings.Add((New-ChangeFinding $level 'enforcement.protect_main_on_github' "${Repo}: cannot read the rulesets: $($_.Exception.Message)"))
    return
  }
  if (-not (Test-ApplyRulesetSame $payload $detail)) { return @{ Area = 'ruleset'; Action = 'update'; Repo = $Repo; To = $payload } }
}

# Same target, enforcement, branch conditions (as sets), no bypass actors, and the same rules.
function Test-ApplyRulesetSame($Payload, $Detail) {
  if ([string]$Detail.target -cne $Payload.target -or [string]$Detail.enforcement -cne $Payload.enforcement) { return $false }
  if (@($Detail.bypass_actors | Where-Object { $null -ne $_ }).Count -ne @($Payload.bypass_actors).Count) { return $false }
  $ref = if ($Detail.conditions) { $Detail.conditions.ref_name } else { $null }
  foreach ($k in 'include', 'exclude') {
    $want = @($Payload.conditions.ref_name[$k] | Sort-Object -Unique -CaseSensitive)
    $have = @($(if ($ref) { $ref.$k }) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique -CaseSensitive)
    if (($want -join "`n") -cne ($have -join "`n")) { return $false }
  }
  $want = @($Payload.rules)
  $have = @($Detail.rules | Where-Object { $null -ne $_ })
  if ($have.Count -ne $want.Count) { return $false }
  foreach ($w in $want) {
    $h = @($have | Where-Object { [string]$_.type -ceq $w.type })
    if ($h.Count -ne 1) { return $false }
    if (-not $w.Contains('parameters')) { continue }
    foreach ($k in $w.parameters.Keys) {
      $hp = $h[0].parameters
      if ($null -eq $hp -or $hp.PSObject.Properties.Name -cnotcontains $k) { return $false }
      if ((ConvertTo-Json -InputObject $hp.$k -Compress -Depth 10) -cne (ConvertTo-Json -InputObject $w.parameters[$k] -Compress -Depth 10)) { return $false }
    }
  }
  $true
}

function Get-ApApplyPlan {
  [CmdletBinding()]
  [OutputType([hashtable])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory)][System.Collections.IDictionary]$State
  )
  $findings = [System.Collections.Generic.List[object]]::new()
  $changes = [System.Collections.Generic.List[object]]::new()
  $diffs = [System.Collections.Generic.List[object]]::new()
  foreach ($f in @(Test-ApPlatformConfig -Config $Config)) { $findings.Add($f) }

  $workspace = [string]$Config['workspace']
  $repos = @(@($Config['repos']) | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { [string]$_['name'] })

  # Clones: <workspace>/<owner>__<repo>, the folder Get-ApWorktreePath assumes (pre-flight F65).
  foreach ($repo in $repos) {
    $path = Join-Path $workspace ($repo -replace '/', '__')
    if (-not (Test-Path -LiteralPath $path)) {
      $changes.Add(@{ Area = 'clone'; Action = 'create'; Repo = $repo; Path = $path; Workspace = $workspace; Url = "https://github.com/$repo.git" })
    } elseif (-not (Test-Path -LiteralPath (Join-Path $path '.git'))) {
      $findings.Add((New-ChangeFinding 'warning' 'workspace' "$path exists but is not a git clone; autopilot will not clone $repo into it."))
    }
  }

  $bodies = Get-ApBodiesDir -Config $Config
  if (-not (Test-Path -LiteralPath $bodies -PathType Container)) { $changes.Add(@{ Area = 'bodies'; Action = 'create'; Path = $bodies }) }
  elseif (-not (Test-ApOwnerOnlyMode $bodies)) { $changes.Add(@{ Area = 'bodies'; Action = 'update'; Path = $bodies }) }

  foreach ($repo in $repos) {
    try { $existing = @(Invoke-GhJson -Arguments @('label', 'list', '--repo', $repo, '--json', 'name,color,description', '--limit', '500')) }
    catch { $findings.Add((New-ChangeFinding 'error' 'github' "${repo}: cannot list the labels: $($_.Exception.Message)")); continue }
    $required = Get-ApRequiredLabels -RepoConfig (Get-ApRepoConfig -Config $Config -Repo $repo)
    foreach ($c in @(Get-ApLabelChanges -Repo $repo -Existing $existing -Required $required)) { $changes.Add($c) }
  }
  foreach ($repo in $repos) {
    $c = Get-ApLogIssueChange -Repo $repo -State $State -PostSummary ([bool]$Config['run']['post_summary'])
    if ($c) { $changes.Add($c) }
  }

  $prompts = New-ApPrompts -Config $Config
  $generated = (Get-ApPaths).Generated
  foreach ($key in $script:ApPromptFiles.Keys) {
    $path = Join-Path $generated $script:ApPromptFiles[$key]
    $text = [string]$prompts[$key]
    if ((Test-Path -LiteralPath $path -PathType Leaf) -and [IO.File]::ReadAllText($path) -ceq $text) { continue }
    $diffs.Add(@{ Name = $script:ApPromptFiles[$key]; Path = $path; Text = $text; Diff = (Get-ApplyTextDiff $path $text) })
  }

  # Agent definitions: the managed marker is the ownership signal (controller ruling). A missing file is created; a marked file is
  # updated, or adopted into state managedAgentFiles (no write) when it already matches; an unmarked file is never touched.
  $agentsDir = Get-ApplyAgentsDir
  $managed = @($State['managedAgentFiles'] | ForEach-Object { [string]$_ })
  $adopt = [System.Collections.Generic.List[string]]::new()
  foreach ($name in $prompts.Agents.Keys) {
    $path = Join-Path $agentsDir "$name.md"
    $text = [string]$prompts.Agents[$name]
    if (-not (Test-Path -LiteralPath $path)) { $changes.Add(@{ Area = 'agent-def'; Action = 'create'; Name = $name; Path = $path; Text = $text }); continue }
    $old = [IO.File]::ReadAllText($path)
    if (-not (Test-ApManagedAgentText $old)) {
      $findings.Add((New-ChangeFinding 'error' "agent:$name" "$path was not written by autopilot; rename your agent ``$name``, then run apply again."))
    } elseif ($old -cne $text) {
      $changes.Add(@{ Area = 'agent-def'; Action = 'update'; Name = $name; Path = $path; Text = $text })
    } elseif ($name -cnotin $managed) {
      $adopt.Add($name)
    }
  }

  # Claude Code settings: deny rules (none wanted when enforcement.claude_deny_rules is off), allow rules, the sandbox block.
  $settings = Get-ApplySettingsJson
  [string[]]$deny = @()   # a statement, not an if-expression: that would unroll an empty list to $null
  if ($Config['enforcement']['claude_deny_rules'] -eq $true) { $deny = Get-ApDenyRules -Config $Config }
  foreach ($c in @(
      (Get-ApDenyRuleChanges -SettingsJson $settings -Managed ([string[]]@($State['managedDenyRules'])) -Desired $deny),
      (Get-ApAllowRuleChanges -SettingsJson $settings -Managed ([string[]]@($State['managedAllowRules'])) -Desired (Get-ApAllowRules -Config $Config)),
      (Get-ApSandboxSettingsChange -SettingsJson $settings -Config $Config))) {
    if ($c) { $changes.Add($c) }
  }

  if ($Config['enforcement']['protect_main_on_github'] -eq $true) {
    foreach ($repo in $repos) { $c = Get-ApplyRulesetChange $repo $findings; if ($c) { $changes.Add($c) } }
  }

  $sched = Get-ApScheduleChange -Config $Config   # platform adapter
  if ($sched) {
    if (Test-ApplyRunInProgress $Config) { $findings.Add((New-ChangeFinding 'warning' 'schedule' "The schedule is not changed: $script:ApRunInProgress.")) }
    else { $changes.Add($sched) }
  }
  @{ Findings = $findings.ToArray(); Changes = $changes.ToArray(); PromptDiffs = $diffs.ToArray(); AdoptAgents = $adopt.ToArray() }
}

# ---- printing ----

function Write-ApplyFinding($Finding) {
  $text = "$($Finding.Path): $($Finding.Message)"
  if ($Finding.Level -eq 'error') { Write-Error -Message (Protect-ApText "autopilot apply: $text") -ErrorAction Continue }
  else { Write-Host (Protect-ApText "warning: $text") }
}

function Format-ApplyChange($C) {
  switch ($C.Area) {
    'clone' { "clone      $($C.Repo) into $($C.Path)" }
    'bodies' { "folder     $(if ($C.Action -eq 'create') { 'create' } else { 'set mode 700 on' }) $($C.Path)$(if ($C.Action -eq 'create') { ' (mode 700)' })" }
    'label' {
      if ($C.Action -eq 'create') { "label      $($C.Repo): create '$($C.Name)'" }
      else { "label      $($C.Repo): update '$($C.From.Name)' to '$($C.Name)' (colour $($C.To.Color), description '$($C.To.Description)')" }
    }
    'log-issue' { "log issue  $($C.Repo): create and pin 'autopilot log'" }
    'agent-def' { "agent      $($C.Action) $($C.Path)" }
    { $_ -in 'claude-deny', 'claude-allow' } {
      $kind = if ($C.Area -eq 'claude-deny') { 'deny' } else { 'allow' }
      "$kind rules $($C.Path): add $(@($C.Add).Count), remove $(@($C.Remove).Count)"
      foreach ($r in @($C.Add)) { "  + $r" }
      foreach ($r in @($C.Remove)) { "  - $r" }
    }
    'claude-sandbox' { "sandbox    update the agent-shell sandbox in $($C.Path)" }
    'ruleset' { "ruleset    $($C.Repo): $($C.Action) '$($C.To.name)'" }
    'schedule' {
      "schedule   $($C.Action) $($C.Id) ($($C.PlistPath))"
      if ($C.Diff) { $C.Diff -split "`n" | ForEach-Object { "  $_" } }
    }
    default { "$($C.Area) $($C.Action)" }
  }
}

function Write-ApplyPlan($Plan) {
  Write-Host 'autopilot apply will make these changes:'
  foreach ($c in $Plan.Changes) { foreach ($line in @(Format-ApplyChange $c)) { Write-Host (Protect-ApText $line) } }
  foreach ($d in $Plan.PromptDiffs) {
    Write-Host "prompt     $($d.Path)"
    Write-Host (Protect-ApText $d.Diff)
  }
}

# ---- executing ----

# Apply's own state updates, kept apart from the state it read: a run may write the state meanwhile (`autopilot state audited`,
# later paused and failure counters), so only these keys are merged into a fresh read just before saving.
function New-ApplyStateDelta { @{ LogIssues = @{}; AgentFiles = [System.Collections.Generic.List[string]]::new(); Set = @{} } }

function Merge-ApplyStateDelta([System.Collections.IDictionary]$State, $Delta) {
  if ($Delta.LogIssues.Count) {
    if ($State['logIssues'] -isnot [System.Collections.IDictionary]) { $State['logIssues'] = @{} }
    foreach ($k in $Delta.LogIssues.Keys) { $State['logIssues'][$k] = $Delta.LogIssues[$k] }
  }
  if ($Delta.AgentFiles.Count) {
    $State['managedAgentFiles'] = [string[]]@(@($State['managedAgentFiles']) + @($Delta.AgentFiles) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
  }
  foreach ($k in $Delta.Set.Keys) { $State[$k] = $Delta.Set[$k] }
}

function Test-ApplyStateDeltaEmpty($Delta) { -not ($Delta.LogIssues.Count -or $Delta.AgentFiles.Count -or $Delta.Set.Count) }

# Re-reads the state and saves it with the delta merged in, under the state lock (Update-ApState). Returns $false (after printing why) when that fails.
function Save-ApplyStateDelta($Delta) {
  try {
    [void](Update-ApState -Mutate { param($State) Merge-ApplyStateDelta $State $Delta })
    $true
  } catch {
    Write-Error -Message (Protect-ApText "autopilot apply: saving the state failed: $($_.Exception.Message)") -ErrorAction Continue
    $false
  }
}

# Runs the steps in $ApApplyOrder, records each Result in the delta, prints each finding. A failing step does not stop the others.
# Returns $true when no step reported an error.
function Invoke-ApplyPlan($Plan, [System.Collections.IDictionary]$Config, $Delta) {
  $steps = @(@($Plan.Changes) + @($Plan.PromptDiffs | ForEach-Object { @{ Area = 'prompt'; Diff = $_ } }))
  $sorted = @($steps | Sort-Object -Stable { [array]::IndexOf($script:ApApplyOrder, [string]$_.Area) })
  $ok = $true
  foreach ($step in $sorted) {
    $out = switch ($step.Area) {
      'prompt' {
        try { Write-ApFileAtomic -Path $step.Diff.Path -Text $step.Diff.Text; @{ Result = $null; Finding = $null } }
        catch { @{ Result = $null; Finding = (New-ChangeFinding 'error' 'generated' "writing $($step.Diff.Path) failed: $($_.Exception.Message)") } }
      }
      'schedule' {
        # Checked again here: a run may have started while the owner read the plan.
        if (Test-ApplyRunInProgress $Config) { @{ Result = $null; Finding = (New-ChangeFinding 'warning' 'schedule' "The schedule is not changed: $script:ApRunInProgress.") } }
        else { Invoke-ApChange -Change $step }
      }
      default {
        try { Invoke-ApChange -Change $step }
        catch { @{ Result = $null; Finding = (New-ChangeFinding 'error' $step.Area $_.Exception.Message) } }
      }
    }
    if ($out.Finding) {
      Write-ApplyFinding $out.Finding
      if ($out.Finding.Level -eq 'error') { $ok = $false }
    }
    if ($null -eq $out.Result) { continue }
    switch ($step.Area) {
      'log-issue' { $Delta.LogIssues[[string]$step.Repo] = $out.Result }
      'agent-def' { $Delta.AgentFiles.Add([string]$out.Result) }
      'claude-deny' { $Delta.Set['managedDenyRules'] = [string[]]@($out.Result) }
      'claude-allow' { $Delta.Set['managedAllowRules'] = [string[]]@($out.Result) }
      'schedule' { $Delta.Set['schedule'] = $out.Result }
    }
  }
  $ok
}

# Exit codes: 0 applied (or nothing to change, warnings only), 1 invalid config, plan errors, declined or no terminal without
# -Yes, 2 some change failed (the rest ran; state holds what succeeded).
function Invoke-ApApply {
  [CmdletBinding()]
  [OutputType([int])]
  param([switch]$Yes)
  try {
    $config = Read-ApConfig -Path (Get-ApPaths).Config
    foreach ($check in { Test-ApConfig -Config $config }, { Test-ApConfigOnline -Config $config }) {
      $found = @(& $check)
      foreach ($f in $found) { Write-ApplyFinding $f }
      if (@($found | Where-Object { $_.Level -eq 'error' }).Count) { return 1 }
    }
    $state = Read-ApState
    $plan = Get-ApApplyPlan -Config $config -State $state
  } catch {
    Write-Error -Message (Protect-ApText "autopilot apply: $($_.Exception.Message)") -ErrorAction Continue
    return 1
  }
  foreach ($f in $plan.Findings) { Write-ApplyFinding $f }
  if (@($plan.Findings | Where-Object { $_.Level -eq 'error' }).Count) {
    Write-Error -Message 'autopilot apply: nothing was changed; fix the errors above, then run apply again.' -ErrorAction Continue
    return 1
  }
  $delta = New-ApplyStateDelta
  foreach ($name in @($plan.AdoptAgents)) { $delta.AgentFiles.Add($name) }   # marked files that already match: state only
  if (-not @($plan.Changes).Count -and -not @($plan.PromptDiffs).Count) {
    if (-not (Test-ApplyStateDeltaEmpty $delta) -and -not (Save-ApplyStateDelta $delta)) { return 2 }
    Write-Host 'Nothing to change.'
    return 0
  }
  Write-ApplyPlan $plan
  if (-not $Yes) {
    if (-not (Test-ApStdinInteractive)) {
      Write-Error -Message 'autopilot apply: no terminal to ask on; re-run with --yes to apply these changes.' -ErrorAction Continue
      return 1
    }
    if (-not (Read-ApConfirm -Prompt 'Apply these changes? [Y/n]')) {
      Write-Host 'Nothing was changed.'
      return 1
    }
  }
  $ok = $false
  try { $ok = Invoke-ApplyPlan $plan $config $delta }
  finally { if (-not (Save-ApplyStateDelta $delta)) { $ok = $false } }
  if (-not $ok) { return 2 }
  Write-Host 'Applied.'
  0
}
