#Requires -Version 7.4
# Enforcement: Claude Code deny rules, the agent-shell sandbox block (both in the agent user's Claude Code settings.json) and
# the optional GitHub ruleset on main. Planning functions are pure; Invoke-ApChange (change.ps1) applies their changes.
# Key names follow the Claude Code settings reference ("Sandbox settings"); every value the spike must confirm is tagged.

# The only hosts the sandboxed shell may reach (plan decision: no config key, because validation rejects unknown keys; F33).
$ApSandboxRegistries = @('registry.npmjs.org', 'pypi.org', 'files.pythonhosted.org')   # spike: M7

# Commands that run outside the sandbox (Task 12 ruling 3). An excluded command runs with no sandbox at all, so the list holds
# only autopilot subcommands that check their own inputs and call git or gh with fixed arguments and a clean environment. Raw
# git and gh never run outside the sandbox: an excluded `git push` inside a repo the agent made itself (`git init`, a hostile
# .git/config, `cd`) runs that config's commands on the host, and unsandboxed gh can read any file and post it.
# `autopilot merge *` is added only when merge is allowed in some repo. Everything else the agent runs stays sandboxed.
$ApSandboxExcludedCommands = @(   # spike: M7 (pattern syntax as for Bash rules, spike M5)
  'autopilot post *'
  'autopilot push *'
  'autopilot label *'
  'autopilot read *'
  'autopilot sandbox run *'
  'autopilot sandbox build *'
  'autopilot plan validate *'
  'autopilot scope *'
  'autopilot sweep'
  'autopilot queue *'
  'autopilot lock *'
  'autopilot worktree prepare *'
  'autopilot state audited *'
)

# The autopilot commands only the owner runs. Sandboxed they would fail anyway (no network, data dir not writable); denied,
# the agent gets a plain refusal.
$ApDeniedAutopilotCommands = @('apply', 'setup', 'run', 'resume', 'doctor', 'map')

# True when merge.allowed is true in at least one configured repo (the queue still decides per repo).
function Test-EnfMergeAllowed([System.Collections.IDictionary]$Config) {
  foreach ($entry in @($Config['repos'])) {
    if ($entry -isnot [System.Collections.IDictionary] -or -not $entry['name']) { continue }
    $repo = Get-ApRepoConfig -Config $Config -Repo ([string]$entry['name'])
    if ($repo['merge'] -is [System.Collections.IDictionary] -and $repo['merge']['allowed'] -eq $true) { return $true }
  }
  $false
}

function Get-EnfExcludedCommands([System.Collections.IDictionary]$Config) {
  [string[]](@($ApSandboxExcludedCommands) + @(if (Test-EnfMergeAllowed $Config) { 'autopilot merge *' }))
}

function Get-ApDenyRules {
  [CmdletBinding()]
  [OutputType([string[]])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  # spike: M5 (rule syntax `Bash(<pattern>)`; a space before `*` is a word boundary, `*` may appear anywhere)
  $rules = [System.Collections.Generic.List[string]]::new()
  $branches = @('main') + @($Config['pr_scope']['base_branches'] | Where-Object { $_ }) | Select-Object -Unique
  foreach ($b in $branches) {
    foreach ($p in "* $b", "* $b *", "*:$b", "*:$b *", "*:refs/heads/$b", "*:refs/heads/$b *") { $rules.Add("Bash(git push $p)") }
  }
  # Force-pushes: --force, --force-with-lease, -f and a +refspec. --receive-pack/--exec name a program the push would run.
  foreach ($p in '*--force*', '-f *', '* -f', '* -f *', '* +*', '*--receive-pack*', '*--exec*') { $rules.Add("Bash(git push $p)") }
  foreach ($p in 'git -c *', 'git config *', 'git worktree *', 'git submodule *', 'gh alias *', 'gh extension *', 'gh auth *') { $rules.Add("Bash($p)") }
  # --web opens $BROWSER, which would run outside the sandbox through an excluded gh command.
  foreach ($p in 'gh *--web*', 'gh * -w', 'gh * -w *') { $rules.Add("Bash($p)") }
  # Defence in depth (ruling 3: gh never runs outside the sandbox now): gh's file-reading flags and every gh api method but GET.
  foreach ($p in 'gh * --body-file*', 'gh * --body*', 'gh * -b*', 'gh * -F*', 'gh * --field*', 'gh * -f*', 'gh * --raw-field*',
    'gh * --input*', 'gh * --template*', 'gh * -T*', 'gh api * -X*', 'gh api -X*', 'gh api * --method*', 'gh api --method*') { $rules.Add("Bash($p)") }
  $rules.Add('Bash(gh pr merge *)')
  foreach ($c in $ApDeniedAutopilotCommands) { $rules.Add("Bash(autopilot $c*)") }
  if (-not (Test-EnfMergeAllowed $Config)) { $rules.Add('Bash(autopilot merge*)') }
  foreach ($c in @((Get-ApPlatformDefaults).DenyCommands)) { $rules.Add("Bash($c *)") }
  # The Edit/Write and Read tools are not Bash, so the Seatbelt lists may not bind them: deny the same paths as tool rules.
  # `//` starts an absolute path in a permission rule.   # spike: M5
  $fs = Get-EnfSandboxPaths $Config
  foreach ($p in $fs.DenyWrite) { $rules.Add("Edit(/$p)") }
  foreach ($p in $fs.DenyRead) { $rules.Add("Read(/$p)"); if ($p -notmatch '[*?\[]') { $rules.Add("Read(/$p/**)") } }
  [string[]]@($rules | Select-Object -Unique)
}

# The allow rules for a run in `--permission-mode dontAsk` (ruling 3 item 9; Task 14A passes the flag): in dontAsk, anything
# not allowed is refused without a prompt. Sandboxed Bash is allowed by autoAllowBashIfSandboxed; the excluded autopilot
# commands are allowed here by name; Edit/Write only in the bodies folder and the worktrees; Read in the workspace and the
# data dir (briefs and generated prompts). Deny rules still win over these.   # spike: M2 (dontAsk), M5 (rule syntax)
function Get-ApAllowRules {
  [CmdletBinding()]
  [OutputType([string[]])]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  $fs = Get-EnfSandboxPaths $Config
  [string[]](@(Get-EnfExcludedCommands $Config | ForEach-Object { "Bash($_)" }) +
    @("Edit(/$($fs.Bodies)/**)", "Edit(/$($fs.Workspace)/*/.wt/**)", "Read(/$($fs.Workspace)/**)", "Read(/$($fs.Data)/**)"))
}

# Parses settings.json text. Empty text (no file) is an empty map; anything that is not a JSON object returns $null.
function ConvertFrom-EnfSettings([string]$Json) {
  if ([string]::IsNullOrWhiteSpace($Json)) { return [ordered]@{} }
  try { $s = ConvertFrom-Json -InputObject $Json -AsHashtable -DateKind String -Depth 100 } catch { return $null }
  if ($s -isnot [System.Collections.IDictionary]) { return $null }
  $s
}

function Get-EnfRuleList([System.Collections.IDictionary]$Settings, [string]$Key) {
  if ($Settings['permissions'] -is [System.Collections.IDictionary]) { [string[]]@($Settings['permissions'][$Key] | Where-Object { $null -ne $_ }) } else { [string[]]@() }
}

# One change, or nothing, for permissions.<Key>. Only rules listed in Managed are ever removed; a wanted rule the user
# already had stays theirs.
function Get-EnfRuleChanges([string]$Area, [string]$Key, [string]$SettingsJson, [string[]]$Managed, [string[]]$Desired) {
  $settings = ConvertFrom-EnfSettings $SettingsJson
  $existing = if ($null -ne $settings) { Get-EnfRuleList $settings $Key } else { [string[]]@() }
  $add = [string[]]@($Desired | Where-Object { $_ -cnotin $existing })
  $remove = [string[]]@($Managed | Where-Object { $_ -cnotin $Desired -and $_ -cin $existing })
  $newManaged = [string[]]@($Desired | Where-Object { $_ -cin $Managed -or $_ -cin $add })
  $same = (@($newManaged) -join "`n") -ceq (@($Managed) -join "`n")
  if ($null -ne $settings -and $add.Count -eq 0 -and $remove.Count -eq 0 -and $same) { return }
  @{ Area = $Area; Action = 'update'; Path = (Get-ApPlatformPaths).ClaudeSettingsPath; Add = $add; Remove = $remove; Managed = $newManaged }
}

function Get-ApDenyRuleChanges {
  [CmdletBinding()]
  param(
    [AllowEmptyString()][string]$SettingsJson = '',
    [AllowEmptyCollection()][string[]]$Managed = @(),
    [AllowEmptyCollection()][string[]]$Desired = @()
  )
  Get-EnfRuleChanges 'claude-deny' 'deny' $SettingsJson $Managed $Desired
}

# Same as Get-ApDenyRuleChanges, for permissions.allow (state managedAllowRules).
function Get-ApAllowRuleChanges {
  [CmdletBinding()]
  param(
    [AllowEmptyString()][string]$SettingsJson = '',
    [AllowEmptyCollection()][string[]]$Managed = @(),
    [AllowEmptyCollection()][string[]]$Desired = @()
  )
  Get-EnfRuleChanges 'claude-allow' 'allow' $SettingsJson $Managed $Desired
}

function Get-ApRulesetPayload {
  [CmdletBinding()]
  param()
  [ordered]@{
    name          = 'autopilot: protect main'
    target        = 'branch'
    enforcement   = 'active'
    bypass_actors = @()
    conditions    = [ordered]@{ ref_name = [ordered]@{ include = @('~DEFAULT_BRANCH'); exclude = @() } }
    rules         = @(
      [ordered]@{ type = 'deletion' }
      [ordered]@{ type = 'non_fast_forward' }
      [ordered]@{
        type       = 'pull_request'
        parameters = [ordered]@{
          required_approving_review_count   = 0
          dismiss_stale_reviews_on_push     = $false
          require_code_owner_review         = $false
          require_last_push_approval        = $false
          required_review_thread_resolution = $false
        }
      }
    )
  }
}

# ~-expanded real path of a path or glob (pre-flight F36: Seatbelt matches canonical paths, so /var/... becomes /private/var/...).
# The part before the first wildcard is resolved through its deepest existing folder; the rest is kept as written.
function Resolve-EnfSandboxPath([string]$Path) {
  if ($Path -match '^~(?:/|$)') {
    $h = (Get-ApPlatformPaths).UserHome   # I3: the user database's home, not HOME (absent in an older adapter or a test double)
    if (-not $h) { $h = $HOME }
    $Path = $h.TrimEnd('/') + $Path.Substring(1)
  }
  $parts = $Path.TrimEnd('/') -split '/'
  $wild = 0
  while ($wild -lt $parts.Count -and $parts[$wild] -notmatch '[*?\[]') { $wild++ }
  $fixed = ($parts[0..($wild - 1)] -join '/')
  $tail = @(if ($wild -lt $parts.Count) { $parts[$wild..($parts.Count - 1)] })
  $existing = $fixed
  $missing = [System.Collections.Generic.List[string]]::new()
  while ($existing -and -not (Test-Path -LiteralPath $existing)) {
    $missing.Insert(0, (Split-Path -Leaf $existing))
    $existing = Split-Path -Parent $existing
  }
  $real = if ($existing) { (Resolve-ApPathManual $existing).TrimEnd('/') } else { '' }
  (@($real) + @($missing) + $tail) -join '/'
}

# C1: every top-level entry of a clone (W/<owner>__<repo>/...) except .wt and .git, each as the entry and as everything under
# it. The rule format has no "except", so the names are spelled out with negated classes: no dot; a dot and not g or w; .g, .gi
# and .git followed by more; .w and .wt followed by more. The clone segment is `*__*` (every clone folder is <owner>__<repo>),
# so the bodies folder W/.autopilot-bodies stays writable.   # spike: M7 ([!x] classes; whether a glob entry covers the subtree)
function Get-EnfCloneRootDeny([string]$W) {
  foreach ($n in '[!.]*', '.[!gw]*', '.g', '.g[!i]*', '.gi', '.gi[!t]*', '.git?*', '.w', '.w[!t]*', '.wt?*') {
    "$W/*__*/$n"
    "$W/*__*/$n/**"
  }
}

# The real-path filesystem lists, shared by the sandbox block and the Edit/Read tool rules. Let W be the real workspace.
# Clone layout: W/<owner>__<repo> with worktrees in its .wt/<folder> (lib/worktree.ps1), so W/*/.wt/** is every worktree
# (pre-flight F34, narrowed from W/**/.wt/** by controller ruling).
function Get-EnfSandboxPaths([System.Collections.IDictionary]$Config) {
  $plat = Get-ApPlatformPaths
  $defaults = Get-ApPlatformDefaults
  $paths = Get-ApPaths
  $w = Resolve-EnfSandboxPath ([string]$Config['workspace'])
  $bodies = Resolve-EnfSandboxPath (Get-ApBodiesDir -Config $Config)
  $data = Resolve-EnfSandboxPath $paths.Home
  $allowWrite = @("$w/*/.wt/**", "$bodies/**", (Resolve-EnfSandboxPath $plat.TempDir)) +
    @('objects/**', 'refs/**', 'logs/**', 'worktrees/**', 'packed-refs*' | ForEach-Object { "$w/*/.git/$_" })
  # C1: the main clone's git data and checkout. The .git entry itself (a `gitdir:` file in its place would redirect host git),
  # commondir, HEAD, objects/info (alternates) and shallow. objects/** stays writable: worktree commits write the common objects.
  # refs/replace/**: replace refs swap objects for any git that honours them (host git sets GIT_NO_REPLACE_OBJECTS, and prepare
  # deletes any it finds, since packed-refs stays writable).
  $denyWrite = @('config', 'hooks/**', 'info/**', 'modules/**', 'refs/replace/**', 'worktrees/*/config.worktree', 'worktrees/*/gitdir', 'worktrees/*/commondir',
      'commondir', 'HEAD', 'objects/info/**', 'shallow' | ForEach-Object { "$w/*/.git/$_" }) + @("$w/*/.git", "$w/**/.wt/*/.git") +
    @(Get-EnfCloneRootDeny $w) +
    @(@($plat.SandboxDenyWritePaths) + @($defaults.ExtraSandboxDenyPaths) | ForEach-Object { Resolve-EnfSandboxPath $_ }) +
    @("$data/**")   # config, state, prompts, briefs: only autopilot writes there (audits through `autopilot state audited`)
  $denyRead = @(@($plat.SecretReadDenyPaths) + @($defaults.ExtraSandboxDenyPaths) | ForEach-Object { Resolve-EnfSandboxPath $_ })
  @{
    Workspace  = $w
    Bodies     = $bodies
    Data       = $data
    AllowWrite = [string[]]@($allowWrite | Select-Object -Unique)
    DenyWrite  = [string[]]@($denyWrite | Select-Object -Unique)
    DenyRead   = [string[]]@($denyRead | Select-Object -Unique)
  }
}

# The Claude Code sandbox block for the top-level `sandbox` key of settings.json, or $null when the top-level
# sandbox.agent_shell resolves to off (pre-flight F35: top-level only, because there is one user-level settings file).
function Get-ApAgentShellSandboxSettings {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
  $shell = $Config['sandbox']['agent_shell']
  if ($shell -is [string] -and $shell -ceq 'auto') {
    $d = Get-ApPlatformDefaults
    $shell = [bool]($d.AgentShell -and $d.AgentShellSupported)   # spike: M7
  }
  if ($shell -ne $true) { return $null }

  $fs = Get-EnfSandboxPaths $Config
  $excluded = Get-EnfExcludedCommands $Config

  [ordered]@{   # spike: M7 (key names and path forms)
    enabled                  = $true
    autoAllowBashIfSandboxed = $true
    allowUnsandboxedCommands = $false
    failIfUnavailable        = $true
    excludedCommands         = [string[]]$excluded
    filesystem               = [ordered]@{
      allowWrite = $fs.AllowWrite
      denyWrite  = $fs.DenyWrite
      denyRead   = $fs.DenyRead
    }
    # allowUnixSockets stays unset, so every Unix socket (Colima's docker.sock included) stays blocked.
    network                  = [ordered]@{
      allowedDomains    = [string[]]$ApSandboxRegistries
      allowLocalBinding = $false
    }
  }
}

# Keys under `sandbox.network` that would open Unix sockets; they are always removed.
$script:EnfSocketKeys = @('allowUnixSockets', 'allowAllUnixSockets')

# Writes the managed keys of Block into the settings map, in place, keeping every other key.
function Set-EnfSandboxBlock([System.Collections.IDictionary]$Settings, [System.Collections.IDictionary]$Block) {
  if ($Settings['sandbox'] -isnot [System.Collections.IDictionary]) { $Settings['sandbox'] = [ordered]@{} }
  $sb = $Settings['sandbox']
  foreach ($k in $Block.Keys) {
    if ($Block[$k] -is [System.Collections.IDictionary]) {
      if ($sb[$k] -isnot [System.Collections.IDictionary]) { $sb[$k] = [ordered]@{} }
      foreach ($sub in $Block[$k].Keys) { $sb[$k][$sub] = $Block[$k][$sub] }
    } else {
      $sb[$k] = $Block[$k]
    }
  }
  foreach ($k in $script:EnfSocketKeys) { if ($sb['network'].Contains($k)) { $sb['network'].Remove($k) } }
}

# One change, or nothing: nothing when agent_shell is off or the managed keys already hold the block.
function Get-ApSandboxSettingsChange {
  [CmdletBinding()]
  param(
    [AllowEmptyString()][string]$SettingsJson = '',
    [Parameter(Mandatory)][System.Collections.IDictionary]$Config
  )
  $block = Get-ApAgentShellSandboxSettings -Config $Config
  if ($null -eq $block) { return }
  $settings = ConvertFrom-EnfSettings $SettingsJson
  if ($null -ne $settings) {
    $before = ConvertTo-Json -InputObject $settings -Depth 100 -Compress
    Set-EnfSandboxBlock $settings $block
    if ((ConvertTo-Json -InputObject $settings -Depth 100 -Compress) -ceq $before) { return }
  }
  @{ Area = 'claude-sandbox'; Action = 'update'; Path = (Get-ApPlatformPaths).ClaudeSettingsPath; To = $block }
}

# ---- applying (called by Invoke-ApChange) ----

# Reads settings.json, lets Update change the map, and writes it back atomically. Returns $null or an error message;
# a file that is not a JSON object is never overwritten.
function Update-EnfSettingsFile([scriptblock]$Update) {
  $path = (Get-ApPlatformPaths).ClaudeSettingsPath
  try {
    $text = if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) } else { '' }
    $settings = ConvertFrom-EnfSettings $text
    if ($null -eq $settings) { return "$path is not valid JSON (or not a JSON object); fix it by hand, then run apply again." }
    & $Update $settings
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $tmp = Join-Path $dir ".settings.$([guid]::NewGuid().ToString('N')).tmp"
    try {
      [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $settings -Depth 100) + "`n", [Text.UTF8Encoding]::new($false))
      [IO.File]::Move($tmp, $path, $true)
    } finally {
      if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    $null
  } catch {
    "writing ${path} failed: $($_.Exception.Message)"
  }
}

# claude-deny and claude-allow: rewrites permissions.deny or permissions.allow. Result is the new managed list for state.
function Invoke-EnfRuleChange($Change) {
  $key = if ($Change.Area -eq 'claude-allow') { 'allow' } else { 'deny' }
  $add = [string[]]@($Change.Add)
  $remove = [string[]]@($Change.Remove)
  $err = Update-EnfSettingsFile {
    param($s)
    if ($s['permissions'] -isnot [System.Collections.IDictionary]) { $s['permissions'] = [ordered]@{} }
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($r in (Get-EnfRuleList $s $key)) { if ($r -cnotin $remove) { $list.Add($r) } }
    foreach ($r in $add) { if (-not $list.Contains($r)) { $list.Add($r) } }
    $s['permissions'][$key] = [string[]]$list.ToArray()
  }
  if ($err) { return @{ Result = $null; Finding = (New-ChangeFinding 'error' 'enforcement.claude_deny_rules' $err) } }
  @{ Result = [string[]]@($Change.Managed); Finding = $null }
}

function Invoke-EnfSandboxChange($Change) {
  $block = $Change.To
  $err = Update-EnfSettingsFile { param($s) Set-EnfSandboxBlock $s $block }
  if ($err) { return @{ Result = $null; Finding = (New-ChangeFinding 'error' 'sandbox.agent_shell' $err) } }
  @{ Result = $null; Finding = $null }
}

# Creates or updates the ruleset by name. GitHub refusing (403: no admin right or plan; 422: invalid for this repo) is a
# warning, because the ruleset is an optional extra layer; any other failure is an error. Never throws.
function Invoke-EnfRulesetChange($Change) {
  $repo = [string]$Change.Repo
  $payload = $Change.To
  $fail = {
    param([string]$What, [string]$Err)
    $level = if ($Err -match 'HTTP 40[13]|HTTP 422') { 'warning' } else { 'error' }
    @{ Result = $null; Finding = (New-ChangeFinding $level 'enforcement.protect_main_on_github' "${repo}: $What the ruleset '$($payload.name)' failed: $($Err.Trim())") }
  }
  try {
    $list = Invoke-ApExternal -Name 'gh' -Arguments @('api', '--paginate', '--slurp', "repos/$repo/rulesets")
    if ($list.ExitCode -ne 0) { return (& $fail 'listing rulesets for' $list.StdErr) }
    $have = @(Expand-GhPage ($list.StdOut | ConvertFrom-Json -Depth 100)) | Where-Object { [string]$_.name -ceq $payload.name } | Select-Object -First 1
    $gh = if ($have) { @('api', '--method', 'PUT', "repos/$repo/rulesets/$($have.id)", '--input', '-') }
          else { @('api', '--method', 'POST', "repos/$repo/rulesets", '--input', '-') }
    $r = Invoke-ApExternal -Name 'gh' -Arguments $gh -InputText (ConvertTo-Json -InputObject $payload -Depth 10 -Compress)
    if ($r.ExitCode -ne 0) { return (& $fail $(if ($have) { 'updating' } else { 'creating' }) $r.StdErr) }
  } catch {
    return (& $fail 'applying' $_.Exception.Message)
  }
  @{ Result = $null; Finding = $null }
}
