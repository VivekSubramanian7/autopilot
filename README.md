# autopilot

A PowerShell 7 module that turns GitHub issues into pull requests unattended. The core is OS-agnostic; a per-OS platform layer (`lib/platform/`) holds paths, scheduling and sandbox defaults. macOS is built first.

## Development

    pwsh tools/dev-setup.ps1
    pwsh -NoProfile -Command "Invoke-Pester ./tests -Output Detailed"

## Troubleshooting (macOS)

Run `autopilot doctor` and follow its hints.
