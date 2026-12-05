#Requires -Version 7.4
# Applies one planned change. Every area returns @{ Result; Finding } and never throws for a gh failure (an unknown Area throws).
# Finding is $null or @{ Level; Path; Message } like Test-ApConfig. It does not write state: the caller stores Result.

function New-ChangeFinding([string]$Level, [string]$Path, [string]$Message) {
  @{ Level = $Level; Path = $Path; Message = (Protect-ApText $Message) }
}

function Invoke-LabelChange($Change) {
  $to = $Change.To
  $path = "label:$($Change.Name)"
  if ($Change.Action -eq 'create') {
    $gh = @('label', 'create', [string]$to.Name, '--repo', $Change.Repo, '--color', [string]$to.Color, '--description', [string]$to.Description)
  } elseif ($Change.Action -eq 'update') {
    $gh = @('label', 'edit', [string]$Change.From.Name, '--repo', $Change.Repo, '--name', [string]$to.Name, '--color', [string]$to.Color, '--description', [string]$to.Description)
  } else {
    throw "Unknown label action '$($Change.Action)'."
  }
  try { Invoke-GhAction -Arguments $gh }
  catch { return @{ Result = $null; Finding = (New-ChangeFinding 'error' $path "$($Change.Repo): label '$($to.Name)' failed: $($_.Exception.Message)") } }
  @{ Result = $null; Finding = $null }
}

function Invoke-LogIssueChange($Change) {
  $repo = $Change.Repo
  $body = 'autopilot posts a summary of each run here, one comment per run. Do not close this issue.'
  try {
    $r = Invoke-ApExternal -Name 'gh' -Arguments @('issue', 'create', '--repo', $repo, '--title', 'autopilot log', '--body', $body)
  } catch {
    return @{ Result = $null; Finding = (New-ChangeFinding 'error' 'log-issue' "${repo}: creating the log issue failed: $($_.Exception.Message)") }
  }
  if ($r.ExitCode -ne 0) {
    return @{ Result = $null; Finding = (New-ChangeFinding 'error' 'log-issue' "${repo}: creating the log issue failed: $($r.StdErr.Trim())") }
  }
  if ($r.StdOut -notmatch '/issues/(\d+)') {
    return @{ Result = $null; Finding = (New-ChangeFinding 'error' 'log-issue' "${repo}: gh did not print an issue URL: $($r.StdOut.Trim())") }
  }
  $number = [int]$Matches[1]
  try { Invoke-GhAction -Arguments @('issue', 'pin', "$number", '--repo', $repo) }
  catch { return @{ Result = $number; Finding = (New-ChangeFinding 'warning' 'log-issue' "${repo}: log issue #$number was created but could not be pinned: $($_.Exception.Message)") } }
  @{ Result = $number; Finding = $null }
}

# Clones over https with the hardened host git (the same environment and credential path as `autopilot worktree prepare`'s
# fetch), in the workspace, never into a folder that exists. Then keeps the .wt/ worktrees out of `git status` (pre-flight F65).
function Invoke-CloneChange($Change) {
  $repo = [string]$Change.Repo
  $path = [string]$Change.Path
  $fail = { param([string]$Why) @{ Result = $null; Finding = (New-ChangeFinding 'error' 'workspace' "${repo}: cloning into $path failed: $Why") } }
  try {
    if (Test-Path -LiteralPath $path) { return (& $fail 'the folder already exists') }
    [void][IO.Directory]::CreateDirectory([string]$Change.Workspace)
    $env_ = Get-ApHardHostEnv
    $env_['GIT_TERMINAL_PROMPT'] = '0'   # no credential prompt on a terminal: stdin is not the user's
    $r = Invoke-ApExternal -Name 'git' -Arguments @('clone', '--', [string]$Change.Url, $path) -WorkingDirectory ([string]$Change.Workspace) `
      -Environment $env_ -CleanEnvironment
    if ($r.ExitCode -ne 0) { return (& $fail "git clone exited $($r.ExitCode): $($r.StdErr.Trim())") }
    Add-CloneExclude $path
  } catch {
    return (& $fail $_.Exception.Message)
  }
  @{ Result = $path; Finding = $null }
}

function Add-CloneExclude([string]$Clone) {
  $file = Join-Path $Clone '.git/info/exclude'
  $text = if (Test-Path -LiteralPath $file -PathType Leaf) { [IO.File]::ReadAllText($file) } else { '' }
  if (@($text -split '\r?\n') -ccontains '.wt/') { return }
  if ($text -and -not $text.EndsWith("`n")) { $text += "`n" }
  Write-ApFileAtomic -Path $file -Text "$text.wt/`n"
}

# The folder agents write post bodies to: created (or narrowed) to mode 700, owner only.
function Invoke-BodiesChange($Change) {
  $path = [string]$Change.Path
  try {
    [void][IO.Directory]::CreateDirectory($path)
    Set-ApOwnerOnlyMode $path
  } catch {
    return @{ Result = $null; Finding = (New-ChangeFinding 'error' 'workspace' "creating the bodies folder $path failed: $($_.Exception.Message)") }
  }
  @{ Result = $path; Finding = $null }
}

# An agent definition: written only when the file is missing or carries the managed marker. Result is the name, for state.
function Invoke-AgentDefChange($Change) {
  $path = [string]$Change.Path
  $name = [string]$Change.Name
  try {
    if ((Test-Path -LiteralPath $path) -and -not (Test-ApManagedAgentText ([IO.File]::ReadAllText($path)))) {
      return @{ Result = $null; Finding = (New-ChangeFinding 'error' "agent:$name" "$path was not written by autopilot; rename your agent ``$name``, then run apply again.") }
    }
    Write-ApFileAtomic -Path $path -Text ([string]$Change.Text)
  } catch {
    return @{ Result = $null; Finding = (New-ChangeFinding 'error' "agent:$name" "writing $path failed: $($_.Exception.Message)") }
  }
  @{ Result = $name; Finding = $null }
}

function Invoke-ScheduleAreaChange($Change) {
  try { @{ Result = (Invoke-ApScheduleChange -Change $Change); Finding = $null } }   # platform adapter
  catch { @{ Result = $null; Finding = (New-ChangeFinding 'error' 'schedule' "the schedule change failed: $($_.Exception.Message)") } }
}

function Invoke-ApChange {
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Collections.IDictionary]$Change)
  switch ($Change['Area']) {
    'label' { Invoke-LabelChange $Change }
    'log-issue' { Invoke-LogIssueChange $Change }
    'claude-deny' { Invoke-EnfRuleChange $Change }      # enforcement.ps1
    'claude-allow' { Invoke-EnfRuleChange $Change }
    'claude-sandbox' { Invoke-EnfSandboxChange $Change }
    'ruleset' { Invoke-EnfRulesetChange $Change }
    'clone' { Invoke-CloneChange $Change }
    'bodies' { Invoke-BodiesChange $Change }
    'agent-def' { Invoke-AgentDefChange $Change }
    'schedule' { Invoke-ScheduleAreaChange $Change }
    default { throw "Unknown change area '$($Change['Area'])'." }
  }
}
