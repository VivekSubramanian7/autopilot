#Requires -Version 7.4
$ApCommands = [ordered]@{
  setup    = 'Interactive first-time setup (idempotent).'
  apply    = 'Apply config changes: labels, schedule, generated files.'
  doctor   = 'Check the whole installation and report problems.'
  test     = 'Run a dry run against a repo and report what would happen.'
  run      = 'Run one scheduled pass: plan phase and work phase.'
  resume   = 'Clear the paused state so scheduled runs start again.'
  queue    = 'Print the snapshot queue as JSON.'
  lock     = 'Acquire, release or inspect the single-run lock.'
  plan     = 'Parse and validate a planner plan comment.'
  scope    = 'Compare a PR''s changed files with its story''s touch set.'
  sweep    = 'Close issues whose stories are all merged.'
  worktree = 'Prepare, resolve or remove a queue item''s git worktree.'
  sandbox  = 'Build the sandbox image or run a command in it.'
  post     = 'Post a comment, PR, review or reply from a file in the bodies folder.'
  push     = 'Push a work item''s worktree to its own branch (never forced).'
  label    = 'Add or remove agent labels, request reviewers, mark a PR ready.'
  read     = 'Read an issue, PR, diff, files or review comments from GitHub.'
  merge    = 'Merge a PR the merge rules allow (only when merge is allowed).'
  map      = 'Build or refresh the knowledge map for a repo.'
  state    = 'Show or edit the run state.'
  help     = 'Show this list.'
}

function Invoke-ApCliQueue {
  param([string[]]$Arguments)
  $queueArgs = @{}
  for ($i = 0; $i -lt $Arguments.Count; $i++) {
    switch ($Arguments[$i]) {
      '--json' { $queueArgs.Json = $true }
      '--phase' {
        $i++
        if ($i -ge $Arguments.Count -or $Arguments[$i] -cnotin 'plan', 'work') { Write-Error 'autopilot queue: --phase needs plan or work.' -ErrorAction Continue; return 1 }
        $queueArgs.Phase = $Arguments[$i]
      }
      default { Write-Error "autopilot queue: unknown argument '$($Arguments[$i])'. Usage: autopilot queue [--json] [--phase plan|work]" -ErrorAction Continue; return 1 }
    }
  }
  Invoke-ApQueueCommand @queueArgs
}

# Runs one command with --name value options; usage problems exit 1.
function Invoke-ApCliWithOptions([string]$Command, [string[]]$Arguments, [string[]]$Required, [string[]]$Optional, [scriptblock]$Run) {
  $usage = "Usage: autopilot $Command " + ((@($Required | ForEach-Object { "--$_ <$_>" }) + @($Optional | ForEach-Object { "[--$_ <$_>]" })) -join ' ')
  $parsed = ConvertFrom-ApCliOptions $Arguments (@($Required) + @($Optional))
  $missing = @($Required | Where-Object { -not $parsed.Options.Contains($_) })
  if ($parsed.Error -or $missing.Count) {
    $why = if ($parsed.Error) { $parsed.Error } else { "--$($missing[0]) is required" }
    Write-Error "autopilot ${Command}: $why. $usage" -ErrorAction Continue
    return 1
  }
  & $Run $parsed.Options
}

function Invoke-ApCliPlan([string[]]$Arguments) {
  if ($Arguments.Count -eq 0 -or $Arguments[0] -cne 'validate') { Write-Error 'autopilot plan: usage: autopilot plan validate --repo <repo> --file <path>' -ErrorAction Continue; return 1 }
  Invoke-ApCliWithOptions 'plan validate' @($Arguments | Select-Object -Skip 1) @('repo', 'file') @() { param($o) Invoke-ApPlanValidateCommand -Repo $o.repo -File $o.file }
}

function Invoke-ApCliScope([string[]]$Arguments) {
  Invoke-ApCliWithOptions 'scope' $Arguments @('repo', 'pr') @() {
    param($o)
    $n = 0
    if (-not [int]::TryParse($o.pr, [ref]$n) -or $n -lt 1) { Write-Error 'autopilot scope: --pr must be a PR number.' -ErrorAction Continue; return 1 }
    Invoke-ApScopeCommand -Repo $o.repo -Pr $n
  }
}

function Invoke-ApCliSweep([string[]]$Arguments) {
  Invoke-ApCliWithOptions 'sweep' $Arguments @() @('repo') { param($o) Invoke-ApSweepCommand -Repo ([string]$o.repo) }
}

function Invoke-ApCliWorktree([string[]]$Arguments) {
  if ($Arguments.Count -eq 0 -or $Arguments[0] -cne 'prepare') { Write-Error 'autopilot worktree: usage: autopilot worktree prepare --item <run-id>/<index>' -ErrorAction Continue; return 1 }
  Invoke-ApCliWithOptions 'worktree prepare' @($Arguments | Select-Object -Skip 1) @('item') @() { param($o) Invoke-ApWorktreePrepareCommand -Item $o.item }
}

function Invoke-ApCliSandbox([string[]]$Arguments) {
  $usage = 'usage: autopilot sandbox build --item <run-id>/<index> | autopilot sandbox run --item <run-id>/<index> -- setup|test|build|<command...>'
  if ($Arguments.Count -eq 0 -or $Arguments[0] -cnotin 'build', 'run') { Write-Error "autopilot sandbox: $usage" -ErrorAction Continue; return 1 }
  $action = $Arguments[0]
  $rest = [string[]]@($Arguments | Select-Object -Skip 1)
  $dash = [array]::IndexOf($rest, '--')
  if (($action -eq 'build') -eq ($dash -ge 0)) { Write-Error "autopilot sandbox: $usage" -ErrorAction Continue; return 1 }   # run needs --, build must not have it
  $before = if ($dash -ge 0) { [string[]]@($rest | Select-Object -First $dash) } else { $rest }
  $argv = if ($dash -ge 0) { [string[]]@($rest | Select-Object -Skip ($dash + 1)) } else { [string[]]@() }
  if ($action -eq 'run' -and $argv.Count -eq 0) { Write-Error "autopilot sandbox: $usage" -ErrorAction Continue; return 1 }
  $parsed = ConvertFrom-ApCliOptions $before @('item')
  if ($parsed.Error -or -not $parsed.Options.Contains('item')) {
    $why = if ($parsed.Error) { $parsed.Error } else { '--item is required' }
    Write-Error "autopilot sandbox: ${action}: $why. $usage" -ErrorAction Continue
    return 1
  }
  Invoke-ApSandboxCommand -Action $action -Item $parsed.Options.item -Command $argv
}

function Invoke-ApCliPost([string[]]$Arguments) {
  # --draft is the one flag without a value; --comment-id is spelled with a dash, which the option parser's names don't allow.
  $rest = [System.Collections.Generic.List[string]]::new()
  $draft = $false
  for ($i = 0; $i -lt $Arguments.Count; $i++) {
    if ($Arguments[$i] -ceq '--draft') { $draft = $true; continue }
    $rest.Add($(if ($Arguments[$i] -ceq '--comment-id') { '--comment_id' } else { $Arguments[$i] }))
    if ($i + 1 -lt $Arguments.Count) { $i++; $rest.Add($Arguments[$i]) }
  }
  Invoke-ApCliWithOptions 'post' $rest.ToArray() @('repo', 'kind', 'file') @('target', 'base', 'head', 'title', 'comment_id', 'item') {
    param($o)
    Invoke-ApPostCommand -Repo $o.repo -Kind $o.kind -File $o.file -Target ([string]$o.target) -Base ([string]$o.base) -Head ([string]$o.head) `
      -Title ([string]$o.title) -CommentId ([string]$o.comment_id) -Item ([string]$o.item) -Draft:$draft
  }
}

function Invoke-ApCliLock([string[]]$Arguments) {
  if ($Arguments.Count -ne 1 -or $Arguments[0] -cnotin 'acquire', 'release') { Write-Error 'autopilot lock: usage: autopilot lock acquire|release' -ErrorAction Continue; return 1 }
  Invoke-ApLockCommand -Action $Arguments[0]
}

function Invoke-ApCliMap([string[]]$Arguments) {
  $usage = 'usage: autopilot map <owner/repo> [--refresh]'
  $refresh = @($Arguments | Where-Object { $_ -ceq '--refresh' }).Count
  $rest = @($Arguments | Where-Object { $_ -cne '--refresh' })
  if ($refresh -gt 1 -or $rest.Count -ne 1 -or $rest[0].StartsWith('-')) {
    Write-Error "autopilot map: $usage (got: $($Arguments -join ' '))" -ErrorAction Continue
    return 1
  }
  Invoke-ApMap -Repo $rest[0] -Refresh:([bool]$refresh)
}

function Invoke-ApCli {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Command,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Arguments
  )
  if ($Command -eq 'help' -or -not $ApCommands.Contains($Command)) {
    if ($Command -ne 'help') { Write-Host "autopilot: unknown command '$Command'" }
    Write-Host 'usage: autopilot <command> [arguments]'
    foreach ($k in $ApCommands.Keys) { Write-Host ('  {0,-9}{1}' -f $k, $ApCommands[$k]) }
    return $(if ($Command -eq 'help') { 0 } else { 1 })
  }
  if ($Command -eq 'setup') {
    if ($Arguments.Count -eq 0) { return Invoke-ApSetup }
    Write-Error 'autopilot setup: usage: autopilot setup' -ErrorAction Continue
    return 1
  }
  if ($Command -eq 'apply') {
    if ($Arguments.Count -eq 0) { return Invoke-ApApply }
    if ($Arguments.Count -eq 1 -and $Arguments[0] -ceq '--yes') { return Invoke-ApApply -Yes }
    Write-Error 'autopilot apply: usage: autopilot apply [--yes]' -ErrorAction Continue
    return 1
  }
  if ($Command -eq 'run') {
    if ($Arguments.Count -eq 0) { return Invoke-ApRun }
    if ($Arguments.Count -eq 1 -and $Arguments[0] -ceq '--force') { return Invoke-ApRun -Force }
    Write-Error 'autopilot run: usage: autopilot run [--force]' -ErrorAction Continue
    return 1
  }
  if ($Command -eq 'doctor') {
    if ($Arguments.Count -eq 0) { return Invoke-ApDoctor }
    Write-Error 'autopilot doctor: usage: autopilot doctor' -ErrorAction Continue
    return 1
  }
  if ($Command -eq 'resume') {
    if ($Arguments.Count -eq 0) { return Invoke-ApResume }
    Write-Error 'autopilot resume: usage: autopilot resume' -ErrorAction Continue
    return 1
  }
  if ($Command -eq 'test') { return Invoke-ApCliWithOptions 'test' $Arguments @() @('repo') { param($o) Invoke-ApTest -Repo ([string]$o.repo) } }
  if ($Command -eq 'state') { return Invoke-ApStateCommand -Arguments $Arguments }
  if ($Command -eq 'queue') { return Invoke-ApCliQueue -Arguments $Arguments }
  if ($Command -eq 'plan') { return Invoke-ApCliPlan -Arguments $Arguments }
  if ($Command -eq 'scope') { return Invoke-ApCliScope -Arguments $Arguments }
  if ($Command -eq 'sweep') { return Invoke-ApCliSweep -Arguments $Arguments }
  if ($Command -eq 'worktree') { return Invoke-ApCliWorktree -Arguments $Arguments }
  if ($Command -eq 'lock') { return Invoke-ApCliLock -Arguments $Arguments }
  if ($Command -eq 'sandbox') { return Invoke-ApCliSandbox -Arguments $Arguments }
  if ($Command -eq 'post') { return Invoke-ApCliPost -Arguments $Arguments }
  if ($Command -eq 'push') { return Invoke-ApCliWithOptions 'push' $Arguments @('item') @() { param($o) Invoke-ApPushCommand -Item $o.item } }
  if ($Command -eq 'map') { return Invoke-ApCliMap -Arguments $Arguments }
  if ($Command -eq 'label') { return Invoke-ApLabelCommand -Arguments $Arguments }
  if ($Command -eq 'read') { return Invoke-ApReadCommand -Arguments $Arguments }
  if ($Command -eq 'merge') { return Invoke-ApCliWithOptions 'merge' $Arguments @('repo', 'pr') @() { param($o) Invoke-ApMergeCommand -Repo $o.repo -Pr $o.pr } }
  Write-Host "autopilot: '$Command' isn't wired up yet (arguments: $($Arguments -join ' '))"
  return 1
}
