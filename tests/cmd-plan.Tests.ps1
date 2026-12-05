BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  function script:Invoke-Validate([string]$File) {
    $all = @(Invoke-ApPlanValidateCommand -Repo 'o/r' -File $File 2>&1 6>&1)
    @{
      Code = ($all | Where-Object { $_ -is [int] } | Select-Object -Last 1)
      Out  = @($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
      Err  = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_.Exception.Message })
    }
  }
}

Describe 'Invoke-ApPlanValidateCommand' {
  # A full --file path is accepted only under the platform TempDir (Task 12 ruling 3), so the plan files live there.
  BeforeAll { $script:PlanDir = Join-Path (Get-ApPlatformPaths).TempDir "ap-plan-$([guid]::NewGuid().ToString('N'))"; New-Item -ItemType Directory -Path $PlanDir | Out-Null }
  AfterAll { Remove-Item -LiteralPath $script:PlanDir -Recurse -Force -ErrorAction SilentlyContinue }
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: /ws`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    $snap = @{ Repo = 'o/r'; RegistryText = "features: []`n"; RepoFiles = [string[]]@('src/a.ts', 'src/b.ts') }
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith ({ $snap }.GetNewClosure())
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'exits 0 with nothing on stderr for a valid plan (bare YAML)' {
    $f = Join-Path $PlanDir 'ok.yaml'
    Set-Content $f "stories:`n  - id: s1`n    title: One`n    priority: p1`n    size: s`n    touch: [src/a.ts]`n"
    $r = Invoke-Validate $f
    $r.Code | Should -Be 0
    $r.Err.Count | Should -Be 0
  }
  It 'accepts a whole plan comment body' {
    $f = Join-Path $PlanDir 'ok.md'
    Set-Content $f "<!-- autopilot:plan -->`n``````yaml`nstories:`n  - id: s1`n    title: One`n    priority: p1`n    size: s`n    touch: [src/a.ts]`n``````"
    (Invoke-Validate $f).Code | Should -Be 0
  }
  It 'exits 1 and prints every error path for an invalid plan' {
    $f = Join-Path $PlanDir 'bad.yaml'
    Set-Content $f "stories:`n  - id: s1`n    title: One`n    priority: p9`n    size: s`n    touch: [src/missing/x.ts]`n"
    $r = Invoke-Validate $f
    $r.Code | Should -Be 1
    ($r.Err -join "`n") | Should -Match 'stories\[0\]\.priority'
    ($r.Err -join "`n") | Should -Match 'stories\[0\]\.touch\[0\]'
  }
  It 'exits 2 when the file does not exist' {
    (Invoke-Validate (Join-Path $PlanDir 'nope.yaml')).Code | Should -Be 2
  }
  It 'is wired into the CLI and rejects missing options with exit 1' {
    $f = Join-Path $PlanDir 'ok2.yaml'
    Set-Content $f "stories:`n  - id: s1`n    title: One`n    priority: p1`n    size: s`n    touch: [src/a.ts]`n"
    @(Invoke-ApCli -Command plan -Arguments @('validate', '--repo', 'o/r', '--file', $f) 6>$null)[-1] | Should -Be 0
    @(Invoke-ApCli -Command plan -Arguments @('validate', '--repo', 'o/r') 2>$null 6>$null)[-1] | Should -Be 1
    @(Invoke-ApCli -Command plan -Arguments @() 2>$null 6>$null)[-1] | Should -Be 1
  }
}

Describe 'plan validate --file is limited to the bodies folder (Task 12 ruling 3, item 7)' {
  BeforeEach {
    $env:AUTOPILOT_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $script:Bodies = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))/.autopilot-bodies"
    New-Item -ItemType Directory -Path $env:AUTOPILOT_HOME, $Bodies | Out-Null
    Set-Content (Get-ApPaths).Config "version: 1`nworkspace: $(Split-Path $Bodies)`nschedule:`n  timezone: UTC`nrepos:`n  - name: o/r`n"
    $snap = @{ Repo = 'o/r'; RegistryText = "features: []`n"; RepoFiles = [string[]]@('src/a.ts') }
    Mock Get-ApRepoSnapshot -ModuleName Autopilot -MockWith ({ $snap }.GetNewClosure())
  }
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }

  It 'accepts a bare file name in the bodies folder' {
    Set-Content (Join-Path $Bodies 'r1-1-plan.md') "stories:`n  - id: s1`n    title: One`n    priority: p1`n    size: s`n    touch: [src/a.ts]`n"
    (Invoke-Validate 'r1-1-plan.md').Code | Should -Be 0
  }
  It 'refuses a full path outside the temp folder' {
    $r = Invoke-Validate '/etc/hosts'
    $r.Code | Should -Be 2
    ($r.Err -join ' ') | Should -Match 'bare file name'
  }
  It 'refuses a symbolic link in the bodies folder' {
    [void](New-Item -ItemType SymbolicLink -Path (Join-Path $Bodies 'l.md') -Target '/etc/hosts')
    $r = Invoke-Validate 'l.md'
    $r.Code | Should -Be 2
    ($r.Err -join ' ') | Should -Match 'regular file'
  }
}
