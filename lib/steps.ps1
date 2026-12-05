# Guided setup step runner. A step: @{ Id; Number; Title; Why; Check; Do; Verify; HelpSection; NeedsClaude; Platforms }.
function New-ApHelpContext {
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory)][hashtable]$Step,
    [AllowEmptyString()][string]$ErrorText = '',
    [AllowEmptyString()][string]$DoctorText = ''
  )
  $text = @"
# Autopilot setup step needs help

- Step: $($Step.Id) (number $($Step.Number))
- Title: $($Step.Title)
- Why: $($Step.Why)
- Platform: $(Get-ApPlatform)

## What the guide says

$($Step.HelpSection)

## Error

$ErrorText

## Doctor output

$DoctorText
"@
  $dir = (Get-ApPaths).Temp
  $path = Join-Path $dir "autopilot-help-$($Step.Id)-$([guid]::NewGuid().ToString('N')).md"
  Write-ApFileAtomic -Path $path -Text (Protect-ApText $text)
  $path
}

function Invoke-ApClaudeHelp {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$ContextPath)
  $prompt = "Read $ContextPath. Help me fix this autopilot setup step on this computer ($(Get-ApPlatform)). Explain before running commands."
  [void](Invoke-ApInteractive -Name 'claude' -Arguments @($prompt))
}

function Invoke-ApStep {
  [CmdletBinding()]
  [OutputType([string])]
  param([Parameter(Mandatory)][hashtable]$Step, [switch]$ClaudeAvailable)
  $platforms = if ($Step.Platforms) { @($Step.Platforms) } else { @('macos', 'windows') }
  if ($platforms -notcontains (Get-ApPlatform)) {
    Write-ApStepResult -Step $Step -Ok -Message 'not needed on this computer'
    return 'skipped-already'
  }
  if (& $Step.Check) {
    Write-ApStepResult -Step $Step -Ok -Message 'already done'
    return 'skipped-already'
  }
  Write-Host "Step $($Step.Number): $($Step.Title)"
  if ($Step.Why) { Write-Host "  $($Step.Why)" }
  while ($true) {
    $err = $null
    try {
      & $Step.Do | Out-Null
      if (& $Step.Verify) {
        Write-ApStepResult -Step $Step -Ok -Message 'done'
        return 'done'
      }
      $err = 'The step finished but the check afterwards says it did not work.'
    } catch {
      $err = Protect-ApText $_.Exception.Message
    }
    Write-ApStepResult -Step $Step -Message "did not work: $err"
    if (-not $ClaudeAvailable -and $Step.HelpSection) { Write-Host $Step.HelpSection }
    $retry = $false
    while (-not $retry) {
      $options = @('Retry', 'Skip') + $(if ($ClaudeAvailable) { @('Ask Claude') } else { @() }) + @('Quit')
      $choice = Read-ApChoice -Options $options
      if ($choice -eq 'Retry') { $retry = $true }
      elseif ($choice -eq 'Skip') { return 'skipped-by-user' }
      elseif ($choice -eq 'Ask Claude') {
        try {
          # The quick doctor (no sandbox build, no gh label lists): help starts in seconds. A doctor failure never blocks
          # help: the context then goes without the doctor output.
          $doctor = try { Get-ApDoctorText -Quick } catch { '' }
          $ctx = New-ApHelpContext -Step $Step -ErrorText $err -DoctorText $doctor
          Invoke-ApClaudeHelp -ContextPath $ctx
        } catch {
          Write-Host (Protect-ApText "Could not start Claude help: $($_.Exception.Message)")
        }
      }
      else { return 'failed' }
    }
  }
}
