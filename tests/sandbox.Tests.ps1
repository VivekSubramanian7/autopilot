BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:golden = Join-Path $PSScriptRoot 'golden'
  $script:img = 'autopilot/owner__my-app:0123456789ab'
  $script:wt = '/ws/Owner__My-App/.wt/agent-issue-12-s1'
  $script:clone = '/ws/Owner__My-App'
  $script:sb = @{ cpus = 2; memory = '4g'; pids = 2048; setup = 'npm ci'; test = 'npm test'; build = 'npm run build' }
  function script:RunArgs([string]$Phase, [string[]]$Command = @(), $Worktree = $script:wt, $Sandbox = $script:sb) {
    Get-ApSandboxRunArgs -Item 'run1/3' -Repo 'Owner/My-App' -WorktreePath $Worktree -Image $script:img -Phase $Phase -Command $Command -Sandbox $Sandbox
  }
  function script:Golden([string]$Name) { @(Get-Content -LiteralPath (Join-Path $script:golden "sandbox-args-$Name.txt")) }
  # The bind sources of every -v and --mount in an argument list.
  function script:MountSources([string[]]$A) {
    for ($i = 0; $i -lt $A.Count; $i++) {
      if ($A[$i] -ceq '-v') { ($A[$i + 1] -split ':')[0] }
      elseif ($A[$i] -ceq '--mount' -and $A[$i + 1] -match 'src=([^,]+)') { $Matches[1] }
    }
  }
}

Describe 'Get-ApSandboxRunArgs: golden argument lists' {
  It 'setup: default bridge network' { RunArgs 'setup' | Should -Be (Golden 'setup') }
  It 'test: --network none' { RunArgs 'test' | Should -Be (Golden 'test') }
  It 'cmd: the argv as given, after the image, no shell, --network none' {
    RunArgs 'cmd' @('node', '--test', 'test/a.test.js') | Should -Be (Golden 'cmd')
  }
  It 'build runs the build string with --network none' {
    $a = RunArgs 'build'
    $a[-3..-1] | Should -Be @('sh', '-c', 'npm run build')
    $a | Should -Contain 'none'
  }
  It 'cache-volume chown: fixed argument list, no host mount' {
    Get-ApSandboxChownArgs -Repo 'Owner/My-App' -Image $script:img | Should -Be (Golden 'chown')
  }
}

Describe 'Get-ApSandboxRunArgs: invariants (Review Focus 9)' {
  BeforeAll {
    $script:lists = @{
      setup = (RunArgs 'setup'); test = (RunArgs 'test'); build = (RunArgs 'build')
      cmd = (RunArgs 'cmd' @('sh', '-c', 'id')); chown = (Get-ApSandboxChownArgs -Repo 'Owner/My-App' -Image $script:img)
    }
  }
  It 'never carries privileged flags or socket paths (<phase>)' -ForEach @('setup', 'test', 'build', 'cmd', 'chown' | ForEach-Object { @{ phase = $_ } }) {
    $joined = $script:lists[$phase] -join "`n"
    $joined | Should -Not -Match '--privileged'
    $joined | Should -Not -Match 'docker\.sock'
    $joined | Should -Not -Match '/var/run'
    $joined | Should -Not -Match 'colima'
    $joined | Should -Not -Match 'docker_engine'
  }
  It 'has --network none for every phase but setup' {
    foreach ($p in 'test', 'build', 'cmd', 'chown') {
      $a = $script:lists[$p]
      $a[([array]::IndexOf($a, '--network') + 1)] | Should -Be 'none'
    }
    $script:lists['setup'] | Should -Not -Contain '--network'
  }
  It 'mounts only the worktree, its read-only .git and the named cache volume' {
    foreach ($p in 'setup', 'test', 'build', 'cmd') {
      $a = $script:lists[$p]
      @(MountSources $a) | Should -Be @($script:wt, "$($script:wt)/.git", 'autopilot-cache-Owner__My-App')
    }
    $m = $script:lists['test'][([array]::IndexOf($script:lists['test'], '--mount') + 1)]
    $m | Should -Be "type=bind,src=$($script:wt)/.git,dst=/work/.git,readonly"
  }
  It 'never mounts the clone, a parent of it, or anything inside <clone>/.git' {
    foreach ($p in 'setup', 'test', 'build', 'cmd') {
      foreach ($src in (MountSources $script:lists[$p])) {
        if ($src -like 'autopilot-cache-*') { continue }
        $src | Should -Not -Be $script:clone
        $script:clone | Should -Not -BeLike "$src/*"
        $src | Should -Not -Be "$($script:clone)/.git"
        $src | Should -Not -BeLike "$($script:clone)/.git/*"
      }
    }
  }
  It 'labels the container with item, worktree folder and repo' {
    $a = RunArgs 'test'
    $a | Should -Contain 'autopilot.item=run1/3'
    $a | Should -Contain 'autopilot.worktree=agent-issue-12-s1'
    $a | Should -Contain 'autopilot.repo=Owner/My-App'
  }
}

Describe 'Get-ApSandboxRunArgs: hostile inputs' {
  It 'keeps the cmd argv "<text>" as arguments to the container program, after the image' -ForEach @('-v /:/host', '-v C:\:/host', '--privileged', '--network host' | ForEach-Object { @{ text = $_ } }) {
    $argv = @('sh') + ($text -split ' ')
    $a = RunArgs 'cmd' $argv
    $imageAt = [array]::IndexOf($a, $script:img)
    $a[($imageAt + 1)..($a.Count - 1)] | Should -Be $argv
    @($a[0..$imageAt] | Where-Object { $_ -ceq '-v' }).Count | Should -Be 2
    $a[0..$imageAt] | Should -Not -Contain '--privileged'
  }
  It 'runs a config test of "x; docker ps" as one argument to sh -c inside the container' {
    $a = RunArgs 'test' @() $script:wt @{ cpus = 2; memory = '4g'; pids = 2048; test = 'x; docker ps' }
    $a[-3..-1] | Should -Be @('sh', '-c', 'x; docker ps')
    $a | Should -Not -Contain 'docker'
  }
  It 'refuses a worktree path that could inject mount options (case <n>)' -ForEach @('/ws/a,src=/', '/ws/a"b', "/ws/a`nb", '/ws/a:b' | ForEach-Object -Begin { $n = 0 } -Process { @{ n = ++$n; path = $_ } }) {
    { RunArgs 'test' @() $path } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses an empty cmd argv and a relative worktree' {
    { RunArgs 'cmd' @() } | Should -Throw -ErrorId 'ApSandboxUnsafe'
    { RunArgs 'test' @() 'rel/path' } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses an unknown phase and an image that looks like a flag' {
    { RunArgs 'shell' } | Should -Throw
    { Get-ApSandboxRunArgs -Item 'run1/3' -Repo 'Owner/My-App' -WorktreePath $script:wt -Image '--privileged' -Phase 'test' -Command @() -Sandbox $script:sb } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
}

Describe 'Get-ApSandboxSource' {
  BeforeEach { $script:w = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $script:w | Out-Null }
  function script:Put([string]$Rel, [string]$Text) {
    $f = Join-Path $script:w $Rel
    New-Item -ItemType Directory -Path (Split-Path $f) -Force | Out-Null
    Set-Content -LiteralPath $f $Text
  }
  It 'prefers .autopilot/Dockerfile over a devcontainer' {
    Put '.autopilot/Dockerfile' 'FROM node:22'
    Put '.devcontainer/devcontainer.json' '{ "image": "node:20" }'
    $s = Get-ApSandboxSource -WorktreePath $script:w
    $s.Kind | Should -Be 'dockerfile'
    $s.Path | Should -Be (Join-Path $script:w '.autopilot/Dockerfile')
  }
  It 'a devcontainer with an image is run as it is (no build)' {
    Put '.devcontainer/devcontainer.json' "{ // the image`n  `"image`": `"mcr.microsoft.com/devcontainers/base:ubuntu`" }"
    $s = Get-ApSandboxSource -WorktreePath $script:w
    $s.Kind | Should -Be 'image'
    $s.Image | Should -Be 'mcr.microsoft.com/devcontainers/base:ubuntu'
  }
  It 'a devcontainer with build.dockerfile builds that file (relative to .devcontainer)' {
    Put '.devcontainer/devcontainer.json' '{ "build": { "dockerfile": "Dockerfile.dev" } }'
    Put '.devcontainer/Dockerfile.dev' 'FROM node:22'
    $s = Get-ApSandboxSource -WorktreePath $script:w
    $s.Kind | Should -Be 'dockerfile'
    $s.Path | Should -Be (Join-Path $script:w '.devcontainer/Dockerfile.dev')
  }
  It 'a devcontainer with only features, compose or nothing usable is none, with a reason (case <n>)' -ForEach @(
    '{ "features": { "ghcr.io/devcontainers/features/node:1": {} } }', '{ "dockerComposeFile": "c.yml", "service": "app" }',
    '{ "image": "--privileged" }', '{ "build": { "dockerfile": "../../etc/passwd" } }', 'not json' | ForEach-Object -Begin { $n = 0 } -Process { @{ n = ++$n; json = $_ } }) {
    Put '.devcontainer/devcontainer.json' $json
    $s = Get-ApSandboxSource -WorktreePath $script:w
    $s.Kind | Should -Be 'none'
    $s.Reason | Should -Not -BeNullOrEmpty
  }
  It 'is none for a repo with neither' { (Get-ApSandboxSource -WorktreePath $script:w).Kind | Should -Be 'none' }
  It 'does not follow a Dockerfile symlink' -Skip:($IsWindows) {
    New-Item -ItemType Directory -Path (Join-Path $script:w '.autopilot') | Out-Null
    New-Item -ItemType SymbolicLink -Path (Join-Path $script:w '.autopilot/Dockerfile') -Target '/etc/hosts' | Out-Null
    (Get-ApSandboxSource -WorktreePath $script:w).Kind | Should -Be 'none'
  }
}

Describe 'Get-ApSandboxImageTag' {
  BeforeEach {
    $script:w = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $script:w '.autopilot'), (Join-Path $script:w 'src') | Out-Null
    Set-Content (Join-Path $script:w '.autopilot/Dockerfile') 'FROM node:22'
    Set-Content (Join-Path $script:w 'package-lock.json') '{"v":1}'
  }
  It 'is autopilot/owner__repo (lowercased) : 12 hex digits' {
    Get-ApSandboxImageTag -Repo 'Owner/My-App' -WorktreePath $script:w | Should -Match '^autopilot/owner__my-app:[0-9a-f]{12}$'
  }
  It 'changes when a lockfile or the Dockerfile changes, not when src/ changes' {
    $t0 = Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $script:w
    Set-Content (Join-Path $script:w 'src/index.js') 'console.log(1)'
    Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $script:w | Should -Be $t0
    Set-Content (Join-Path $script:w 'package-lock.json') '{"v":2}'
    $t1 = Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $script:w
    $t1 | Should -Not -Be $t0
    Set-Content (Join-Path $script:w '.autopilot/Dockerfile') 'FROM node:24'
    Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $script:w | Should -Not -Be $t1
  }
  It 'covers requirements*.txt and the other lockfiles' {
    $t0 = Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $script:w
    foreach ($n in 'requirements-dev.txt', 'pnpm-lock.yaml', 'yarn.lock', 'poetry.lock', 'Cargo.lock', 'go.sum', 'Gemfile.lock') {
      Set-Content (Join-Path $script:w $n) 'x'
      $t1 = Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $script:w
      $t1 | Should -Not -Be $t0 -Because $n
      $t0 = $t1
    }
  }
  It 'refuses a repo that is not owner/name' { { Get-ApSandboxImageTag -Repo 'x y/z' -WorktreePath $script:w } | Should -Throw -ErrorId 'ApSandboxUnsafe' }
}

Describe 'Files planted by sandboxed code' -Skip:($IsWindows) {
  BeforeAll {
    $script:mod = (Resolve-Path "$PSScriptRoot/../Autopilot.psd1").Path
    # Runs a script block in a thread job with a deadline, so a regression that blocks on a FIFO fails the test instead of hanging it.
    function script:Invoke-Guarded([scriptblock]$Block, $Arg) {
      $job = Start-ThreadJob -ArgumentList $script:mod, $Arg -ScriptBlock ([scriptblock]::Create("param(`$m, `$a) Import-Module `$m; try { $Block } catch { @{ Error = `$_.FullyQualifiedErrorId; Message = `$_.Exception.Message } }"))
      if (-not (Wait-Job $job -Timeout 15)) { Stop-Job $job; throw 'blocked: the host call did not return within 15 s' }
      try { Receive-Job $job -ErrorAction Stop } finally { Remove-Job $job -Force }
    }
  }
  BeforeEach {
    $script:w = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $script:w '.autopilot') | Out-Null
    Set-Content (Join-Path $script:w '.autopilot/Dockerfile') 'FROM node:22'
  }
  AfterEach { foreach ($n in 'package-lock.json', '.autopilot/Dockerfile', 'big.lock') { $f = Join-Path $script:w $n; if ((Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue)?.LinkTarget) { [IO.File]::Delete($f) } } }

  It 'refuses a FIFO lockfile promptly' {
    & mkfifo (Join-Path $script:w 'package-lock.json')
    $r = Invoke-Guarded { Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $a } $script:w
    $r.Error | Should -Be 'ApSandboxUnsafe'
    $r.Message | Should -Match 'not a regular file'
  }
  It 'refuses a lockfile that is a symlink to /dev/zero promptly' {
    New-Item -ItemType SymbolicLink -Path (Join-Path $script:w 'package-lock.json') -Target '/dev/zero' | Out-Null
    $r = Invoke-Guarded { Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $a } $script:w
    $r.Error | Should -Be 'ApSandboxUnsafe'
    $r.Message | Should -Match 'symbolic link'
  }
  It 'treats a FIFO Dockerfile as no sandbox source, promptly' {
    [IO.File]::Delete((Join-Path $script:w '.autopilot/Dockerfile'))
    & mkfifo (Join-Path $script:w '.autopilot/Dockerfile')
    $r = Invoke-Guarded { Get-ApSandboxSource -WorktreePath $a } $script:w
    $r.Kind | Should -Be 'none'
    $r.Reason | Should -Match 'plain file'
  }
  It 'treats a FIFO devcontainer.json as no sandbox source, promptly' {
    [IO.File]::Delete((Join-Path $script:w '.autopilot/Dockerfile'))
    New-Item -ItemType Directory -Path (Join-Path $script:w '.devcontainer') | Out-Null
    & mkfifo (Join-Path $script:w '.devcontainer/devcontainer.json')
    (Invoke-Guarded { Get-ApSandboxSource -WorktreePath $a } $script:w).Kind | Should -Be 'none'
  }
  It 'refuses a lockfile over 50 MB' {
    $f = [IO.File]::Create((Join-Path $script:w 'package-lock.json'))
    $f.SetLength(51MB); $f.Dispose()
    $r = Invoke-Guarded { Get-ApSandboxImageTag -Repo 'o/r' -WorktreePath $a } $script:w
    $r.Error | Should -Be 'ApSandboxUnsafe'
    $r.Message | Should -Match '50 MB'
  }
}

Describe 'Invoke-ApSandboxBuild (mocked docker)' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    $script:w = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $script:w '.autopilot') | Out-Null
    Set-Content (Join-Path $script:w '.autopilot/Dockerfile') 'FROM node:22'
    $script:cfg = "version: 1`nworkspace: $TestDrive`nschedule:`n  timezone: UTC`nrepos:`n  - name: Owner/My-App`n"
    Set-Content (Get-ApPaths).Config $script:cfg
    Mock Get-ApDockerContext { @{ Name = 'colima'; Socket = '/s'; Env = @{ DOCKER_HOST = 'unix:///s' } } } -ModuleName Autopilot
    # inspect calls say "not found" by default; everything else succeeds.
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'No such object' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'inspect' }
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 0; TimedOut = $false } } -ModuleName Autopilot
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'builds a missing Dockerfile image, creates the cache volume with the fixed chown run, and returns the tag' {
    $tag = Get-ApSandboxImageTag -Repo 'Owner/My-App' -WorktreePath $script:w
    $chown = "run --rm --network none --user 0:0 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --entrypoint chown -v autopilot-cache-Owner__My-App:/cache $tag 1000:1000 /cache"
    Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w | Should -Be $tag
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'docker' -and ($Arguments -join ' ') -eq "build -t $tag -f $(Join-Path $script:w '.autopilot/Dockerfile') $script:w" -and $Environment.DOCKER_HOST -eq 'unix:///s' }
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'docker' -and ($Arguments -join ' ') -eq $chown -and
      $Environment.DOCKER_HOST -eq 'unix:///s' -and $Timeout -eq [timespan]::FromMinutes(20) }
  }
  It 'does not rebuild an existing tag, nor re-chown an existing volume' {
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'inspect' }
    Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w | Should -Match '^autopilot/owner__my-app:'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'runs a devcontainer image as it is: no tag, no build' {
    [IO.Directory]::Delete((Join-Path $script:w '.autopilot'), $true)
    New-Item -ItemType Directory -Path (Join-Path $script:w '.devcontainer') | Out-Null
    Set-Content (Join-Path $script:w '.devcontainer/devcontainer.json') '{ "image": "node:22-bookworm" }'
    Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w | Should -Be 'node:22-bookworm'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly   # the chown only, never a build
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'chown' -and $Arguments -contains 'node:22-bookworm' }
  }
  It 'throws ApNoSandbox when there is nothing to build from, and when sandbox.image is none' {
    [IO.Directory]::Delete((Join-Path $script:w '.autopilot'), $true)
    { Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w } | Should -Throw -ErrorId 'ApNoSandbox'
    New-Item -ItemType Directory -Path (Join-Path $script:w '.autopilot') | Out-Null
    Set-Content (Join-Path $script:w '.autopilot/Dockerfile') 'FROM node:22'
    Set-Content (Get-ApPaths).Config ($script:cfg + "sandbox:`n  image: none`n")
    { Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w } | Should -Throw -ErrorId 'ApNoSandbox'
  }
  It 'uses sandbox.image as given when it is an image reference' {
    Set-Content (Get-ApPaths).Config ($script:cfg + "sandbox:`n  image: python:3.13`n")
    Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w | Should -Be 'python:3.13'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { $Arguments -contains 'build' }
  }
  It 'removes the cache volume and fails when the chown fails, so the next run retries it' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 1; TimedOut = $false } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'chown' }
    { Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w } | Should -Throw -ErrorId 'ApExternalError' -ExpectedMessage '*cache volume*writable*removed*'
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      ($Arguments -join ' ') -eq 'volume rm -f autopilot-cache-Owner__My-App' -and $Environment.DOCKER_HOST -eq 'unix:///s' }
  }
  It 'treats a chown timeout like a failure, and says so if the volume cannot be removed either' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 124; TimedOut = $true } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'chown' }
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'volume in use' } } -ModuleName Autopilot -ParameterFilter { $Arguments -contains 'rm' }
    { Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w } | Should -Throw -ErrorId 'ApExternalError' -ExpectedMessage '*timed out*volume in use*'
  }
  It 'throws ApExternalError (redacted) when the build fails' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 1; TimedOut = $false } } -ModuleName Autopilot
    { Invoke-ApSandboxBuild -Repo 'Owner/My-App' -WorktreePath $script:w } | Should -Throw -ErrorId 'ApExternalError'
  }
}

Describe 'Test-ApSandboxWorktree (the clone is never writable from the sandbox)' {
  BeforeEach {
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:cl = Join-Path $script:ws 'o__r'
    $script:exp = Join-Path $script:cl '.wt/agent-issue-12-s1'
    New-Item -ItemType Directory -Path $script:exp, (Join-Path $script:cl '.git/worktrees/x') -Force | Out-Null
    $script:other = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:other | Out-Null
    $script:LinkPaths = @($script:exp, (Join-Path $script:exp '.git'), (Join-Path $script:cl '.wt'), $script:cl)
  }
  # A link to / must never be left for the test-drive clean-up to walk: remove every link this test made, without following it.
  AfterEach {
    foreach ($p in $script:LinkPaths) {
      $i = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
      if ($i -and $i.LinkTarget) { if ($i.PSIsContainer) { [IO.Directory]::Delete($p) } else { [IO.File]::Delete($p) } }
    }
  }
  function script:Add-GitFile { Set-Content (Join-Path $script:exp '.git') "gitdir: $($script:cl)/.git/worktrees/x" -NoNewline }
  function script:Check($Worktree = $script:exp) { Test-ApSandboxWorktree -Workspace $script:ws -Repo 'o/r' -Worktree $Worktree -Expected $script:exp }

  It 'accepts the expected worktree and returns its real path' {
    Add-GitFile
    Check | Should -Be (Resolve-ApRealPath $script:exp)
  }
  It 'refuses a path that is not exactly the expected one' {
    { Check (Join-Path $script:cl '.wt/other') } | Should -Throw -ErrorId 'ApSandboxUnsafe'
    { Check "$($script:exp)/../agent-issue-12-s1" } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses a worktree that is a symlink to /' -Skip:($IsWindows) {
    [IO.Directory]::Delete($script:exp, $true)
    New-Item -ItemType SymbolicLink -Path $script:exp -Target '/' | Out-Null
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses a worktree that is a symlink to the clone root or to the clone .git (<sub>)' -Skip:($IsWindows) -ForEach @(@{ sub = '' }, @{ sub = '.git' }) {
    [IO.Directory]::Delete($script:exp, $true)
    New-Item -ItemType SymbolicLink -Path $script:exp -Target (Join-Path $script:cl $sub) | Out-Null
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses when .wt or the clone folder is a symlink' -Skip:($IsWindows) {
    Move-Item (Join-Path $script:cl '.wt') (Join-Path $script:other '.wt')
    New-Item -ItemType SymbolicLink -Path (Join-Path $script:cl '.wt') -Target (Join-Path $script:other '.wt') | Out-Null
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses when the clone folder itself is a symlink' -Skip:($IsWindows) {
    Move-Item $script:cl (Join-Path $script:other 'o__r')
    New-Item -ItemType SymbolicLink -Path $script:cl -Target (Join-Path $script:other 'o__r') | Out-Null
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses a worktree whose .git is missing, a folder or a symlink' -Skip:($IsWindows) {
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'   # missing
    New-Item -ItemType Directory -Path (Join-Path $script:exp '.git') | Out-Null
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'
    [IO.Directory]::Delete((Join-Path $script:exp '.git'))
    New-Item -ItemType SymbolicLink -Path (Join-Path $script:exp '.git') -Target (Join-Path $script:cl '.git') | Out-Null
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'refuses a worktree that does not exist' {
    [IO.Directory]::Delete($script:exp, $true)
    { Check } | Should -Throw -ErrorId 'ApSandboxUnsafe'
  }
  It 'the clone rule: equal to, containing or inside <clone>/.git is refused; <clone>/.wt/x is fine' {
    InModuleScope Autopilot {
      { Assert-SbOutsideClone -Real '/ws/o__r' -Clone '/ws/o__r' } | Should -Throw -ErrorId 'ApSandboxUnsafe'
      { Assert-SbOutsideClone -Real '/ws' -Clone '/ws/o__r' } | Should -Throw -ErrorId 'ApSandboxUnsafe'
      { Assert-SbOutsideClone -Real '/ws/o__r/.git' -Clone '/ws/o__r' } | Should -Throw -ErrorId 'ApSandboxUnsafe'
      { Assert-SbOutsideClone -Real '/ws/o__r/.git/worktrees/x' -Clone '/ws/o__r' } | Should -Throw -ErrorId 'ApSandboxUnsafe'
      { Assert-SbOutsideClone -Real '/ws/o__r/.wt/x' -Clone '/ws/o__r' } | Should -Not -Throw
    }
  }
}

Describe 'Invoke-ApSandboxCommand (mocked docker)' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, $script:ws | Out-Null
    $script:cfg = "version: 1`nworkspace: $script:ws`nschedule:`n  timezone: UTC`nsandbox:`n  setup: npm ci`n  test: npm test`n  timeout: 5m`nrepos:`n  - name: o/r`n"
    Set-Content (Get-ApPaths).Config $script:cfg
    $branch = 'agent/issue-12-s1'
    $script:folder = 'agent-issue-12-s1'
    $script:wtPath = Get-ApWorktreePath -Workspace $script:ws -Repo 'o/r' -Branch $script:folder
    New-Item -ItemType Directory -Path $script:wtPath, (Join-Path $script:ws 'o__r/.git') -Force | Out-Null
    Set-Content (Join-Path $script:wtPath '.git') 'gitdir: x' -NoNewline
    function script:Write-Queue($Worktree = $script:wtPath) {
      $dir = Join-Path (Get-ApPaths).Runs 'r1'
      New-Item -ItemType Directory -Path $dir -Force | Out-Null
      $i = @{ index = 3; repo = 'o/r'; number = 12; kind = 'story'; storyId = 's1'; branch = 'agent/issue-12-s1'; defaultBranch = 'main'; crossRepository = $false; worktree = $Worktree }
      Set-Content (Join-Path $dir 'queue-work.json') (ConvertTo-Json @{ runId = 'r1'; phase = 'work'; items = @($i) } -Depth 5)
    }
    $script:LinkPaths = @($script:wtPath)
    $script:realWt = Resolve-ApRealPath $script:wtPath   # before Invoke-ApExternal is mocked
    Write-Queue
    Mock Get-ApDockerContext { @{ Name = 'colima'; Socket = '/s'; Env = @{ DOCKER_HOST = 'unix:///s' } } } -ModuleName Autopilot
    Mock Invoke-ApSandboxBuild { 'autopilot/o__r:abc123abc123' } -ModuleName Autopilot
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 0; TimedOut = $false } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } } -ModuleName Autopilot
    function script:Run([string]$Action, [string[]]$Command = @(), [string]$Item = 'r1/3') {
      $all = @(Invoke-ApSandboxCommand -Action $Action -Item $Item -Command $Command 2>&1 6>&1)
      @{
        Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
        Out  = @($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        Err  = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
      }
    }
  }
  # A link to / must never be left for the test-drive clean-up to walk: remove every link this test made, without following it.
  AfterEach {
    foreach ($p in $script:LinkPaths) {
      $i = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
      if ($i -and $i.LinkTarget) { if ($i.PSIsContainer) { [IO.Directory]::Delete($p) } else { [IO.File]::Delete($p) } }
    }
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'build prints the image and exits 0' {
    $r = Run 'build'
    $r.Code | Should -Be 0
    $r.Out | Should -Contain 'autopilot/o__r:abc123abc123'
  }
  It 'run test: streams docker run with the golden-shaped arguments, 200 tail lines, a per-item log, the docker env and the config timeout' {
    $r = Run 'run' @('test')
    $r.Code | Should -Be 0
    $real = $script:realWt
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'docker' -and $Arguments[0] -eq 'run' -and $Arguments -contains 'autopilot.item=r1/3' -and
      $Arguments -contains "autopilot.worktree=$($script:folder)" -and $Arguments -contains 'autopilot.repo=o/r' -and
      $Arguments -contains "$real`:/work" -and $Arguments[-3..-1] -join ' ' -eq 'sh -c npm test' -and
      $Environment.DOCKER_HOST -eq 'unix:///s' -and $TailLines -eq 200 -and $Timeout -eq [timespan]::FromMinutes(5) -and
      $LogPath -eq (Join-Path (Get-ApPaths).Runs 'r1/sandbox-3-test.log') }
  }
  It 'run setup uses the setup string and no --network flag' {
    [void](Run 'run' @('setup'))
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Arguments[-3..-1] -join ' ' -eq 'sh -c npm ci' -and $Arguments -notcontains '--network' -and $LogPath -like '*sandbox-3-setup.log' }
  }
  It 'run <argv> is a cmd phase with --network none and the argv after the image' {
    [void](Run 'run' @('node', '--test', 'a.js'))
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Arguments[-3..-1] -join ' ' -eq 'node --test a.js' -and $Arguments -contains 'none' -and $LogPath -like '*sandbox-3-cmd.log' }
  }
  It 'returns the container exit code' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 7; TimedOut = $false } } -ModuleName Autopilot
    (Run 'run' @('test')).Code | Should -Be 7
  }
  It 'on timeout exits 124 and removes the item containers (docker ps then rm -f, with the docker env)' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 124; TimedOut = $true } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 0; StdOut = "abc123`ndef456`n"; StdErr = '' } } -ModuleName Autopilot -ParameterFilter { $Arguments[0] -eq 'ps' }
    $r = Run 'run' @('test')
    $r.Code | Should -Be 124
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'docker' -and ($Arguments -join ' ') -eq "ps -aq --filter label=autopilot.item=r1/3 --filter label=autopilot.worktree=$($script:folder)" -and $Environment.DOCKER_HOST -eq 'unix:///s' }
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Name -eq 'docker' -and ($Arguments -join ' ') -eq 'rm -f abc123 def456' -and $Environment.DOCKER_HOST -eq 'unix:///s' }
  }
  It 'still exits 124 when removing the container fails, and says so' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 124; TimedOut = $true } } -ModuleName Autopilot
    Mock Invoke-ApExternal { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'daemon down' } } -ModuleName Autopilot
    $r = Run 'run' @('test')
    $r.Code | Should -Be 124
    ($r.Err -join ' ') | Should -Match 'daemon down'
  }
  # Workers tell autopilot's own exit codes (1, 2, 5, 6, 124) from the container's by this stderr prefix.
  It 'on timeout says so on stderr with the autopilot sandbox: prefix' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 124; TimedOut = $true } } -ModuleName Autopilot
    $r = Run 'run' @('test')
    $r.Code | Should -Be 124
    @($r.Err | Where-Object { $_ -like 'autopilot sandbox: *timed out*' }).Count | Should -Be 1
  }
  It 'passes a container exit code through with no autopilot sandbox: line' -ForEach 5, 6, 124 {
    $code = $_
    Mock Invoke-ApExternalStreaming { @{ ExitCode = $code; TimedOut = $false } } -ModuleName Autopilot
    $r = Run 'run' @('test')
    $r.Code | Should -Be $code
    @($r.Err | Where-Object { $_ -like 'autopilot sandbox:*' }).Count | Should -Be 0
  }
  It 'prefixes every autopilot failure (exit <Code>) with autopilot sandbox:' -ForEach @(
    @{ Code = 1; Setup = { } ; Item = 'bad' }
    @{ Code = 2; Setup = { Mock Invoke-ApSandboxBuild { throw 'docker build failed' } -ModuleName Autopilot }; Item = 'r1/3' }
    @{ Code = 5; Setup = { Mock Invoke-ApSandboxBuild { throw (New-ApError -Id 'ApSandboxUnsafe' -Message 'unsafe') } -ModuleName Autopilot }; Item = 'r1/3' }
    @{ Code = 6; Setup = { Mock Invoke-ApSandboxBuild { throw (New-ApError -Id 'ApNoSandbox' -Message 'none') } -ModuleName Autopilot }; Item = 'r1/3' }
  ) {
    & $Setup
    $r = Run 'run' @('test') $Item
    $r.Code | Should -Be $Code
    @($r.Err | Where-Object { $_ -like 'autopilot sandbox: *' }).Count | Should -BeGreaterThan 0
  }
  It 'does not call docker rm when nothing is left running after a timeout' {
    Mock Invoke-ApExternalStreaming { @{ ExitCode = 124; TimedOut = $true } } -ModuleName Autopilot
    [void](Run 'run' @('test'))
    Should -Invoke Invoke-ApExternal -ModuleName Autopilot -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'rm' }
  }
  It 'exits 6 with "No sandbox" when there is nothing to run in' {
    Mock Invoke-ApSandboxBuild { throw (New-ApError -Id 'ApNoSandbox' -Message 'sandbox.image is none') } -ModuleName Autopilot
    $r = Run 'run' @('test')
    $r.Code | Should -Be 6
    ($r.Err -join ' ') | Should -Match 'No sandbox for this repo: rely on CI'
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'exits 1 for an empty setup/test/build string, an unknown item and a bad item id' {
    Set-Content (Get-ApPaths).Config ($script:cfg -replace 'test: npm test', "test: ''")
    (Run 'run' @('test')).Code | Should -Be 1
    (Run 'run' @('test') 'r1/9').Code | Should -Be 1
    (Run 'run' @('test') '../x').Code | Should -Be 1
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'exits 5, without calling docker, when the queued worktree is not the expected path' {
    Write-Queue (Join-Path $script:ws 'o__r/.wt/elsewhere')
    $r = Run 'run' @('test')
    $r.Code | Should -Be 5
    Should -Invoke Invoke-ApSandboxBuild -ModuleName Autopilot -Times 0 -Exactly
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
  }
  It 'exits 5 for a worktree that is a symlink to /' -Skip:($IsWindows) {
    [IO.Directory]::Delete($script:wtPath, $true)
    New-Item -ItemType SymbolicLink -Path $script:wtPath -Target '/' | Out-Null
    $r = Run 'run' @('test')
    $r.Code | Should -Be 5
    Should -Invoke Invoke-ApExternalStreaming -ModuleName Autopilot -Times 0 -Exactly
  }
}

Describe 'autopilot sandbox (CLI)' {
  BeforeEach { Mock Invoke-ApSandboxCommand { 0 } -ModuleName Autopilot }
  It 'build --item <id>' {
    Invoke-ApCli -Command sandbox -Arguments @('build', '--item', 'r1/3') | Should -Be 0
    Should -Invoke Invoke-ApSandboxCommand -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter { $Action -eq 'build' -and $Item -eq 'r1/3' }
  }
  It 'run --item <id> then -- and the argv passes everything after -- untouched' {
    Invoke-ApCli -Command sandbox -Arguments @('run', '--item', 'r1/3', '--', 'node', '-v', '/:/host', '--item', 'x') | Should -Be 0
    Should -Invoke Invoke-ApSandboxCommand -ModuleName Autopilot -Times 1 -Exactly -ParameterFilter {
      $Action -eq 'run' -and $Item -eq 'r1/3' -and ($Command -join '|') -eq 'node|-v|/:/host|--item|x' }
  }
  It 'rejects usage error "<text>" with exit 1 and never reaches docker' -ForEach @(
    @{ text = 'no arguments'; a = @() }, @{ text = 'run alone'; a = @('run') }, @{ text = 'run without --'; a = @('run', '--item', 'r1/3') },
    @{ text = 'run with nothing after --'; a = @('run', '--item', 'r1/3', '--') },
    @{ text = 'a docker flag before --'; a = @('run', '-v', '/:/h', '--item', 'r1/3', '--', 'test') },
    @{ text = 'run with a bare word instead of --'; a = @('run', '--item', 'r1/3', 'test') }, @{ text = 'build without item'; a = @('build') },
    @{ text = 'build with --'; a = @('build', '--item', 'r1/3', '--', 'x') }, @{ text = 'unknown action'; a = @('exec', '--item', 'r1/3') }) {
    $all = @(Invoke-ApCli -Command sandbox -Arguments $a 2>&1)
    $all | Where-Object { $_ -is [int] } | Should -Be 1
    # Every usage error carries the 'autopilot sandbox:' prefix that workers read as "autopilot's own exit code".
    @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] -and [string]$_ -like 'autopilot sandbox: *' }).Count | Should -BeGreaterThan 0
    Should -Invoke Invoke-ApSandboxCommand -ModuleName Autopilot -Times 0 -Exactly
  }
}
