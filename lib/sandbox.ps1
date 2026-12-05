#Requires -Version 7.4
# Task 7C: the Docker sandbox. Get-ApSandboxRunArgs is the only place a `docker run` argument list is built. It is pure: the same
# inputs always give the same list, so the golden files pin it. Nothing here reaches Docker except Invoke-ApSandboxBuild.

$script:SbLockfiles = @('package-lock.json', 'pnpm-lock.yaml', 'yarn.lock', 'poetry.lock', 'Cargo.lock', 'go.sum', 'Gemfile.lock')
$script:SbImageRef = '^[A-Za-z0-9][A-Za-z0-9._/:@-]*$'   # never starts with '-', so it cannot be read as a docker flag

function New-SbError([string]$Id, [string]$Message) { New-ApError -Id $Id -Message $Message }

function Assert-SbRepo([string]$Repo) {
  if ($Repo -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw (New-SbError 'ApSandboxUnsafe' "'$Repo' is not an owner/name repo.") }
}

function Assert-SbImage([string]$Image) {
  if ($Image -cnotmatch $script:SbImageRef) { throw (New-SbError 'ApSandboxUnsafe' "'$Image' is not a plain image reference.") }
}

function Get-SbCacheVolume([string]$Repo) { "autopilot-cache-$($Repo -replace '/', '__')" }

# A path goes into `-v src:dst` and `--mount k=v,k=v`, so it must not carry the separators of either syntax.
function Assert-SbMountPath([string]$Path) {
  $rest = $Path -replace '^[A-Za-z]:(?=[\\/])', ''   # a Windows drive letter is the one colon allowed
  if (-not [IO.Path]::IsPathRooted($Path) -or $rest -cmatch '[:,"\x00-\x1f]') {
    throw (New-SbError 'ApSandboxUnsafe' "Refusing to mount '$Path': it must be an absolute path without , : or quote characters.")
  }
}

# Throws unless the real path of a would-be mount is outside the clone's git data: not the clone itself, not a parent of it,
# not <clone>/.git or anything in it. (The worktree itself lives in <clone>/.wt/, which is fine.)
function Assert-SbOutsideClone([string]$Real, [string]$Clone) {
  $sep = [string][IO.Path]::DirectorySeparatorChar
  $cmp = if ($sep -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  $r = $Real.TrimEnd('/', '\')
  $c = $Clone.TrimEnd('/', '\')
  $git = $c + $sep + '.git'
  $bad = $r.Equals($c, $cmp) -or ($c + $sep).StartsWith($r + $sep, $cmp) -or $r.Equals($git, $cmp) -or $r.StartsWith($git + $sep, $cmp)
  if ($bad) { throw (New-SbError 'ApSandboxUnsafe' "Refusing '$Real': it is, contains or lies inside the clone's git data ($Clone).") }
}

# Sandboxed code can plant anything in the worktree (a FIFO, a link to /dev/zero), and the host reads some of these files. A file is
# read only when lstat says it is a plain file (no link, FIFO, device or socket) of at most 50 MB. Returns $null if fine, else why not.
function Get-SbFileProblem([string]$Path) {
  $i = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if (-not $i) { return 'it does not exist' }
  if ($i.LinkTarget) { return 'it is a symbolic link' }
  if ($i.PSIsContainer) { return 'it is a folder' }
  $st = $i.PSObject.Properties['UnixStat']
  if ($st -and ([int]$st.Value.Mode -band 0xF000) -ne 0x8000) { return "it is not a regular file ($($st.Value.ItemType))" }
  if ($i.Length -gt 50MB) { return 'it is larger than 50 MB' }
  $null
}

function Read-SbFileBytes([string]$Path) {
  $why = Get-SbFileProblem $Path
  if ($why) { throw (New-SbError 'ApSandboxUnsafe' "Refusing to read '$Path': $why.") }
  [IO.File]::ReadAllBytes($Path)
}

# ---- what to run in ----

# @{ Kind = 'dockerfile'|'image'|'none'; Path; Image; Reason }. Every file read must really lie inside the worktree.
function Get-ApSandboxSource {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$WorktreePath)
  $sep = [string][IO.Path]::DirectorySeparatorChar
  $none = { param($why) @{ Kind = 'none'; Path = $null; Image = $null; Reason = $why } }
  $realRoot = try { Resolve-ApPathManual $WorktreePath } catch { return (& $none "the worktree '$WorktreePath' cannot be resolved") }
  $inside = {
    param($file)
    $real = try { Resolve-ApPathManual $file } catch { return $false }
    $real.StartsWith($realRoot.TrimEnd('/', '\') + $sep, [StringComparison]::Ordinal) -and -not (Get-SbFileProblem $file)
  }
  $own = Join-Path $WorktreePath '.autopilot/Dockerfile'
  if (Get-Item -LiteralPath $own -Force -ErrorAction SilentlyContinue) {
    if (& $inside $own) { return @{ Kind = 'dockerfile'; Path = $own; Image = $null; Reason = $null } }
    return (& $none '.autopilot/Dockerfile is not a plain file (no link, FIFO or device, at most 50 MB) inside the worktree')
  }
  $dcFile = Join-Path $WorktreePath '.devcontainer/devcontainer.json'
  if (-not (Get-Item -LiteralPath $dcFile -Force -ErrorAction SilentlyContinue)) { return (& $none 'no .autopilot/Dockerfile and no .devcontainer/devcontainer.json') }
  if (-not (& $inside $dcFile)) { return (& $none 'devcontainer.json is not a plain file inside the worktree') }
  $dc = try { [Text.Encoding]::UTF8.GetString((Read-SbFileBytes $dcFile)) | ConvertFrom-Json -AsHashtable } catch { return (& $none 'devcontainer.json could not be parsed') }
  if ($dc -isnot [System.Collections.IDictionary]) { return (& $none 'devcontainer.json is not an object') }
  $build = $dc['build']
  if ($build -is [System.Collections.IDictionary] -and $build['dockerfile'] -is [string] -and $build['dockerfile']) {
    $file = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $dcFile) ([string]$build['dockerfile'])))
    if (& $inside $file) { return @{ Kind = 'dockerfile'; Path = $file; Image = $null; Reason = $null } }
    return (& $none "devcontainer build.dockerfile '$($build['dockerfile'])' is not a plain file inside the worktree")
  }
  if ($dc['image'] -is [string] -and $dc['image']) {
    if ($dc['image'] -cmatch $script:SbImageRef) { return @{ Kind = 'image'; Path = $null; Image = [string]$dc['image']; Reason = $null } }
    return (& $none "devcontainer image '$($dc['image'])' is not a plain image reference")
  }
  & $none 'the devcontainer uses features or compose, which the sandbox does not run'
}

# autopilot/<owner>__<repo>:<12 hex of SHA-256 over the Dockerfile and every lockfile present>; names are lowercased.
function Get-ApSandboxImageTag {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$WorktreePath)
  Assert-SbRepo $Repo
  $src = Get-ApSandboxSource -WorktreePath $WorktreePath
  if ($src.Kind -ne 'dockerfile') { throw (New-SbError 'ApSandboxUnsafe' "Only a Dockerfile source has an image tag (this one is '$($src.Kind)').") }
  $files = [System.Collections.Generic.List[object]]::new()
  $files.Add(@{ Name = 'Dockerfile'; Path = $src.Path })
  $names = @($script:SbLockfiles) + @(Get-ChildItem -LiteralPath $WorktreePath -Force -Filter 'requirements*.txt' | Where-Object { -not $_.PSIsContainer } | ForEach-Object Name)
  foreach ($n in ($names | Sort-Object -Unique)) {
    $f = Join-Path $WorktreePath $n
    if (Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue) { $files.Add(@{ Name = $n; Path = $f }) }   # read below; a bad one is refused
  }
  $hash = [System.Security.Cryptography.IncrementalHash]::CreateHash([System.Security.Cryptography.HashAlgorithmName]::SHA256)
  try {
    foreach ($f in $files) {
      $hash.AppendData([Text.Encoding]::UTF8.GetBytes("$($f.Name)`n"))
      $hash.AppendData((Read-SbFileBytes $f.Path))
    }
    $hex = [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant().Substring(0, 12)
  } finally { $hash.Dispose() }
  "autopilot/$($Repo.ToLowerInvariant() -replace '/', '__'):$hex"
}

# ---- argument lists ----

# The one-off run that makes the cache volume writable for uid 1000: no host mount, no socket, no network.
function Get-ApSandboxChownArgs {
  [CmdletBinding()]
  [OutputType([string[]])]
  param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Image)
  Assert-SbRepo $Repo
  Assert-SbImage $Image
  # Root with only CAP_CHOWN, and chown as the entrypoint so the image's own entrypoint cannot run; spike: M6
  [string[]]@('run', '--rm', '--network', 'none', '--user', '0:0', '--cap-drop', 'ALL', '--cap-add', 'CHOWN', '--security-opt', 'no-new-privileges',
    '--entrypoint', 'chown', '-v', "$(Get-SbCacheVolume $Repo):/cache", $Image, '1000:1000', '/cache')
}

function Get-ApSandboxRunArgs {
  [CmdletBinding()]
  [OutputType([string[]])]
  param(
    [Parameter(Mandatory)][string]$Item,
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][string]$WorktreePath,
    [Parameter(Mandatory)][string]$Image,
    [Parameter(Mandatory)][ValidateSet('setup', 'test', 'build', 'cmd')][string]$Phase,
    [string[]]$Command = @(),
    [Parameter(Mandatory)][System.Collections.IDictionary]$Sandbox
  )
  if ($Item -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*/\d+$') { throw (New-SbError 'ApSandboxUnsafe' "'$Item' is not a <run-id>/<index> item id.") }
  Assert-SbRepo $Repo
  Assert-SbImage $Image
  Assert-SbMountPath $WorktreePath
  $wt = $WorktreePath.TrimEnd('/', '\')
  $folder = [IO.Path]::GetFileName($wt)

  $tail = if ($Phase -eq 'cmd') {
    if (@($Command).Count -eq 0) { throw (New-SbError 'ApSandboxUnsafe' 'A cmd run needs a command.') }
    [string[]]@($Command)
  } else {
    $text = [string]$Sandbox[$Phase]
    if ([string]::IsNullOrWhiteSpace($text)) { throw (New-SbError 'ApSandboxError' "sandbox.$Phase is empty in the config.") }
    [string[]]@('sh', '-c', $text)
  }
  $inv = [cultureinfo]::InvariantCulture
  $limits = @(
    '--cpus', ([double]$Sandbox['cpus']).ToString($inv), '--memory', [string]$Sandbox['memory'], '--memory-swap', [string]$Sandbox['memory'],
    '--pids-limit', ([int]$Sandbox['pids']).ToString($inv))
  # setup alone gets the default bridge; spike: M6 (Colima's network)
  $network = if ($Phase -eq 'setup') { @() } else { @('--network', 'none') }
  $a = @(
    'run', '--rm', '--init',
    '--label', "autopilot.item=$Item", '--label', "autopilot.worktree=$folder", '--label', "autopilot.repo=$Repo",
    '--user', '1000:1000', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--read-only', '--tmpfs', '/tmp:rw,exec,size=1g'
  ) + $limits + $network + @(
    '-v', "${wt}:/work",
    '--mount', "type=bind,src=$wt/.git,dst=/work/.git,readonly",   # the gitdir pointer host git relies on stays read-only
    '-v', "$(Get-SbCacheVolume $Repo):/cache",
    '-e', 'HOME=/tmp', '-e', 'npm_config_cache=/cache/npm', '-e', 'PIP_CACHE_DIR=/cache/pip',
    '-w', '/work', $Image
  ) + $tail
  [string[]]$a
}

# ---- building ----

function Test-SbDockerObject([string[]]$DockerArgs, [hashtable]$Env_) {
  (Invoke-ApExternal -Name 'docker' -Arguments $DockerArgs -Environment $Env_).ExitCode -eq 0
}

# Makes sure the image and the cache volume exist; returns the image to run. Throws ApNoSandbox when there is nothing to run in.
function Invoke-ApSandboxBuild {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$WorktreePath)
  Assert-SbRepo $Repo
  $config = Read-ApCommandConfig
  $sandbox = (Get-ApRepoConfig -Config $config -Repo $Repo)['sandbox']
  $dockerEnv = [hashtable](Get-ApDockerContext).Env   # spike: M6 (how the Colima host is reached)
  $setting = [string]$sandbox['image']
  if ($setting -ceq 'none') { throw (New-SbError 'ApNoSandbox' 'sandbox.image is none.') }

  $source = $null
  if ($setting -cne 'auto') { $image = $setting }
  else {
    $source = Get-ApSandboxSource -WorktreePath $WorktreePath
    if ($source.Kind -eq 'none') { throw (New-SbError 'ApNoSandbox' $source.Reason) }
    $image = if ($source.Kind -eq 'image') { $source.Image } else { Get-ApSandboxImageTag -Repo $Repo -WorktreePath $WorktreePath }
  }
  Assert-SbImage $image

  if ($source -and $source.Kind -eq 'dockerfile' -and -not (Test-SbDockerObject @('image', 'inspect', $image) $dockerEnv)) {
    $log = Join-Path (Get-ApPaths).Logs "sandbox-build-$($Repo -replace '/', '__').log"
    $r = Invoke-ApExternalStreaming -Name 'docker' -Arguments @('build', '-t', $image, '-f', $source.Path, $WorktreePath) -Environment $dockerEnv `
      -Timeout (ConvertFrom-ApDuration ([string]$sandbox['timeout'])) -LogPath $log -TailLines 50
    if ($r.ExitCode -ne 0) {
      $why = if ($r.TimedOut) { 'timed out' } else { "exited $($r.ExitCode)" }
      throw (New-SbError 'ApExternalError' (Protect-ApText "docker build of $image $why (log: $log)"))
    }
  }
  $volume = Get-SbCacheVolume $Repo
  if (-not (Test-SbDockerObject @('volume', 'inspect', $volume) $dockerEnv)) {
    $log = Join-Path (Get-ApPaths).Logs "sandbox-chown-$($Repo -replace '/', '__').log"
    $r = Invoke-ApExternalStreaming -Name 'docker' -Arguments (Get-ApSandboxChownArgs -Repo $Repo -Image $image) -Environment $dockerEnv `
      -Timeout (ConvertFrom-ApDuration ([string]$sandbox['timeout'])) -LogPath $log -TailLines 20
    if ($r.ExitCode -ne 0) {
      # The volume now exists but is not writable by uid 1000, and the next `volume inspect` would say it is fine: remove it.
      $rm = Invoke-ApExternal -Name 'docker' -Arguments @('volume', 'rm', '-f', $volume) -Environment $dockerEnv
      $why = if ($r.TimedOut) { 'timed out' } else { "exited $($r.ExitCode)" }
      $rmNote = if ($rm.ExitCode -ne 0) { "; removing the volume also failed: $(([string]$rm.StdErr).Trim())" } else { '; the volume was removed so the next run retries' }
      throw (New-SbError 'ApExternalError' (Protect-ApText "making the cache volume $volume writable $why (log: $log)$rmNote"))
    }
  }
  $image
}

# ---- trusting a worktree ----

# Returns the real path of the item's worktree, or throws ApSandboxUnsafe. The sandbox mounts this folder read-write, so the clone's
# git data (config, worktrees/<name>, objects, refs) must never be reachable through it. Below the workspace nothing may be a
# symlink or junction: not <clone>, not .wt, not the worktree. (The workspace's own parents are the owner's choice and are resolved.)
function Test-ApSandboxWorktree {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][string]$Workspace,
    [Parameter(Mandatory)][string]$Repo,
    [AllowEmptyString()][string]$Worktree,
    [Parameter(Mandatory)][string]$Expected
  )
  $unsafe = { param($why) throw (New-SbError 'ApSandboxUnsafe' "The worktree is not safe to mount: $why.") }
  $sep = [string][IO.Path]::DirectorySeparatorChar
  $cmp = if ($sep -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  Assert-SbRepo $Repo
  $cloneName = $Repo -replace '/', '__'
  $leaf = [IO.Path]::GetFileName($Expected.TrimEnd('/', '\'))
  $shape = Join-Path (Join-Path (Join-Path $Workspace $cloneName) '.wt') $leaf
  if (-not $Expected.Equals($shape, $cmp)) { & $unsafe "'$Expected' is not <workspace>/$cloneName/.wt/<folder>" }
  if (-not $Worktree.Equals($Expected, $cmp)) { & $unsafe "'$Worktree' is not the expected path '$Expected'" }

  $realWs = try { Resolve-ApPathManual $Workspace } catch { & $unsafe "the workspace '$Workspace' cannot be resolved" }
  $cur = $realWs
  foreach ($part in $cloneName, '.wt', $leaf) {
    $cur = Join-Path $cur $part
    $info = Get-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue
    if (-not $info) { & $unsafe "'$cur' does not exist" }
    if ($info.LinkTarget) { & $unsafe "'$cur' is a symbolic link or junction" }
    if (-not $info.PSIsContainer) { & $unsafe "'$cur' is not a folder" }
  }
  $real = try { Resolve-ApPathManual $Worktree } catch { & $unsafe "'$Worktree' cannot be resolved" }
  if (-not $real.Equals($cur, $cmp)) { & $unsafe "it resolves to '$real', not '$cur'" }
  Assert-SbOutsideClone -Real $real -Clone (Join-Path $realWs $cloneName)

  $dotGit = Get-Item -LiteralPath (Join-Path $real '.git') -Force -ErrorAction SilentlyContinue
  if (-not $dotGit -or $dotGit.PSIsContainer -or $dotGit.LinkTarget) { & $unsafe "'$real/.git' must be a plain file (the gitdir pointer)" }
  $real
}
