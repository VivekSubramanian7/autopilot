#Requires -Version 7.4
# Enforcement: Claude Code deny rules, the agent-shell sandbox block (both in the agent user's Claude Code settings.json) and
# the optional GitHub ruleset on main. Planning functions are pure; Invoke-ApChange (change.ps1) applies their changes.
# Key names follow the Claude Code settings reference ("Sandbox settings"); every value the spike must confirm is tagged.

# The only hosts the sandboxed shell may reach (plan decision: no config key, because validation rejects unknown keys; F33).
$ApSandboxRegistries = @('registry.npmjs.org', 'pypi.org', 'files.pythonhosted.org')   # spike: M7

# Commands that run outside the sandbox. An excluded command runs with no sandbox at all, so these are exact prefixes, never a
# bare `git` or `gh` (`git -c alias.x='!cmd'`, `gh alias set --shell` and `gh extension` would run anything unsandboxed).
# `git push origin *` rather than `git push *`: a push to a local path runs that repo's hooks on the host.
# The gh entries are the subcommands templates/*.md use; enforcement.Tests.ps1 checks that every one is covered.
# `gh pr merge *` is added only when merge is allowed in some repo (Get-ApAgentShellSandboxSettings).
$ApSandboxExcludedCommands = @(   # spike: M7
  'autopilot *'
  'git push origin *'
  'gh pr create *'
  'gh pr edit *'
  'gh pr comment *'
  'gh pr view *'
  'gh pr diff *'
  'gh issue view *'
  'gh issue list *'
  'gh issue edit *'
  'gh issue comment *'
  'gh api *'
)

# True when merge.allowed is true in at least one configured repo (the queue still decides per repo).
function Test-EnfMergeAllowed([System.Collections.IDictionary]$Config) {
  foreach ($entry in @($Config['repos'])) {
    if ($entry -isnot [System.Collections.IDictionary] -or -not $entry['name']) { continue }
    $repo = Get-ApRepoConfig -Config $Config -Repo ([string]$entry['name'])
    if ($repo['merge'] -is [System.Collections.IDictionary] -and $repo['merge']['allowed'] -eq $true) { return $true }
  }
  $false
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
  if (-not (Test-EnfMergeAllowed $Config)) { $rules.Add('Bash(gh pr merge *)') }
  foreach ($c in @((Get-ApPlatformDefaults).DenyCommands)) { $rules.Add("Bash($c *)") }
  [string[]]@($rules | Select-Object -Unique)
}

# Parses settings.json text. Empty text (no file) is an empty map; anything that is not a JSON object returns $null.
function ConvertFrom-EnfSettings([string]$Json) {
  if ([string]::IsNullOrWhiteSpace($Json)) { return [ordered]@{} }
  try { $s = ConvertFrom-Json -InputObject $Json -AsHashtable -DateKind String -Depth 100 } catch { return $null }
  if ($s -isnot [System.Collections.IDictionary]) { return $null }
  $s
}

function Get-EnfDenyList([System.Collections.IDictionary]$Settings) {
  if ($Settings['permissions'] -is [System.Collections.IDictionary]) { [string[]]@($Settings['permissions']['deny'] | Where-Object { $null -ne $_ }) } else { [string[]]@() }
}

# One change, or nothing. Only rules listed in Managed are ever removed; a wanted rule the user already had stays theirs.
function Get-ApDenyRuleChanges {
  [CmdletBinding()]
  param(
    [AllowEmptyString()][string]$SettingsJson = '',
    [AllowEmptyCollection()][string[]]$Managed = @(),
    [AllowEmptyCollection()][string[]]$Desired = @()
  )
  $settings = ConvertFrom-EnfSettings $SettingsJson
  $existing = if ($null -ne $settings) { Get-EnfDenyList $settings } else { [string[]]@() }
  $add = [string[]]@($Desired | Where-Object { $_ -cnotin $existing })
  $remove = [string[]]@($Managed | Where-Object { $_ -cnotin $Desired -and $_ -cin $existing })
  $newManaged = [string[]]@($Desired | Where-Object { $_ -cin $Managed -or $_ -cin $add })
  $same = (@($newManaged) -join "`n") -ceq (@($Managed) -join "`n")
  if ($null -ne $settings -and $add.Count -eq 0 -and $remove.Count -eq 0 -and $same) { return }
  @{ Area = 'claude-deny'; Action = 'update'; Path = (Get-ApPlatformPaths).ClaudeSettingsPath; Add = $add; Remove = $remove; Managed = $newManaged }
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
  if ($Path -match '^~(?:/|$)') { $Path = $HOME.TrimEnd('/') + $Path.Substring(1) }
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

  $plat = Get-ApPlatformPaths
  $defaults = Get-ApPlatformDefaults
  $paths = Get-ApPaths
  $w = Resolve-EnfSandboxPath ([string]$Config['workspace'])
  # Clone layout: <workspace>/<owner>__<repo> with worktrees in its .wt/<folder> (lib/worktree.ps1).
  $allowWrite = @("$w/**/.wt/**", (Resolve-EnfSandboxPath $plat.TempDir)) +   # pre-flight F34
    @('objects/**', 'refs/**', 'logs/**', 'worktrees/**', 'packed-refs*' | ForEach-Object { "$w/*/.git/$_" })
  $denyWrite = @('config', 'hooks/**', 'info/**', 'modules/**', 'worktrees/*/config.worktree', 'worktrees/*/gitdir', 'worktrees/*/commondir' |
      ForEach-Object { "$w/*/.git/$_" }) + @("$w/**/.wt/*/.git") +
    @(@($plat.SandboxDenyWritePaths) + @($defaults.ExtraSandboxDenyPaths) | ForEach-Object { Resolve-EnfSandboxPath $_ }) +
    @((Resolve-EnfSandboxPath $paths.Config), (Resolve-EnfSandboxPath $paths.State))   # audits go through `autopilot state audited`
  $denyRead = @(@($plat.SecretReadDenyPaths) + @($defaults.ExtraSandboxDenyPaths) | ForEach-Object { Resolve-EnfSandboxPath $_ })
  $excluded = @($ApSandboxExcludedCommands) + @(if (Test-EnfMergeAllowed $Config) { 'gh pr merge *' })

  [ordered]@{   # spike: M7 (key names and path forms)
    enabled                  = $true
    autoAllowBashIfSandboxed = $true
    allowUnsandboxedCommands = $false
    failIfUnavailable        = $true
    excludedCommands         = [string[]]$excluded
    filesystem               = [ordered]@{
      allowWrite = [string[]]@($allowWrite | Select-Object -Unique)
      denyWrite  = [string[]]@($denyWrite | Select-Object -Unique)
      denyRead   = [string[]]@($denyRead | Select-Object -Unique)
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

function Invoke-EnfDenyChange($Change) {
  $add = [string[]]@($Change.Add)
  $remove = [string[]]@($Change.Remove)
  $err = Update-EnfSettingsFile {
    param($s)
    if ($s['permissions'] -isnot [System.Collections.IDictionary]) { $s['permissions'] = [ordered]@{} }
    $deny = [System.Collections.Generic.List[string]]::new()
    foreach ($r in (Get-EnfDenyList $s)) { if ($r -cnotin $remove) { $deny.Add($r) } }
    foreach ($r in $add) { if (-not $deny.Contains($r)) { $deny.Add($r) } }
    $s['permissions']['deny'] = [string[]]$deny.ToArray()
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
