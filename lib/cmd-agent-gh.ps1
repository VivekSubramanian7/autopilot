#Requires -Version 7.4
# The agent's GitHub reads, label changes and merges (Task 12 ruling 3). Raw gh never runs outside the sandbox: these commands
# take only checked, typed options, call gh with fixed argument lists and a clean environment, and act only on configured repos.
#   autopilot label --repo <r> --target <n> [--add <label>]... [--remove <label>]... [--request-review] [--ready]
#   autopilot read  --repo <r> --kind <kind> [--target <n>]
#   autopilot merge --repo <r> --pr <n>
# Exit 0 ok, 1 usage or refused, 2 gh failed; merge also 3 when the PR may not be merged now.

# The labels an agent may set. agent:replan may only be removed (by the planner); `autopilot scope` adds it.
$script:LabelAllowed = @('agent:working', 'agent:done', 'agent:failed', 'agent:reviewed', 'agent:planned', 'agent:needs-info', 'agent:replan')
$script:LabelRemoveOnly = @('agent:replan')

function Invoke-ApLabelCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Arguments)
  Invoke-HcCommand 'label' {
    $p = ConvertFrom-HcArgs $Arguments @('repo', 'target') @('add', 'remove') @('request-review', 'ready')
    if ($p.Error) { throw (New-HcError "$($p.Error). Usage: autopilot label --repo <r> --target <n> [--add <label>]... [--remove <label>]... [--request-review] [--ready]") }
    $o = $p.Options
    foreach ($k in 'repo', 'target') { if (-not $o.Contains($k)) { throw (New-HcError "--$k is required.") } }
    $n = Assert-HcNumber $o['target'] '--target'
    $add = [string[]]@($o['add'] | Where-Object { $_ })
    $remove = [string[]]@($o['remove'] | Where-Object { $_ })
    if (-not ($add.Count + $remove.Count) -and -not $o['request-review'] -and -not $o['ready']) { throw (New-HcError 'Nothing to do: give --add, --remove, --request-review or --ready.') }
    foreach ($l in @($add) + @($remove)) {
      if ($l -cnotin $script:LabelAllowed) { throw (New-HcError "The label '$l' is not one autopilot lets agents change. Allowed: $($script:LabelAllowed -join ', ').") }
    }
    foreach ($l in $add) { if ($l -cin $script:LabelRemoveOnly) { throw (New-HcError "Agents may remove '$l' but never add it.") } }

    $config = Read-ApCommandConfig
    $null = Get-HcRepoConfig $config $o['repo']
    $repo = [string]$o['repo']
    if ($add.Count + $remove.Count) {
      $gh = @('issue', 'edit', "$n", '--repo', $repo)
      foreach ($l in $add) { $gh += @('--add-label', $l) }
      foreach ($l in $remove) { $gh += @('--remove-label', $l) }
      [void](Invoke-HcGhChecked $gh)
    }
    if ($o['request-review']) {
      $pr = [string](Invoke-HcGhChecked @('pr', 'view', "$n", '--repo', $repo, '--json', 'author')).StdOut | ConvertFrom-Json
      $author = [string]$pr.author.login
      $who = @(@($config['reviewers']) | Where-Object { $_ -and [string]$_ -ine $author } | ForEach-Object { [string]$_ })
      if ($who.Count) { [void](Invoke-HcGhChecked @('pr', 'edit', "$n", '--repo', $repo, '--add-reviewer', ($who -join ','))) }
      else { Write-Host 'No reviewers to request (none configured, or only the author).' }
    }
    if ($o['ready']) { [void](Invoke-HcGhChecked @('pr', 'ready', "$n", '--repo', $repo)) }
    0
  }
}

# What the templates read. Each kind is one fixed gh call on github.com.
$script:ReadKinds = [ordered]@{
  'issue'              = { param($r, $n) @('issue', 'view', "$n", '--repo', "github.com/$r", '--json', 'number,title,state,author,labels,comments') }
  'pr'                 = { param($r, $n) @('pr', 'view', "$n", '--repo', "github.com/$r", '--json', 'number,title,state,isDraft,author,labels,comments,headRefName,baseRefName') }
  'pr-diff'            = { param($r, $n) @('pr', 'diff', "$n", '--repo', "github.com/$r") }
  'pr-files'           = { param($r, $n) @('pr', 'view', "$n", '--repo', "github.com/$r", '--json', 'files') }
  'pr-review-comments' = { param($r, $n) @('api', '--hostname', 'github.com', '--paginate', '--slurp', "repos/$r/pulls/$n/comments") }
  'log-issue'          = { param($r, $n) @('issue', 'list', '--repo', "github.com/$r", '--state', 'open', '--search', 'autopilot log in:title', '--json', 'number,title') }
}

function Invoke-ApReadCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Arguments)
  Invoke-HcCommand 'read' {
    $p = ConvertFrom-HcArgs $Arguments @('repo', 'kind', 'target')
    if ($p.Error) { throw (New-HcError "$($p.Error). Usage: autopilot read --repo <r> --kind <kind> [--target <n>]") }
    $o = $p.Options
    foreach ($k in 'repo', 'kind') { if (-not $o.Contains($k)) { throw (New-HcError "--$k is required.") } }
    $kind = [string]$o['kind']
    if (-not $script:ReadKinds.Contains($kind)) { throw (New-HcError "--kind must be one of $(@($script:ReadKinds.Keys) -join ', '), got '$kind'.") }
    $n = 0
    if ($kind -ne 'log-issue') { $n = Assert-HcNumber ([string]$o['target']) '--target' }
    elseif ($o.Contains('target')) { throw (New-HcError 'log-issue takes no --target.') }
    $config = Read-ApCommandConfig
    $repo = [string]$o['repo']
    $null = Get-HcRepoConfig $config $repo
    $out = [string](Invoke-HcGhChecked ([string[]](& $script:ReadKinds[$kind] $repo $n))).StdOut
    switch ($kind) {
      'pr-review-comments' {
        $rows = @(Expand-GhPage ($out | ConvertFrom-Json -Depth 50) | ForEach-Object {
            [ordered]@{ id = $_.id; path = $_.path; line = $_.line; user = [string]$_.user.login; created_at = $_.created_at; in_reply_to_id = $_.in_reply_to_id; body = $_.body }
          })
        $out = ConvertTo-Json -InputObject $rows -Depth 5
      }
      'log-issue' {
        $hit = @($out | ConvertFrom-Json) | Where-Object { [string]$_.title -ceq 'autopilot log' } | Select-Object -First 1
        $out = if ($hit) { [string]$hit.number } else { 'none' }
      }
    }
    Write-Host (Protect-ApText $out.TrimEnd())
    0
  }
}

# Merges only what the queue's merge rule allows right now (Get-QueuePrJob on a fresh snapshot), pinned to the checked head commit.
function Invoke-ApMergeCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Pr, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  Invoke-HcCommand 'merge' {
    $n = Assert-HcNumber $Pr '--pr'
    $config = Read-ApCommandConfig
    $rc = Get-HcRepoConfig $config $Repo
    if ($rc['merge']['allowed'] -ne $true) { throw (New-HcError "merge.allowed is off for $Repo; autopilot never merges there.") }
    $snap = Get-ApCommandSnapshot $config $Repo $Now
    $pull = @($snap.PullRequests) | Where-Object { [int]$_.Number -eq $n } | Select-Object -First 1
    if (-not $pull) { Write-Error "autopilot merge: PR #$n is not an open PR in scope for $Repo." -ErrorAction Continue; return 3 }
    if (@(Get-QueuePrJob $pull $snap $rc) -notcontains 'merge') {
      Write-Error "autopilot merge: PR #$n does not meet the merge rules now (draft, unfinished, missing label or CI not green)." -ErrorAction Continue
      return 3
    }
    $head = [string](@($pull.Commits) | Select-Object -Last 1).Oid
    if ($head -cnotmatch '^[0-9a-f]{4,64}$') { throw (New-HcError "PR #$n has no head commit to pin the merge to.") }
    $method = [string]$rc['merge']['method']
    if ($method -cnotin 'squash', 'merge', 'rebase') { throw (New-HcError "merge.method '$method' is not squash, merge or rebase.") }
    [void](Invoke-HcGhChecked @('pr', 'merge', "$n", '--repo', $Repo, "--$method", '--match-head-commit', $head))
    Write-Host "merged #$n"
    0
  }
}
