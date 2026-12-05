#Requires -Version 7.4
# Set from the spike (pre-flight F6, F7, F43, F46). Every boolean defaults to $false until it has run.
$ApAgentShellSupported = $true    # spike: M7 (controller ruling: on by default; failIfUnavailable makes it fail closed)
$ApUseSetupToken       = $false   # M1
$ApDenyRulesHonoured   = $false   # M5
$ApModelPinning        = $false   # M3

function Get-ApPlatformPaths {
  [CmdletBinding()]
  param()
  @{
    DataDir            = Join-Path $HOME '.autopilot'
    ToolkitDir         = '/usr/local/lib/autopilot'
    LauncherPath       = '/usr/local/bin/autopilot'
    DefaultWorkspace   = Join-Path $HOME 'agent/repos'
    TempDir            = [IO.Path]::GetTempPath()
    ClaudeSettingsPath = Join-Path $HOME '.claude/settings.json'
    # Credential stores the agent must never read (Task 12 ruling 3 item 10).
    SecretReadDenyPaths = @('~/.config/gh', '~/.claude*', '~/.ssh', '~/Library/Keychains', '~/.netrc', '~/.git-credentials', '~/.npmrc',
      '~/.pypirc', '~/.docker', '~/.aws', '~/.gnupg', '~/.config/gcloud')
    # Home paths the agent must never write (ruling 3 item 9): git and gh settings (host git and gh read them), Claude Code's
    # own settings (its permissions and sandbox), the shell start-up files and the LaunchAgents folder (code that runs later,
    # outside the sandbox).
    SandboxDenyWritePaths = @('~/.gitconfig', '~/.config/git/**', '~/.config/gh/**', '~/.claude/**', '~/.claude.json',
      '~/.zshenv', '~/.zprofile', '~/.zshrc', '~/.zlogin', '~/.bash_profile', '~/.bashrc', '~/.profile', '~/Library/LaunchAgents/**')
  }
}

function Get-ApPlatformDefaults {
  [CmdletBinding()]
  param()
  @{
    AgentShell             = $true
    AgentShellSupported    = $ApAgentShellSupported
    AgentShellTool         = '/usr/bin/sandbox-exec'
    UseSetupToken          = $ApUseSetupToken
    DenyRulesHonoured      = $ApDenyRulesHonoured
    ModelPinning           = $ApModelPinning
    HelpDoc                = 'README.md#troubleshooting-macos'
    DenyCommands           = @('docker', 'colima', 'limactl', 'launchctl', 'sudo')
    ExtraSandboxDenyPaths  = @('~/.colima/**')
    RequiredTools          = @('git', 'gh', 'claude', 'pwsh', 'docker', 'colima', 'rg')
  }
}

function Get-ApDockerContext {
  [CmdletBinding()]
  param()
  $socket = Join-Path $HOME '.colima/default/docker.sock'
  @{ Name = 'colima'; Socket = $socket; Env = @{ DOCKER_HOST = "unix://$socket" } }
}
