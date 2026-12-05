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
    default { throw "Unknown change area '$($Change['Area'])'." }
  }
}
