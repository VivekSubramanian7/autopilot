#Requires -Version 7.4
# `autopilot sandbox build --item <run-id>/<index>` and `autopilot sandbox run --item <run-id>/<index> -- setup|test|build|<argv...>`.
# The agent names an item, never a path or a docker flag. Exit codes: the container's own code; 1 usage or unknown item or an empty
# config command; 2 docker or other failure; 5 the worktree is unsafe or unverifiable; 6 no sandbox for this repo; 124 timeout.
# Every exit of autopilot's own writes an 'autopilot sandbox:' line to stderr, so workers can tell it from the container's code.

# After a timeout the docker CLI is dead but its container may not be: find it by its labels and remove it.
function Remove-SbContainers([string]$ItemId, [string]$Folder, [hashtable]$DockerEnv) {
  $ps = Invoke-ApExternal -Name 'docker' -Arguments @('ps', '-aq', '--filter', "label=autopilot.item=$ItemId", '--filter', "label=autopilot.worktree=$Folder") -Environment $DockerEnv
  if ($ps.ExitCode -ne 0) { throw "docker ps exited $($ps.ExitCode): $(([string]$ps.StdErr).Trim())" }
  $ids = [string[]]@(([string]$ps.StdOut) -split '\s+' | Where-Object { $_ })
  if (-not $ids.Count) { return }
  $rm = Invoke-ApExternal -Name 'docker' -Arguments (@('rm', '-f') + $ids) -Environment $DockerEnv
  if ($rm.ExitCode -ne 0) { throw "docker rm exited $($rm.ExitCode): $(([string]$rm.StdErr).Trim())" }
}

function Invoke-ApSandboxCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param(
    [Parameter(Mandatory)][ValidateSet('build', 'run')][string]$Action,
    [Parameter(Mandatory)][string]$Item,
    [string[]]$Command = @()
  )
  $fail = { param([string]$Msg) Write-Error (Protect-ApText "autopilot sandbox: $Msg") -ErrorAction Continue }
  try {
    if ($Item -cnotmatch '^(?<run>[^/]+)/(?<index>\d+)$') { & $fail "--item must be <run-id>/<index>, got '$Item'."; return 1 }
    $runId = $Matches['run']
    $index = [int]$Matches['index']
    $q = try { Get-WtQueueItem -RunId $runId -Index $index } catch [System.Management.Automation.RuntimeException] {
      if ($_.FullyQualifiedErrorId -ne 'ApStateError') { throw }
      & $fail $_.Exception.Message
      return 1
    }
    $config = Read-ApCommandConfig
    $repo = [string]$q['repo']
    $sandbox = (Get-ApRepoConfig -Config $config -Repo $repo)['sandbox']

    $phase = 'build'
    if ($Action -eq 'run') {
      if (@($Command).Count -eq 0) { & $fail 'run needs a command after --.'; return 1 }
      $phase = if (@($Command).Count -eq 1 -and $Command[0] -cin 'setup', 'test', 'build') { $Command[0] } else { 'cmd' }
      if ($phase -ne 'cmd' -and [string]::IsNullOrWhiteSpace([string]$sandbox[$phase])) { & $fail "sandbox.$phase is empty in the config; nothing to run."; return 1 }
    }

    $full = @{ Repo = $repo; Kind = [string]$q['kind']; Number = [int]$q['number']; StoryId = $q['storyId']; Index = $index; HeadRef = [string]$q['branch'] }
    $folder = Get-ApItemFolder -Item $full -Config $config -RunId $runId
    $expected = Get-ApWorktreePath -Workspace ([string]$config['workspace']) -Repo $repo -Branch $folder
    $worktree = Test-ApSandboxWorktree -Workspace ([string]$config['workspace']) -Repo $repo -Worktree ([string]$q['worktree']) -Expected $expected

    $image = Invoke-ApSandboxBuild -Repo $repo -WorktreePath $worktree
    if ($Action -eq 'build') { Write-Host $image; return 0 }

    $dockerEnv = [hashtable](Get-ApDockerContext).Env   # spike: M6
    $dockerArgs = Get-ApSandboxRunArgs -Item "$runId/$index" -Repo $repo -WorktreePath $worktree -Image $image -Phase $phase -Command $Command -Sandbox $sandbox
    $log = Join-Path (Join-Path (Get-ApPaths).Runs $runId) "sandbox-$index-$phase.log"
    $r = Invoke-ApExternalStreaming -Name 'docker' -Arguments $dockerArgs -Environment $dockerEnv -TailLines 200 -LogPath $log `
      -Timeout (ConvertFrom-ApDuration ([string]$sandbox['timeout']))
    if ($r.TimedOut) {
      & $fail "timed out after $([string]$sandbox['timeout']) (sandbox.timeout); the command was stopped."
      try { Remove-SbContainers "$runId/$index" ([IO.Path]::GetFileName($worktree)) $dockerEnv }
      catch { & $fail "timed out, and the container could not be removed: $($_.Exception.Message)" }
      return 124
    }
    [int]$r.ExitCode
  } catch {
    switch ($_.FullyQualifiedErrorId) {
      'ApNoSandbox' { & $fail "No sandbox for this repo: rely on CI. ($($_.Exception.Message))"; return 6 }
      'ApSandboxUnsafe' { & $fail $_.Exception.Message; return 5 }
      'ApWorktreeError' { & $fail $_.Exception.Message; return 5 }
      default { & $fail $_.Exception.Message; return 2 }
    }
  }
}
