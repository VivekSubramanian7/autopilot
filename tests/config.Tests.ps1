BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:fx = "$PSScriptRoot/fixtures/config"
  function script:Load($name) { Read-ApConfig "$script:fx/$name.yaml" }
  function script:Issues($name, $level = 'error') { @(Test-ApConfig (Load $name) | Where-Object Level -eq $level) }
}

Describe 'Get-ApDefaultConfig' {
  It 'has the agreed exceptions' {
    $d = Get-ApDefaultConfig
    $d.repos.Count | Should -Be 0
    $d.reviewers.Count | Should -Be 0
    $d.schedule.timezone | Should -BeNullOrEmpty
    $d.schedule.days | Should -Be @('mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun')
    $d.merge.require_label | Should -Be 'ship-it'
    $d.engine | Should -Be 'auto'
    $d.workspace | Should -Be (Get-ApPlatformPaths).DefaultWorkspace
    $d.sandbox.agent_shell | Should -Be 'auto'
    $d.run.parallel_lanes | Should -Be 1
    $d.run.reuse_lane_session | Should -BeFalse
    $d.Keys | Should -Contain 'planning'
    $d.Keys | Should -Contain 'knowledge'
    $d.Keys | Should -Contain 'models'
  }
  It 'passes its own validation apart from warnings' {
    Test-ApConfig (Get-ApDefaultConfig) | Where-Object Level -eq 'error' | Should -BeNullOrEmpty
  }
}

Describe 'Read-ApConfig' {
  It 'loads the template with no errors' {
    Test-ApConfig (Read-ApConfig "$PSScriptRoot/../templates/config.yaml") | Where-Object Level -eq 'error' | Should -BeNullOrEmpty
  }
  It 'flags the template placeholder repo as a warning' {
    $w = Test-ApConfig (Read-ApConfig "$PSScriptRoot/../templates/config.yaml") | Where-Object Level -eq 'warning'
    $w.Path | Should -Contain 'repos[0].name'
  }
  It 'keeps unquoted Windows paths' {
    (Load 'winpath').workspace | Should -Be 'C:\agent\repos'
  }
  It 'expands ~ in workspace' { (Load 'tilde-workspace').workspace | Should -Be (Join-Path $HOME 'repos') }
  It 'defaults the workspace' { (Load 'no-workspace').workspace | Should -Be (Get-ApPlatformPaths).DefaultWorkspace }
  It 'handles unquoted at times' {   # Review Focus 2
    $c = Load 'unquoted-at'
    $errs = Test-ApConfig $c | Where-Object Level -eq 'error'
    if ($errs) { $errs.Path | Should -Contain 'schedule.at' } else { $c.schedule.at | Should -Be @('07:00') }
  }
  It 'lets at replace the default every' {
    $c = Load 'at-only'
    $c.schedule.every | Should -BeNullOrEmpty
    Test-ApConfig $c | Where-Object Level -eq 'error' | Should -BeNullOrEmpty
  }
  It 'clears the default between when at is set' {
    $c = Load 'at-late'
    $c.schedule.between | Should -BeNullOrEmpty
    Test-ApConfig $c | Where-Object Level -eq 'error' | Should -BeNullOrEmpty
  }
  It 'keeps defaults for sections left empty' {
    $c = Load 'empty-section'
    $c.enforcement.claude_deny_rules | Should -BeTrue
    $c.schedule.every | Should -Be '15m'
    $c.run.parallel_lanes | Should -Be 1
    $c.sandbox.image | Should -Be 'auto'
    Test-ApConfig $c | Where-Object Level -eq 'error' | Should -BeNullOrEmpty
  }
  It 'turns unquoted pause dates into strings' { (Load 'pause-date').schedule.pause | Should -Be @('2026-12-24') }
  It 'reports a missing version, not the default' { (Load 'no-version').version | Should -BeNullOrEmpty }
  It 'throws ApConfigError naming a line on a YAML syntax error' {
    { Read-ApConfig "$script:fx/broken.yaml" } | Should -Throw -ErrorId 'ApConfigError' -ExpectedMessage '*line*'
  }
  It 'throws ApConfigError for a missing file' {
    { Read-ApConfig "$script:fx/nope.yaml" } | Should -Throw -ErrorId 'ApConfigError'
  }
  Context 'agent_shell' {
    It 'resolves auto to true when the platform supports it' {
      Mock -ModuleName Autopilot Get-ApPlatformDefaults { @{ AgentShell = $true; AgentShellSupported = $true } }
      (Load 'shell-auto').sandbox.agent_shell | Should -BeTrue
    }
    It 'resolves auto to false when unsupported' {
      Mock -ModuleName Autopilot Get-ApPlatformDefaults { @{ AgentShell = $true; AgentShellSupported = $false } }
      (Load 'shell-auto').sandbox.agent_shell | Should -BeFalse
    }
    It 'keeps explicit true' {
      Mock -ModuleName Autopilot Get-ApPlatformDefaults { @{ AgentShell = $true; AgentShellSupported = $true } }
      (Load 'shell-true').sandbox.agent_shell | Should -BeTrue
    }
  }
}

Describe 'Get-ApRepoConfig' {
  It 'per-repo override wins' {
    $c = Load 'override'
    (Get-ApRepoConfig $c 'owner/my-api').jobs.review_prs.on | Should -BeFalse
    (Get-ApRepoConfig $c 'owner/my-app').jobs.review_prs.on | Should -BeTrue
  }
  It 'deep-merges a sandbox override over the top level' {
    $c = Load 'override'
    $sb = (Get-ApRepoConfig $c 'owner/my-api').sandbox
    $sb.test | Should -Be 'npm test'
    $sb.memory | Should -Be '8g'
    $sb.cpus | Should -Be 4
    (Get-ApRepoConfig $c 'owner/my-app').sandbox.test | Should -Be 'make test'
  }
  It 'does not mutate the top-level config' {
    $c = Load 'override'
    $null = Get-ApRepoConfig $c 'owner/my-api'
    $c.jobs.review_prs.on | Should -BeTrue
    $c.sandbox.memory | Should -Be '4g'
  }
  It 'keeps agent_shell top-level' {
    $c = Load 'repo-shell'
    (Get-ApRepoConfig $c 'owner/a').sandbox.agent_shell | Should -Be $c.sandbox.agent_shell
  }
  It 'throws for a repo that is not configured' {
    { Get-ApRepoConfig (Load 'override') 'owner/missing' } | Should -Throw -ErrorId 'ApConfigError'
  }
}

Describe 'Test-ApConfig errors' {
  It 'rejects <name> at <path>' -ForEach @(
    @{ name = 'unknown-key';               path = 'foo' }
    @{ name = 'no-version';                path = 'version' }
    @{ name = 'every-10m';                 path = 'schedule.every' }
    @{ name = 'every-and-at';              path = 'schedule' }
    @{ name = 'between-reversed';          path = 'schedule.between' }
    @{ name = 'bad-day';                   path = 'schedule.days' }
    @{ name = 'bad-at';                    path = 'schedule.at' }
    @{ name = 'bad-timezone';              path = 'schedule.timezone' }
    @{ name = 'merge-unconditional';       path = 'merge' }
    @{ name = 'empty-issue-label';         path = 'jobs.issues_to_prs.label' }
    @{ name = 'empty-base-branches';       path = 'pr_scope.base_branches' }
    @{ name = 'secret-instructions';       path = 'rules.extra_instructions' }
    @{ name = 'bad-model';                 path = 'models.planner' }
    @{ name = 'lanes-zero';                path = 'run.parallel_lanes' }
    @{ name = 'max-stories-zero';          path = 'planning.max_stories' }
    @{ name = 'bad-audit-every';           path = 'knowledge.audit_every' }
    @{ name = 'bad-extra-path-abs';        path = 'planning.allowed_extra_paths' }
    @{ name = 'bad-extra-path-backslash';  path = 'planning.allowed_extra_paths' }
    @{ name = 'bad-image';                 path = 'sandbox.image' }
    @{ name = 'bad-memory';                path = 'sandbox.memory' }
    @{ name = 'cpus-zero';                 path = 'sandbox.cpus' }
    @{ name = 'shell-maybe';               path = 'sandbox.agent_shell' }
    @{ name = 'repo-shell';                path = 'repos[0].sandbox.agent_shell' }
    @{ name = 'bad-engine';                path = 'engine' }
    @{ name = 'merge-blank';               path = 'merge' }
    @{ name = 'at-outside-between';        path = 'schedule.at' }
  ) {
    (Issues $name).Path | Should -Contain $path
  }
  It 'rejects parallel_lanes above the M3 constant' {
    InModuleScope Autopilot { $script:ApMaxParallelLanes = 1 }
    (Issues 'lanes-three').Path | Should -Contain 'run.parallel_lanes'
  }
  It 'rejects agent_shell true when the platform does not support it' {
    Mock -ModuleName Autopilot Get-ApPlatformDefaults { @{ AgentShell = $true; AgentShellSupported = $false } }
    (Issues 'shell-true').Path | Should -Contain 'sandbox.agent_shell'
  }
  It 'accepts agent_shell true when the platform supports it' {
    Mock -ModuleName Autopilot Get-ApPlatformDefaults { @{ AgentShell = $true; AgentShellSupported = $true } }
    Issues 'shell-true' | Should -BeNullOrEmpty
  }
  It 'warns when sandbox.test is empty with image auto' {
    (Issues 'empty-test' 'warning').Path | Should -Contain 'sandbox.test'
    Issues 'empty-test' | Should -BeNullOrEmpty
  }
  It 'every error names a message' {
    (Issues 'bad-image').Message | Should -Not -BeNullOrEmpty
  }
  It 'accepts a clean override file' {
    Issues 'override' | Should -BeNullOrEmpty
  }
  It 'does not echo secrets back in the message' {
    (Issues 'secret-instructions').Message | Should -Not -Match 'ghp_'
  }
}
