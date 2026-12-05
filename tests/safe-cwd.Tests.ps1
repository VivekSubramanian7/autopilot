#Requires -Version 7.4
# Task 12 fix round 2: host-side gh and git never inherit the agent's working directory, and gh carries the host-git hardening.
# Real processes: a fake `gh` and `git` first on PATH report their working directory and GIT_CONFIG_* settings as JSON.
BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force   # pre-flight F3
  function script:Real([string]$Path) { (Resolve-ApPathManual $Path).TrimEnd('/') }
  function script:Report($Result) { ([string]$Result.StdOut | ConvertFrom-Json -AsHashtable) }
}

Describe 'a safe working directory for every host command' -Skip:($IsWindows) {
  BeforeAll {
    $script:OldPath = $env:PATH
    $script:OldHome = $env:AUTOPILOT_HOME
    $script:OldCwd = [Environment]::CurrentDirectory
    $script:Bin = Join-Path $TestDrive 'bin'
    $script:Data = Join-Path $TestDrive 'data'
    $script:Evil = Join-Path $TestDrive 'evil'
    foreach ($d in $Bin, $Data, (Join-Path $Evil '.git')) { [void](New-Item -ItemType Directory -Path $d -Force) }
    $fake = @'
#!/bin/sh
fsm=""; i=0
while [ "$i" -lt "${GIT_CONFIG_COUNT:-0}" ]; do
  eval k=\$GIT_CONFIG_KEY_$i; eval v=\$GIT_CONFIG_VALUE_$i
  [ "$k" = "core.fsmonitor" ] && fsm="$v"
  i=$((i+1))
done
printf '{"cwd":"%s","count":"%s","fsmonitor":"%s"}\n' "$(pwd -P)" "${GIT_CONFIG_COUNT:-0}" "$fsm"
'@
    foreach ($n in 'gh', 'git') {
      $f = Join-Path $Bin $n
      Set-Content -LiteralPath $f -Value $fake -NoNewline
      & chmod +x $f
    }
    $env:PATH = "${Bin}:$OldPath"
  }
  AfterAll {
    $env:PATH = $script:OldPath
    if ($null -eq $script:OldHome) { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue } else { $env:AUTOPILOT_HOME = $script:OldHome }
    [Environment]::CurrentDirectory = $script:OldCwd
  }
  BeforeEach {
    $env:AUTOPILOT_HOME = $Data
    # The agent `cd`s into a repo it made: both PowerShell's location and the process's own current directory point there.
    Push-Location $Evil
    [Environment]::CurrentDirectory = $Evil
  }
  AfterEach {
    Pop-Location
    [Environment]::CurrentDirectory = $script:OldCwd
  }

  Context 'exec.ps1 default' {
    It 'Invoke-ApExternal runs in the data dir when no WorkingDirectory is given' {
      (Report (Invoke-ApExternal -Name 'gh')).cwd | Should -Be (Real $Data)
    }
    It 'falls back to the file system root when the data dir does not exist' {
      $env:AUTOPILOT_HOME = Join-Path $TestDrive 'missing'
      (Report (Invoke-ApExternal -Name 'gh')).cwd | Should -Be '/'
    }
    It 'Invoke-ApExternalJson and Invoke-ApExternalStreaming use the same default' {
      (Invoke-ApExternalJson -Name 'gh').cwd | Should -Be (Real $Data)
      $log = Join-Path $TestDrive 'stream.log'
      $null = Invoke-ApExternalStreaming -Name 'gh' -Timeout ([timespan]::FromSeconds(30)) -LogPath $log -TailLines 1 6>$null
      (Get-Content -LiteralPath $log -Raw) | Should -Match ([regex]::Escape("`"cwd`":`"$(Real $Data)`""))
    }
    It 'keeps a WorkingDirectory the caller passes' {
      $d = Join-Path $TestDrive 'chosen'
      [void](New-Item -ItemType Directory -Path $d -Force)
      (Report (Invoke-ApExternal -Name 'gh' -WorkingDirectory $d)).cwd | Should -Be (Real $d)
    }
  }

  Context 'the host commands the agent can start' {
    It 'Invoke-HcGh (post, label, read, merge) runs gh in the safe folder with the git hardening' {
      $r = Report (& (Get-Module Autopilot) { Invoke-HcGh @('pr', 'create') })
      $r.cwd | Should -Be (Real $Data)
      [int]$r.count | Should -BeGreaterThan 0
      $r.fsmonitor | Should -Be 'false'
    }
    It 'Invoke-PushGit runs git in the safe folder' {
      $r = Report (& (Get-Module Autopilot) { Invoke-PushGit @() @('status') })
      $r.cwd | Should -Be (Real $Data)
    }
    It 'Invoke-WtHostGit (worktree prepare) runs git in the safe folder with the git hardening' {
      $r = Report (& (Get-Module Autopilot) { Invoke-WtHostGit @('fetch') })
      $r.cwd | Should -Be (Real $Data)
      $r.fsmonitor | Should -Be 'false'
    }
    It 'the snapshot gh calls (Invoke-GhJson, Invoke-GhAction) run in the safe folder with the git hardening' {
      $j = & (Get-Module Autopilot) { Invoke-GhJson -Arguments @('api', 'x') }
      $j.cwd | Should -Be (Real $Data)
      $j.fsmonitor | Should -Be 'false'
      & (Get-Module Autopilot) { Invoke-GhAction -Arguments @('issue', 'edit') }   # exit 0: no throw
    }
  }
}
