#Requires -Version 7.4
# `autopilot queue`: snapshot every repo, build the queue, write one brief file per item, print the queue as JSON.
# A failed snapshot (gh down, signed out, rate limited) exits 2 with the error on stderr and nothing on stdout, so an
# outage can never look like an empty queue (Review Focus 1).

function Get-QcRunId([System.Collections.IDictionary]$Paths, $Config, [DateTimeOffset]$Now) {
  $current = Join-Path $Paths.Runs 'current'
  if (Test-Path -LiteralPath $current -PathType Leaf) {
    $id = (Get-Content -LiteralPath $current -Raw).Trim()
    if ($id) { return $id }
  }
  $id = (Get-SchLocalTime $Config['schedule'] $Now).ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
  [void](New-Item -ItemType Directory -Path $Paths.Runs -Force)
  Set-Content -LiteralPath $current -Value $id -NoNewline -Encoding utf8NoBOM
  $id
}

# The run id comes from a file, and it names a folder: refuse anything that is not a plain folder name.
function Assert-QcRunId([string]$RunId) {
  if ($RunId -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$' -or $RunId.Contains('..')) {
    throw (New-ApError -Id 'ApStateError' -Message "Run id '$RunId' (from Runs/current) is not a plain folder name.")
  }
}

function Get-QcCiLog($Pr, [string]$Repo) {
  if ($Pr) {
    foreach ($check in @($Pr.Checks)) {
      if ($check.Conclusion -notin 'FAILURE', 'ERROR', 'TIMED_OUT', 'CANCELLED') { continue }
      if ([string]$check.DetailsUrl -notmatch '/actions/runs/(\d+)') { continue }
      $r = Invoke-ApExternal -Name 'gh' -Arguments @('run', 'view', $Matches[1], '--log-failed', '--repo', $Repo)
      # A log that has expired is not worth failing the queue for: the brief says no excerpt is available.
      if ($r.ExitCode -eq 0) { return [string]$r.StdOut }
      return ''
    }
  }
  ''
}

function Invoke-ApQueueCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param(
    [switch]$Json,
    [ValidateSet('plan', 'work')][string]$Phase = 'work',
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
  )
  $paths = Get-ApPaths
  try {
    $config = Read-ApConfig -Path $paths.Config
    $bad = @(Test-ApConfig -Config $config | Where-Object { $_.Level -eq 'error' })
    if ($bad.Count) { throw (New-ApError -Id 'ApConfigError' -Message "The config has errors: $(($bad | ForEach-Object { "$($_.Path): $($_.Message)" }) -join '; ')") }
    $state = Read-ApState

    $snapshots = @(foreach ($r in @($config['repos'])) {
        $name = [string]$r['name']
        $rc = Get-ApRepoConfig -Config $config -Repo $name
        $since = if ($state['lastAudit'] -is [System.Collections.IDictionary] -and $state['lastAudit'].Contains($name)) { ConvertTo-ApTime $state['lastAudit'][$name] }
        else { $Now - (ConvertFrom-ApDuration ([string]$rc['knowledge']['audit_every'])) }
        Get-ApRepoSnapshot -Repo $name -RepoConfig $rc -Now $Now -Since $since
      })
    $queue = Build-ApQueue $config ([hashtable[]]$snapshots) $state $Now -Phase $Phase   # $null when empty or paused

    $runId = Get-QcRunId $paths $config $Now
    Assert-QcRunId $runId
    $runDir = Join-Path $paths.Runs $runId
    [void](New-Item -ItemType Directory -Path $runDir -Force)

    # index is unique within a run: the work phase continues after the plan phase's highest index.
    $first = 1
    $planFile = Join-Path $runDir 'queue-plan.json'
    if ($Phase -eq 'work' -and (Test-Path -LiteralPath $planFile -PathType Leaf)) {
      $planned = @((Get-Content -LiteralPath $planFile -Raw | ConvertFrom-Json -AsHashtable).items)
      if ($planned.Count) { $first = 1 + [int](($planned | ForEach-Object { $_.index } | Measure-Object -Maximum).Maximum) }
    }

    $out = [System.Collections.Generic.List[object]]::new()
    $index = $first
    foreach ($item in @($queue)) {
      $snap = $snapshots | Where-Object { $_.Repo -ieq $item.Repo } | Select-Object -First 1
      $rc = Get-ApRepoConfig -Config $config -Repo $item.Repo
      $pr = if ($item.Kind -eq 'pr') { @($snap.PullRequests) | Where-Object { $_.Number -eq $item.Number } | Select-Object -First 1 }
      $full = @{} + $item
      $full.Index = $index
      $full.RunId = $runId
      if ($pr) { $full.HeadRef = $pr.HeadRef }
      $worktree = Get-ApWorktreePath -Workspace ([string]$config['workspace']) -Repo $item.Repo -Branch (Get-ApItemBranch -Item $full -Config $config -RunId $runId)
      $ciLog = if ($item.Jobs -contains 'fix_ci') { Get-QcCiLog $pr $item.Repo } else { '' }
      $brief = ConvertTo-ApBrief -Item $full -Snapshot $snap -CiLog $ciLog -WorkspacePath $worktree -RepoConfig $rc
      $story = if ($item.StoryId) { '-' + ([string]$item.StoryId -replace '[^\w.-]', '-') } else { '' }
      $briefPath = Join-Path $runDir "$(([string]$item.Repo) -replace '/', '__')#$($item.Number)$story.md"
      Set-Content -LiteralPath $briefPath -Value $brief -NoNewline -Encoding utf8NoBOM
      $out.Add([ordered]@{
          index = $index; repo = $item.Repo; number = $item.Number; kind = $item.Kind; storyId = $item.StoryId
          jobs = [string[]]@($item.Jobs); model = $item.Model; stale = [bool]$item.Stale; brief = $briefPath; worktree = $worktree
        })
      $index++
    }
    $result = [ordered]@{ runId = $runId; phase = $Phase; items = $out.ToArray() }
    $text = ConvertTo-Json -InputObject $result -Depth 10 -Compress
    Set-Content -LiteralPath (Join-Path $runDir "queue-$Phase.json") -Value $text -Encoding utf8NoBOM
  } catch {
    Write-Error -Message (Protect-ApText "autopilot queue: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  if ($Json) { Write-Host $text }
  else {
    foreach ($i in $out) { Write-Host ('{0,3}  {1}#{2}  {3}  {4}' -f $i.index, $i.repo, $i.number, $i.kind, ($i.jobs -join ',')) }
    if (-not $out.Count) { Write-Host 'The queue is empty.' }
  }
  0
}
