#Requires -Version 7.4
# Scope check. Pure logic: compares a PR's changed files with its story's touch set. No I/O, no gh.

# Does a changed file fall under any of these patterns (a file path or a glob)?
function Test-ApScopeCovered([string]$File, [string[]]$Patterns) {
  foreach ($p in $Patterns) { if ($p -and (Test-ApPathOverlap $File $p)) { return $true } }
  $false
}

# Result: 'ok' (everything inside Touch or AllowedExtra), 'widen' (some files outside, free), or 'clash' (an outside file
# overlaps another in-flight story). StoryKey ('<issue>/<story>') names this story so it never clashes with itself.
function Test-ApScope {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ChangedFiles,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Touch,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$AllowedExtra,
    [Parameter(Mandatory)][AllowEmptyCollection()][array]$InFlight,
    [string]$StoryKey = ''
  )
  $allowed = @($Touch) + @($AllowedExtra)
  $outside = [string[]]@($ChangedFiles | Where-Object { -not (Test-ApScopeCovered $_ $allowed) })
  $others = @($InFlight | Where-Object { "$($_.Issue)/$($_.StoryId)" -cne $StoryKey })
  $clash = [System.Collections.Generic.List[object]]::new()
  foreach ($f in $others) {
    foreach ($path in $outside) {
      if (Test-ApScopeCovered $path @($f.Touch)) { $clash.Add($f); break }
    }
  }
  $result = if ($clash.Count) { 'clash' } elseif ($outside.Count) { 'widen' } else { 'ok' }
  @{ Result = $result; Outside = $outside; ClashWith = @($clash) }
}
