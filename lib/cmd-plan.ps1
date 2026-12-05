#Requires -Version 7.4
# `autopilot plan validate --repo <r> --file <path>`: the planner runs this on its plan before posting it.
# Exit 0 valid, 1 invalid (every error printed to stderr as "<path>: <message>"), 2 when the repo cannot be read.

# Shared by plan, scope and sweep: the config, refused when it has errors.
function Read-ApCommandConfig {
  $config = Read-ApConfig -Path (Get-ApPaths).Config
  $bad = @(Test-ApConfig -Config $config | Where-Object { $_.Level -eq 'error' })
  if ($bad.Count) { throw (New-ApError -Id 'ApConfigError' -Message "The config has errors: $(($bad | ForEach-Object { "$($_.Path): $($_.Message)" }) -join '; ')") }
  $config
}

# These commands read the snapshot for the repo files, registry, issues and PRs; the merged-PR window is not used.
function Get-ApCommandSnapshot($Config, [string]$Repo, [DateTimeOffset]$Now) {
  Get-ApRepoSnapshot -Repo $Repo -RepoConfig (Get-ApRepoConfig -Config $Config -Repo $Repo) -Now $Now -Since ($Now - [timespan]::FromDays(1))
}

# Splits '--name value' pairs. Returns @{ Options; Error }; a name outside Allowed or without a value is an Error.
function ConvertFrom-ApCliOptions([string[]]$Arguments, [string[]]$Allowed) {
  $options = @{}
  for ($i = 0; $i -lt $Arguments.Count; $i++) {
    $name = $Arguments[$i]
    if ($name -cnotmatch '^--(\w+)$' -or $Matches[1] -cnotin $Allowed) { return @{ Options = $options; Error = "unknown argument '$name'" } }
    $key = $Matches[1]
    $i++
    if ($i -ge $Arguments.Count) { return @{ Options = $options; Error = "--$key needs a value" } }
    $options[$key] = $Arguments[$i]
  }
  @{ Options = $options; Error = $null }
}

# The file may be the whole comment, a yaml fenced block, or bare YAML; add whatever the comment parser needs.
function ConvertTo-ApPlanCommentBody([string]$Text) {
  $body = $Text
  if ($body -notmatch '(?m)^[ \t]*```ya?ml') { $body = "``````yaml`n$($body.TrimEnd())`n``````" }
  if ($body -notmatch '^\s*<!--\s*autopilot:plan\s*-->') { $body = "<!-- autopilot:plan -->`n$body" }
  $body
}

# The plan file is a bare name in the bodies folder (what the planner uses), or a full path under the real TempDir (tests and
# hand checks). Anything else is refused, so the agent cannot make autopilot read files outside those folders (Task 12 ruling 3).
function Read-ApPlanFile($Config, [string]$File) {
  if ($File -cmatch '^[A-Za-z0-9._-]+$') { return Read-HcSafeFile (Resolve-HcBodyPath $Config $File) "Plan file '$File'" }
  $temp = (Resolve-ApPathManual (Get-ApPlatformPaths).TempDir).TrimEnd('/', '\')
  $parent = try { Resolve-ApPathManual (Split-Path -Parent ([IO.Path]::GetFullPath($File))) } catch { $null }
  $sep = [string][IO.Path]::DirectorySeparatorChar
  if (-not $parent -or -not ($parent.TrimEnd('/', '\') + $sep).StartsWith($temp + $sep, [StringComparison]::Ordinal)) {
    throw (New-HcError "Plan file '$File' must be a bare file name in the bodies folder.")
  }
  Read-HcSafeFile (Join-Path $parent (Split-Path -Leaf $File)) "Plan file '$File'"
}

function Invoke-ApPlanValidateCommand {
  [CmdletBinding()]
  [OutputType([int])]
  param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][string]$File,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
  )
  try {
    $config = Read-ApCommandConfig
    $text = Read-ApPlanFile $config $File
    $rc = Get-ApRepoConfig -Config $config -Repo $Repo
    $snap = Get-ApCommandSnapshot $config $Repo $Now
    $body = ConvertTo-ApPlanCommentBody $text
    $plan = Get-ApPlanFromComments -Comments @(@{ Body = $body; CreatedAt = $Now.ToString('o'); Author = ''; Url = '' })
    $registry = Read-ApRegistry -Text $snap.RegistryText
    $found = Test-ApPlan -Plan $plan -Registry $registry -RepoFiles ([string[]]@($snap.RepoFiles)) -MaxStories ([int]$rc['planning']['max_stories'])
    $errors = @(@($plan.Errors) + @($found))
  } catch {
    Write-Error -Message (Protect-ApText "autopilot plan validate: $($_.Exception.Message)") -ErrorAction Continue
    return 2
  }
  if ($errors.Count) {
    foreach ($e in $errors) { Write-Error -Message "$($e.Path): $($e.Message)" -ErrorAction Continue }
    return 1
  }
  Write-Host "The plan is valid ($(@($plan.Stories).Count) stories)."
  0
}
