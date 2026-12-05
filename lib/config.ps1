#Requires -Version 7.4
# Config: defaults, loading, the per-repo view, and offline and online (gh) validation.

# Raise only after spike item M3 confirms parallel sub-agents (pre-flight F5, F7).
$ApMaxParallelLanes = 1   # spike: M3

$script:ApConfigSections = @{
  schedule    = @('timezone', 'every', 'between', 'days', 'at', 'pause')
  pr_scope    = @('base_branches', 'label', 'skip_drafts', 'skip_authors')
  planning    = @('require_approval', 'max_stories', 'allowed_extra_paths')
  knowledge   = @('registry', 'cards_dir', 'audit_every')
  models      = @('run_lead', 'planner', 'implementer', 'implementer_escalation', 'reviewer', 'explorer', 'knowledge', 'mapper')
  merge       = @('allowed', 'only_agent_prs', 'require_label', 'require_green_ci', 'method')
  sandbox     = @('image', 'setup', 'test', 'build', 'cpus', 'memory', 'pids', 'timeout', 'agent_shell')
  enforcement = @('claude_deny_rules', 'protect_main_on_github')
  rules       = @('extra_instructions')
  run         = @('max_duration', 'max_tasks', 'parallel_lanes', 'reuse_lane_session', 'task_timeout', 'post_summary')
}
$script:ApConfigTopKeys = @('version', 'engine', 'schedule', 'workspace', 'stale_after', 'repos', 'pr_scope', 'reviewers',
  'jobs', 'planning', 'knowledge', 'models', 'merge', 'sandbox', 'enforcement', 'rules', 'run', 'allow_public')
$script:ApConfigJobNames = @('fix_ci', 'fix_review_comments', 'update_from_main', 'review_prs', 'issues_to_prs')
$script:ApConfigRepoKeys = @('name', 'jobs', 'merge', 'allow_public', 'sandbox')
$script:ApConfigEveryAllowed = @('15m', '20m', '30m', '1h', '2h', '3h', '4h', '6h', '8h', '12h')

function Get-ApDefaultConfig {
  [CmdletBinding()]
  param()
  [ordered]@{
    version     = 1
    engine      = 'auto'
    schedule    = [ordered]@{
      timezone = $null
      every    = '15m'
      between  = '08:00-20:00'
      days     = @('mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun')
      at       = @()
      pause    = @()
    }
    workspace   = (Get-ApPlatformPaths).DefaultWorkspace
    stale_after = '2h'
    repos       = @()
    pr_scope    = [ordered]@{
      base_branches = @('main')
      label         = ''
      skip_drafts   = $true
      skip_authors  = @('dependabot')
    }
    reviewers   = @()
    jobs        = [ordered]@{
      fix_ci              = [ordered]@{ on = $true }
      fix_review_comments = [ordered]@{ on = $true }
      update_from_main    = [ordered]@{ on = $false }
      review_prs          = [ordered]@{ on = $true }
      issues_to_prs       = [ordered]@{ on = $true; label = 'agent'; branch_prefix = 'agent/' }
    }
    planning    = [ordered]@{
      require_approval    = $false
      max_stories         = 6
      allowed_extra_paths = @('**/*.test.*', '**/__tests__/**', 'docs/features/**', 'package-lock.json')
    }
    knowledge   = [ordered]@{
      registry    = 'features.yaml'
      cards_dir   = 'docs/features'
      audit_every = '7d'
    }
    models      = [ordered]@{
      run_lead               = 'haiku'
      planner                = 'opus'
      implementer            = 'sonnet'
      implementer_escalation = 'opus'
      reviewer               = 'opus'
      explorer               = 'haiku'
      knowledge              = 'haiku'
      mapper                 = 'opus'
    }
    merge       = [ordered]@{
      allowed          = $false
      only_agent_prs   = $true
      require_label    = 'ship-it'
      require_green_ci = $true
      method           = 'squash'
    }
    sandbox     = [ordered]@{
      image       = 'auto'
      setup       = ''
      test        = ''
      build       = ''
      cpus        = 2
      memory      = '4g'
      pids        = 2048
      timeout     = '20m'
      agent_shell = 'auto'
    }
    enforcement = [ordered]@{
      claude_deny_rules      = $true
      protect_main_on_github = $false
    }
    rules       = [ordered]@{ extra_instructions = '' }
    run         = [ordered]@{
      max_duration       = '4h'
      max_tasks          = 30
      parallel_lanes     = 1
      reuse_lane_session = $false
      task_timeout       = '45m'
      post_summary       = $true
    }
  }
}

function Read-ApConfig {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw (New-ApError -Id 'ApConfigError' -Message "Config file not found: $Path")
  }
  $text = Get-Content -LiteralPath $Path -Raw
  $user = $null
  try {
    $user = ConvertFrom-Yaml -Yaml $text -Ordered
  } catch {
    # The bundled YamlDotNet drops error details, so find the last line that parsed.
    $line = 0
    try {
      $parser = [YamlDotNet.Core.Parser]::new([IO.StringReader]::new($text))
      while ($parser.MoveNext()) { $line = $parser.Current.Start.Line }
    } catch { Write-Verbose "YAML scan stopped at line $line" }
    throw (New-ApError -Id 'ApConfigError' -Message "Cannot parse ${Path}: YAML syntax error near line $($line + 1).")
  }
  if ($null -eq $user) { $user = [ordered]@{} }
  if ($user -isnot [System.Collections.IDictionary]) {
    throw (New-ApError -Id 'ApConfigError' -Message "Cannot read ${Path}: the top level must be a map of settings.")
  }

  # A section left empty (all children commented out) parses as $null; keep the default map instead of replacing it.
  $defaults = Get-ApDefaultConfig
  $clean = [ordered]@{}
  foreach ($k in $user.Keys) {
    if ($null -eq $user[$k] -and $defaults[$k] -is [System.Collections.IDictionary]) { continue }
    $clean[$k] = $user[$k]
  }
  $config = Merge-ApHashtable -Base $defaults -Override $clean
  if (-not $user.Contains('version')) { $config['version'] = $null }   # a missing version must be reported, not defaulted

  $sched = $clean['schedule']
  if ($sched -is [System.Collections.IDictionary]) {
    # `at` replaces `every` and the default `between`: neither default may collide with the owner's exact times.
    if ($sched['at'] -is [System.Collections.IList] -and $sched['at'].Count -gt 0) {
      if (-not $sched.Contains('every')) { $config['schedule']['every'] = $null }
      if (-not $sched.Contains('between')) { $config['schedule']['between'] = $null }
    }
    if ($config['schedule']['pause'] -is [System.Collections.IList]) {
      $config['schedule']['pause'] = @($config['schedule']['pause'] | ForEach-Object { if ($_ -is [datetime]) { $_.ToString('yyyy-MM-dd') } else { $_ } })
    }
  }

  if ($config['workspace'] -is [string] -and $config['workspace'] -match '^~(?:[\\/]|$)') {
    $rest = $config['workspace'].Substring(1).TrimStart('/', '\')
    $h = (Get-ApPlatformPaths).UserHome   # I3: the user database's home, not HOME (absent in a test double)
    if (-not $h) { $h = $HOME }
    $config['workspace'] = if ($rest) { Join-Path $h $rest } else { $h }
  }

  if ($config['sandbox'] -is [System.Collections.IDictionary] -and $config['sandbox']['agent_shell'] -is [string] -and $config['sandbox']['agent_shell'] -ceq 'auto') {
    $platform = Get-ApPlatformDefaults
    $config['sandbox']['agent_shell'] = [bool]($platform.AgentShell -and $platform.AgentShellSupported)
  }
  $config
}

function Get-ApRepoConfig {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config,
    [Parameter(Mandatory)][string]$Repo
  )
  $entry = @($Config['repos']) | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['name'] -ieq $Repo } | Select-Object -First 1
  if (-not $entry) { throw (New-ApError -Id 'ApConfigError' -Message "Repo '$Repo' is not in the config.") }
  $effective = Merge-ApHashtable -Base $Config -Override @{}
  foreach ($key in 'jobs', 'merge', 'sandbox', 'allow_public') {
    if (-not $entry.Contains($key)) { continue }
    $over = $entry[$key]
    if ($over -is [System.Collections.IDictionary] -and $effective[$key] -is [System.Collections.IDictionary]) {
      $effective[$key] = Merge-ApHashtable -Base $effective[$key] -Override $over
    } else {
      $effective[$key] = $over
    }
  }
  # agent_shell controls one user-level Claude Code settings block, so it is top-level only (pre-flight F35).
  if ($effective['sandbox'] -is [System.Collections.IDictionary] -and $Config['sandbox'] -is [System.Collections.IDictionary]) {
    $effective['sandbox']['agent_shell'] = $Config['sandbox']['agent_shell']
  }
  $effective
}

# ---- validation helpers (no Ap noun: private to this file) ----

function Add-CfgIssue {
  param($Issues, [string]$Level, [string]$Path, [string]$Message)
  $Issues.Add(@{ Level = $Level; Path = $Path; Message = $Message })
}

function Test-CfgInt($Value, [int]$Min = 1) { ($Value -is [int] -or $Value -is [long]) -and $Value -ge $Min }

function Test-CfgDuration($Value) {
  if ($Value -isnot [string]) { return $false }
  try { $null = ConvertFrom-ApDuration $Value; $true } catch { $false }
}

function Test-CfgKeySet {
  param($Issues, $Map, [string[]]$Allowed, [string]$Prefix)
  foreach ($k in $Map.Keys) {
    if ($k -notin $Allowed) { Add-CfgIssue $Issues 'error' "$Prefix$k" "Unknown key '$k'." }
  }
}

# Returns the section as a map, or $null (after recording an error) when it is not one.
function Get-CfgSection {
  param($Issues, $Parent, [string]$Name, [string]$Prefix = '')
  $v = $Parent[$Name]
  if ($null -eq $v) { return $null }
  if ($v -isnot [System.Collections.IDictionary]) {
    Add-CfgIssue $Issues 'error' "$Prefix$Name" "'$Name' must be a map of settings."
    return $null
  }
  $v
}

function Test-CfgSchedule {
  param($Issues, $S)
  Test-CfgKeySet $Issues $S $script:ApConfigSections.schedule 'schedule.'
  $every = $S['every']
  $at = $S['at']
  $hasEvery = -not [string]::IsNullOrEmpty([string]$every)
  $hasAt = $at -is [System.Collections.IList] -and $at.Count -gt 0

  if ($hasEvery) {
    if (-not (Test-CfgDuration $every)) {
      Add-CfgIssue $Issues 'error' 'schedule.every' "schedule.every '$every' is not a duration such as 15m or 2h."
    } elseif ((ConvertFrom-ApDuration $every) -lt [TimeSpan]::FromMinutes(15)) {
      Add-CfgIssue $Issues 'error' 'schedule.every' "schedule.every '$every' is under the 15m minimum for local loops."
    } elseif ($every -notin $script:ApConfigEveryAllowed) {
      Add-CfgIssue $Issues 'error' 'schedule.every' "schedule.every '$every' is not supported. Plan decision: it must map to a cron expression, so use one of $($script:ApConfigEveryAllowed -join ', ')."
    }
  }
  if ($hasEvery -and $hasAt) {
    Add-CfgIssue $Issues 'error' 'schedule' "schedule.every and schedule.at are both set. Pick one."
  }

  $between = $S['between']
  if (-not [string]::IsNullOrEmpty([string]$between)) {
    if ($between -isnot [string] -or $between -notmatch '^(\d{2}):00-(\d{2}):00$') {
      Add-CfgIssue $Issues 'error' 'schedule.between' "schedule.between '$between' must look like ""08:00-20:00"". Plan decision: whole hours only, so it maps to cron."
    } else {
      $from = [int]$Matches[1]; $to = [int]$Matches[2]
      if ($from -gt 23 -or $to -gt 24) {
        Add-CfgIssue $Issues 'error' 'schedule.between' "schedule.between '$between' has an hour out of range."
      } elseif ($to -le $from) {
        Add-CfgIssue $Issues 'error' 'schedule.between' "schedule.between '$between' ends before it starts."
      }
    }
  }

  if ($null -ne $S['days']) {
    if ($S['days'] -isnot [System.Collections.IList]) {
      Add-CfgIssue $Issues 'error' 'schedule.days' 'schedule.days must be a list such as [mon, tue].'
    } else {
      foreach ($d in $S['days']) {
        if ($d -isnot [string] -or $d -cnotin 'mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun') {
          Add-CfgIssue $Issues 'error' 'schedule.days' "Unknown day '$d'. Use mon, tue, wed, thu, fri, sat or sun."
        }
      }
    }
  }

  if ($null -ne $at) {
    if ($at -isnot [System.Collections.IList]) {
      Add-CfgIssue $Issues 'error' 'schedule.at' 'schedule.at must be a list of quoted times such as ["07:00"].'
    } else {
      foreach ($t in $at) {
        if ($t -isnot [string] -or $t -notmatch '^([01]\d|2[0-3]):[0-5]\d$') {
          Add-CfgIssue $Issues 'error' 'schedule.at' "Bad time '$t'. Use 24-hour HH:MM in quotes, for example ""07:00""."
        } elseif ($between -is [string] -and $between -match '^(\d{2}):00-(\d{2}):00$') {
          $minutes = [int]$t.Substring(0, 2) * 60 + [int]$t.Substring(3, 2)
          if ($minutes -lt [int]$Matches[1] * 60 -or $minutes -ge [int]$Matches[2] * 60) {
            Add-CfgIssue $Issues 'error' 'schedule.at' "Time '$t' is outside schedule.between '$between', so that run would be skipped."
          }
        }
      }
    }
  }

  if ($null -ne $S['pause']) {
    if ($S['pause'] -isnot [System.Collections.IList]) {
      Add-CfgIssue $Issues 'error' 'schedule.pause' 'schedule.pause must be a list of dates such as ["2026-12-24"].'
    } else {
      foreach ($d in $S['pause']) {
        $parsed = [datetime]::MinValue
        if ($d -isnot [string] -or -not [datetime]::TryParseExact($d, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'None', [ref]$parsed)) {
          Add-CfgIssue $Issues 'error' 'schedule.pause' "Bad date '$d'. Use yyyy-MM-dd."
        }
      }
    }
  }

  $tz = $S['timezone']
  if (-not [string]::IsNullOrEmpty([string]$tz)) {
    try { $null = [TimeZoneInfo]::FindSystemTimeZoneById([string]$tz) }
    catch { Add-CfgIssue $Issues 'error' 'schedule.timezone' "Unknown timezone '$tz'. Use an IANA name such as Europe/Berlin." }
  }
}

function Test-CfgJobSet {
  param($Issues, $Jobs, [string]$Prefix)
  Test-CfgKeySet $Issues $Jobs $script:ApConfigJobNames "${Prefix}jobs."
  foreach ($name in $Jobs.Keys) {
    if ($name -notin $script:ApConfigJobNames) { continue }
    $job = $Jobs[$name]
    if ($job -isnot [System.Collections.IDictionary]) {
      Add-CfgIssue $Issues 'error' "${Prefix}jobs.$name" "jobs.$name must be a map such as { on: true }."
      continue
    }
    $allowed = if ($name -eq 'issues_to_prs') { @('on', 'label', 'branch_prefix') } else { @('on') }
    Test-CfgKeySet $Issues $job $allowed "${Prefix}jobs.$name."
    if ($job.Contains('on') -and $job['on'] -isnot [bool]) {
      Add-CfgIssue $Issues 'error' "${Prefix}jobs.$name.on" "jobs.$name.on must be true or false."
    }
  }
  if ($Jobs['issues_to_prs'] -is [System.Collections.IDictionary]) {
    $label = $Jobs['issues_to_prs']['label']
    if ($label -isnot [string] -or [string]::IsNullOrWhiteSpace($label)) {
      Add-CfgIssue $Issues 'error' "${Prefix}jobs.issues_to_prs.label" 'jobs.issues_to_prs.label cannot be empty: the issue queue needs a label.'
    }
  }
}

function Test-CfgMerge {
  param($Issues, $M, [string]$Prefix)
  Test-CfgKeySet $Issues $M $script:ApConfigSections.merge "${Prefix}merge."
  if ($M['allowed'] -eq $true -and [string]::IsNullOrEmpty([string]$M['require_label']) -and -not ($M['require_green_ci'] -eq $true)) {
    Add-CfgIssue $Issues 'error' "${Prefix}merge" 'merge.allowed is true with no require_label and require_green_ci off. Autopilot refuses unconditional merging.'
  }
  foreach ($flag in 'allowed', 'only_agent_prs', 'require_green_ci') {
    if ($M[$flag] -isnot [bool]) {
      Add-CfgIssue $Issues 'error' "${Prefix}merge.$flag" "merge.$flag must be true or false."
    }
  }
  if ($null -ne $M['method'] -and ($M['method'] -isnot [string] -or $M['method'] -cnotin 'squash', 'merge', 'rebase')) {
    Add-CfgIssue $Issues 'error' "${Prefix}merge.method" "merge.method '$($M['method'])' must be squash, merge or rebase."
  }
}

function Test-CfgSandbox {
  param($Issues, $Sb, [string]$Prefix, [bool]$TopLevel)
  Test-CfgKeySet $Issues $Sb $script:ApConfigSections.sandbox "${Prefix}sandbox."
  $image = $Sb['image']
  if ($null -ne $image) {
    $okImage = $image -is [string] -and ($image -in 'auto', 'none' -or
      $image -cmatch '^[a-z0-9][a-z0-9._/-]*(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]{64})?$')
    if (-not $okImage) {
      Add-CfgIssue $Issues 'error' "${Prefix}sandbox.image" "sandbox.image '$image' must be auto, none or an image reference such as node:22."
    }
  }
  if ($null -ne $Sb['memory'] -and ($Sb['memory'] -isnot [string] -or $Sb['memory'] -cnotmatch '^\d+[kmg]?$')) {
    Add-CfgIssue $Issues 'error' "${Prefix}sandbox.memory" "sandbox.memory '$($Sb['memory'])' must use Docker syntax such as 4g or 512m."
  }
  $cpus = $Sb['cpus']
  if ($null -ne $cpus -and (($cpus -isnot [int] -and $cpus -isnot [long] -and $cpus -isnot [double]) -or $cpus -le 0)) {
    Add-CfgIssue $Issues 'error' "${Prefix}sandbox.cpus" "sandbox.cpus '$cpus' must be a number above 0."
  }
  if ($null -ne $Sb['pids'] -and -not (Test-CfgInt $Sb['pids'])) {
    Add-CfgIssue $Issues 'error' "${Prefix}sandbox.pids" "sandbox.pids '$($Sb['pids'])' must be a whole number of 1 or more."
  }
  if ($null -ne $Sb['timeout'] -and -not (Test-CfgDuration $Sb['timeout'])) {
    Add-CfgIssue $Issues 'error' "${Prefix}sandbox.timeout" "sandbox.timeout '$($Sb['timeout'])' is not a duration such as 20m."
  }
  if ($TopLevel -and $null -ne $image -and $image -ne 'none' -and [string]::IsNullOrWhiteSpace([string]$Sb['test'])) {
    Add-CfgIssue $Issues 'warning' "${Prefix}sandbox.test" 'sandbox.test is empty, so the agent cannot run tests locally.'
  }
  if (-not $TopLevel) { return }
  $shell = $Sb['agent_shell']
  if ($null -ne $shell) {
    if ($shell -isnot [bool] -and $shell -cne 'auto') {
      Add-CfgIssue $Issues 'error' 'sandbox.agent_shell' "sandbox.agent_shell '$shell' must be auto, true or false."
    } elseif ($shell -eq $true -and -not (Get-ApPlatformDefaults).AgentShellSupported) {
      Add-CfgIssue $Issues 'error' 'sandbox.agent_shell' 'sandbox.agent_shell is true but this platform failed its spike check (M7 on macOS, W15 on Windows).'   # spike: M7
    }
  }
}

function Test-ApConfig {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  $issues = [System.Collections.Generic.List[object]]::new()
  Test-CfgKeySet $issues $Config $script:ApConfigTopKeys ''

  if ($null -eq $Config['version']) { Add-CfgIssue $issues 'error' 'version' 'version is missing. Add "version: 1".' }
  elseif ($Config['version'] -ne 1) { Add-CfgIssue $issues 'error' 'version' "version '$($Config['version'])' is not supported. Use 1." }

  if ($Config['engine'] -isnot [string] -or $Config['engine'] -cne 'auto') {
    Add-CfgIssue $issues 'error' 'engine' "engine '$($Config['engine'])' is not supported. Only auto is valid."
  }
  if ($null -ne $Config['allow_public'] -and $Config['allow_public'] -isnot [bool]) {
    Add-CfgIssue $issues 'error' 'allow_public' 'allow_public must be true or false.'
  }
  if ($Config['workspace'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Config['workspace'])) {
    Add-CfgIssue $issues 'error' 'workspace' 'workspace must be a folder path.'
  }
  if (-not (Test-CfgDuration $Config['stale_after'])) {
    Add-CfgIssue $issues 'error' 'stale_after' "stale_after '$($Config['stale_after'])' is not a duration such as 2h."
  }

  if ($s = Get-CfgSection $issues $Config 'schedule') { Test-CfgSchedule $issues $s }

  if ($s = Get-CfgSection $issues $Config 'pr_scope') {
    Test-CfgKeySet $issues $s $script:ApConfigSections.pr_scope 'pr_scope.'
    $bb = $s['base_branches']
    if ($bb -isnot [System.Collections.IList] -or $bb.Count -eq 0 -or @($bb | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
      Add-CfgIssue $issues 'error' 'pr_scope.base_branches' 'pr_scope.base_branches must be a non-empty list of branch names.'
    }
  }

  if ($s = Get-CfgSection $issues $Config 'jobs') { Test-CfgJobSet $issues $s '' }

  if ($s = Get-CfgSection $issues $Config 'planning') {
    Test-CfgKeySet $issues $s $script:ApConfigSections.planning 'planning.'
    if (-not (Test-CfgInt $s['max_stories'])) {
      Add-CfgIssue $issues 'error' 'planning.max_stories' 'planning.max_stories must be a whole number of 1 or more.'
    }
    $paths = $s['allowed_extra_paths']
    if ($paths -isnot [System.Collections.IList]) {
      Add-CfgIssue $issues 'error' 'planning.allowed_extra_paths' 'planning.allowed_extra_paths must be a list of repo-relative globs.'
    } else {
      foreach ($p in $paths) {
        if ($p -isnot [string] -or $p.StartsWith('/') -or $p.Contains('\') -or $p -match '(^|/)\.\.(/|$)') {
          Add-CfgIssue $issues 'error' 'planning.allowed_extra_paths' "Path '$p' must be repo-relative with forward slashes and no '..'."
        }
      }
    }
  }

  if ($s = Get-CfgSection $issues $Config 'knowledge') {
    Test-CfgKeySet $issues $s $script:ApConfigSections.knowledge 'knowledge.'
    if (-not (Test-CfgDuration $s['audit_every'])) {
      Add-CfgIssue $issues 'error' 'knowledge.audit_every' "knowledge.audit_every '$($s['audit_every'])' is not a duration such as 7d."
    }
  }

  if ($s = Get-CfgSection $issues $Config 'models') {
    Test-CfgKeySet $issues $s $script:ApConfigSections.models 'models.'
    foreach ($k in $s.Keys) {
      $v = $s[$k]
      if ($v -isnot [string] -or ($v -cnotin 'opus', 'sonnet', 'haiku' -and $v -cnotmatch '^claude-[a-z0-9-]+$')) {
        Add-CfgIssue $issues 'error' "models.$k" "models.$k '$v' must be opus, sonnet, haiku or a full id such as claude-sonnet-4-5."
      }
    }
  }

  if ($s = Get-CfgSection $issues $Config 'merge') { Test-CfgMerge $issues $s '' }
  if ($s = Get-CfgSection $issues $Config 'sandbox') { Test-CfgSandbox $issues $s '' $true }

  if ($s = Get-CfgSection $issues $Config 'enforcement') {
    Test-CfgKeySet $issues $s $script:ApConfigSections.enforcement 'enforcement.'
  }

  if ($s = Get-CfgSection $issues $Config 'rules') {
    Test-CfgKeySet $issues $s $script:ApConfigSections.rules 'rules.'
    if (Test-ApContainsSecret ([string]$s['extra_instructions'])) {
      Add-CfgIssue $issues 'error' 'rules.extra_instructions' 'rules.extra_instructions appears to contain a secret. Remove it: secrets never go in the config.'
    }
  }

  if ($s = Get-CfgSection $issues $Config 'run') {
    Test-CfgKeySet $issues $s $script:ApConfigSections.run 'run.'
    $lanes = $s['parallel_lanes']
    if (-not (Test-CfgInt $lanes)) {
      Add-CfgIssue $issues 'error' 'run.parallel_lanes' 'run.parallel_lanes must be a whole number of 1 or more.'
    } elseif ($lanes -gt $ApMaxParallelLanes) {
      Add-CfgIssue $issues 'error' 'run.parallel_lanes' "run.parallel_lanes $lanes is above the supported maximum of $ApMaxParallelLanes. It stays at 1 until spike item M3 confirms parallel sub-agents."
    }
    foreach ($k in 'max_duration', 'task_timeout') {
      if (-not (Test-CfgDuration $s[$k])) { Add-CfgIssue $issues 'error' "run.$k" "run.$k '$($s[$k])' is not a duration such as 45m." }
    }
    if (-not (Test-CfgInt $s['max_tasks'])) { Add-CfgIssue $issues 'error' 'run.max_tasks' 'run.max_tasks must be a whole number of 1 or more.' }
  }

  if ($Config['reviewers'] -isnot [System.Collections.IList]) {
    Add-CfgIssue $issues 'error' 'reviewers' 'reviewers must be a list of GitHub logins.'
  }

  $repos = $Config['repos']
  if ($repos -isnot [System.Collections.IList]) {
    Add-CfgIssue $issues 'error' 'repos' 'repos must be a list.'
  } else {
    if ($repos.Count -eq 0) { Add-CfgIssue $issues 'warning' 'repos' 'No repos are configured.' }
    for ($i = 0; $i -lt $repos.Count; $i++) {
      $r = $repos[$i]; $p = "repos[$i]."
      if ($r -isnot [System.Collections.IDictionary]) { Add-CfgIssue $issues 'error' "repos[$i]" 'Each repo must be a map with a name.'; continue }
      Test-CfgKeySet $issues $r $script:ApConfigRepoKeys $p
      if ($r['name'] -isnot [string] -or $r['name'] -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        Add-CfgIssue $issues 'error' "${p}name" "Repo name '$($r['name'])' must look like owner/repo."
      } elseif ($r['name'] -ieq 'owner/your-repo') {
        Add-CfgIssue $issues 'warning' "${p}name" 'This is the template placeholder. Replace it with your repo.'
      }
      if ($null -ne $r['allow_public'] -and $r['allow_public'] -isnot [bool]) {
        Add-CfgIssue $issues 'error' "${p}allow_public" 'allow_public must be true or false.'
      }
      foreach ($key in 'jobs', 'merge', 'sandbox') {
        if (-not $r.Contains($key)) { continue }
        $over = Get-CfgSection $issues $r $key $p
        if (-not $over) { continue }
        $eff = if ($Config[$key] -is [System.Collections.IDictionary]) { Merge-ApHashtable -Base $Config[$key] -Override $over } else { $over }
        switch ($key) {
          'jobs' { Test-CfgJobSet $issues $eff $p }
          'merge' { Test-CfgMerge $issues $eff $p }
          'sandbox' {
            if ($over.Contains('agent_shell')) {
              Add-CfgIssue $issues 'error' "${p}sandbox.agent_shell" 'sandbox.agent_shell is top-level only: it controls one user-level Claude Code settings block.'
            }
            Test-CfgSandbox $issues $eff $p $false
          }
        }
      }
    }
  }
  $issues.ToArray()
}

# ---- online validation (gh) ----

# One gh call, classified: Ok, NotFound (a 404 for this item), or Failed (anything that means "cannot check").
function Invoke-CfgGh {
  param([string[]]$Arguments)
  $r = Invoke-ApExternal -Name 'gh' -Arguments $Arguments
  $detail = "$($r.StdErr)$($r.StdOut)".Trim()
  if ($r.ExitCode -eq 0) { return @{ State = 'Ok'; Out = $r.StdOut } }
  if ($detail -match 'HTTP 404|Could not resolve to a Repository|Not Found') { return @{ State = 'NotFound'; Out = '' } }
  @{ State = 'Failed'; Out = ''; Message = (Protect-ApText "gh $($Arguments -join ' ') exited $($r.ExitCode): $($r.StdErr.Trim())") }
}

function Test-ApConfigOnline {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  $issues = [System.Collections.Generic.List[object]]::new()
  $failed = $false
  # Runs one check; returns $null after recording the single `github` error when gh cannot answer.
  $ask = {
    param([string[]]$GhArgs)
    $res = Invoke-CfgGh $GhArgs
    if ($res.State -eq 'Failed') {
      Add-CfgIssue $issues 'error' 'github' "Cannot check the config against GitHub: $($res.Message)"
      Set-Variable -Name failed -Scope 1 -Value $true
    }
    $res
  }

  $repos = @($Config['repos'])
  for ($i = 0; $i -lt $repos.Count -and -not $failed; $i++) {
    $r = $repos[$i]
    if ($r -isnot [System.Collections.IDictionary] -or $r['name'] -isnot [string] -or $r['name'] -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { continue }
    $name = $r['name']
    $view = & $ask @('repo', 'view', $name, '--json', 'isPrivate')
    if ($failed) { break }
    if ($view.State -eq 'NotFound') {
      Add-CfgIssue $issues 'error' "repos[$i]" "Repo '$name' was not found or cannot be read with this GitHub login."
      continue
    }
    $effective = Get-ApRepoConfig -Config $Config -Repo $name
    $info = $view.Out | ConvertFrom-Json
    if ($info.isPrivate -eq $false) {
      if ($effective['allow_public'] -eq $true) {
        Add-CfgIssue $issues 'warning' "repos[$i]" "Repo '$name' is public. allow_public is on, so autopilot will work on it."
      } else {
        Add-CfgIssue $issues 'error' "repos[$i]" "Repo '$name' is public. Set allow_public: true to use it."
      }
    }
    $branches = if ($effective['pr_scope'] -is [System.Collections.IDictionary]) { @($effective['pr_scope']['base_branches']) } else { @() }
    foreach ($b in $branches) {
      if ($b -isnot [string] -or [string]::IsNullOrWhiteSpace($b)) { continue }
      $res = & $ask @('api', "repos/$name/branches/$([uri]::EscapeDataString($b))")
      if ($failed) { break }
      if ($res.State -eq 'NotFound') {
        Add-CfgIssue $issues 'error' 'pr_scope.base_branches' "Base branch '$b' does not exist in $name."
      }
    }
  }

  $seen = @{}
  foreach ($login in @($Config['reviewers'])) {
    if ($failed) { break }
    if ($login -isnot [string] -or [string]::IsNullOrWhiteSpace($login) -or $seen.ContainsKey($login.ToLowerInvariant())) { continue }
    $seen[$login.ToLowerInvariant()] = $true
    $parts = $login.Split('/')
    if ($parts.Count -eq 2 -and $parts[0] -and $parts[1]) {
      $res = & $ask @('api', "orgs/$([uri]::EscapeDataString($parts[0]))/teams/$([uri]::EscapeDataString($parts[1]))")
    } elseif ($parts.Count -eq 1) {
      $res = & $ask @('api', "users/$([uri]::EscapeDataString($login))")
    } else { continue }
    if ($failed) { break }
    if ($res.State -eq 'NotFound') {
      Add-CfgIssue $issues 'warning' 'reviewers' "Reviewer '$login' was not found on GitHub."
    }
  }
  $issues.ToArray()
}
