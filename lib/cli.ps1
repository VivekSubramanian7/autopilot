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
  if ($Command -eq 'queue') { return Invoke-ApCliQueue -Arguments $Arguments }
  Write-Host "autopilot: '$Command' isn't wired up yet (arguments: $($Arguments -join ' '))"
  return 1
}
