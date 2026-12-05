#Requires -Version 7.4
# Plan and registry parsing and validation. Pure logic: no I/O, no gh. Parsers never throw; problems come back as @{ Path; Message }.

function New-ApPlanError([string]$Path, [string]$Message) { @{ Path = $Path; Message = $Message } }

function ConvertTo-ApStringList($Value) {
  if ($null -eq $Value) { return , [string[]]@() }
  if ($Value -is [System.Collections.IDictionary]) { return , [string[]]@() }
  if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
    return , [string[]]@(@($Value) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
  }
  , [string[]]@([string]$Value)
}

function Get-ApMapValue($Map, [string]$Key) {
  if ($Map -isnot [System.Collections.IDictionary] -or -not $Map.Contains($Key)) { return $null }
  $v = $Map[$Key]
  if ($v -is [System.Collections.IEnumerable] -and $v -isnot [string] -and $v -isnot [System.Collections.IDictionary]) { , $v } else { $v }   # the comma stops a one-item list unrolling
}

function ConvertFrom-ApPlanStory($Raw, [int]$Index, [System.Collections.Generic.List[hashtable]]$Errors) {
  $at = "stories[$Index]"
  if ($Raw -isnot [System.Collections.IDictionary]) {
    $Errors.Add((New-ApPlanError $at 'A story must be a map with id, title, priority, size and touch.'))
    return $null
  }
  $text = { param($k) $v = Get-ApMapValue $Raw $k; if ($null -eq $v) { '' } else { ([string]$v).Trim() } }
  $story = @{
    Id        = (& $text 'id')
    Title     = (& $text 'title')
    Priority  = (& $text 'priority')
    Size      = (& $text 'size')
    Features  = (ConvertTo-ApStringList (Get-ApMapValue $Raw 'features'))
    Touch     = (ConvertTo-ApStringList (Get-ApMapValue $Raw 'touch'))
    DependsOn = (ConvertTo-ApStringList (Get-ApMapValue $Raw 'depends_on'))
    RootCause = (& $text 'root_cause')
    Approach  = (& $text 'approach')
    Test      = (& $text 'test')
    DoneWhen  = (& $text 'done_when')
  }
  if (-not $story.Id) { $Errors.Add((New-ApPlanError "$at.id" 'Missing required field: id.')) }
  if (-not $story.Title) { $Errors.Add((New-ApPlanError "$at.title" 'Missing required field: title.')) }
  if ($story.Priority -cnotin 'p0', 'p1', 'p2') { $Errors.Add((New-ApPlanError "$at.priority" "priority must be p0, p1 or p2 (got '$($story.Priority)').")) }
  if ($story.Size -cnotin 's', 'm', 'l') { $Errors.Add((New-ApPlanError "$at.size" "size must be s, m or l (got '$($story.Size)').")) }
  if (@($story.Touch | Where-Object { $_.Trim() }).Count -eq 0) { $Errors.Add((New-ApPlanError "$at.touch" 'touch must list at least one path.')) }
  $story
}

# Takes the newest comment whose body starts with the plan marker. Never throws. A comment marked Untrusted (a marker comment
# by someone other than autopilot's login, I1) is never a plan.
function Get-ApPlanFromComments {
  param([Parameter(Mandatory)][AllowEmptyCollection()][array]$Comments)
  $result = @{ Found = $false; CommentAuthor = $null; CreatedAt = $null; Url = ''; Stories = @(); Errors = @() }
  try {
    $best = $null; $bestTime = [datetime]::MinValue
    foreach ($c in $Comments) {
      if ([string](Get-ApMapValue $c 'Body') -notmatch '^\s*<!--\s*autopilot:plan\s*-->') { continue }
      if (Get-ApMapValue $c 'Untrusted') { continue }
      $t = [datetime]::MinValue
      [void][datetime]::TryParse([string](Get-ApMapValue $c 'CreatedAt'), [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)
      if ($null -eq $best -or $t -ge $bestTime) { $best = $c; $bestTime = $t }   # later list position wins a tie
    }
    if ($null -eq $best) { return $result }
    $result.Found = $true
    $result.CommentAuthor = Get-ApMapValue $best 'Author'
    $result.CreatedAt = Get-ApMapValue $best 'CreatedAt'
    $result.Url = [string](Get-ApMapValue $best 'Url')

    $errors = [System.Collections.Generic.List[hashtable]]::new()
    $fences = [regex]::Matches([string]$best.Body, '(?ms)^[ \t]*```ya?ml[ \t]*\r?\n(.*?)\r?\n?[ \t]*```[ \t]*$')
    if ($fences.Count -ne 1) {
      $errors.Add((New-ApPlanError 'plan' "The plan comment must contain exactly one yaml fenced block (found $($fences.Count))."))
    } else {
      $doc = $null
      $parsed = $true
      try { $doc = ConvertFrom-Yaml -Yaml $fences[0].Groups[1].Value -Ordered }
      catch { $parsed = $false; $errors.Add((New-ApPlanError 'plan' "The plan YAML cannot be parsed: $($_.Exception.Message)")) }
      if ($parsed) {
        $rawStories = Get-ApMapValue $doc 'stories'
        if ($null -eq $rawStories -or $rawStories -is [string] -or $rawStories -is [System.Collections.IDictionary] -or $rawStories -isnot [System.Collections.IEnumerable]) {
          $errors.Add((New-ApPlanError 'plan' 'The plan YAML must have a top-level "stories" list.'))
        } else {
          $stories = [System.Collections.Generic.List[hashtable]]::new()
          $i = 0
          foreach ($raw in @($rawStories)) {
            $s = ConvertFrom-ApPlanStory $raw $i $errors
            if ($s) { $stories.Add($s) }
            $i++
          }
          $result.Stories = $stories.ToArray()
        }
      }
    }
    $result.Errors = $errors.ToArray()
  } catch {
    $result.Errors = @(New-ApPlanError 'plan' "The plan cannot be read: $($_.Exception.Message)")
  }
  $result
}

# Accepts features as a list of maps with an id, or a map keyed by id. Never throws.
function Read-ApRegistry {
  param([AllowNull()][string]$Text)
  $result = @{ Features = @{}; Errors = @() }
  if ($null -eq $Text) { $result.Errors = @(New-ApPlanError 'registry' 'The feature registry file is missing.'); return $result }
  $errors = [System.Collections.Generic.List[hashtable]]::new()
  try {
    $doc = ConvertFrom-Yaml -Yaml $Text -Ordered
    $raw = Get-ApMapValue $doc 'features'
    $entries = [System.Collections.Generic.List[object]]::new()   # @{ Id; Map; At }
    if ($raw -is [System.Collections.IDictionary]) {
      foreach ($k in $raw.Keys) { $entries.Add(@{ Id = [string]$k; Map = $raw[$k]; At = "features.$k" }) }
    } elseif ($null -ne $raw -and $raw -isnot [string] -and $raw -is [System.Collections.IEnumerable]) {
      $i = 0
      foreach ($e in @($raw)) { $entries.Add(@{ Id = [string](Get-ApMapValue $e 'id'); Map = $e; At = "features[$i]" }); $i++ }
    } else {
      $errors.Add((New-ApPlanError 'registry' 'The registry must have a top-level "features" list or map.'))
    }
    foreach ($e in $entries) {
      if (-not $e.Id.Trim()) { $errors.Add((New-ApPlanError "$($e.At).id" 'A feature needs an id.')); continue }
      if ($result.Features.ContainsKey($e.Id)) { $errors.Add((New-ApPlanError "$($e.At).id" "Duplicate feature id '$($e.Id)'.")); continue }
      $card = Get-ApMapValue $e.Map 'card'
      $result.Features[$e.Id] = @{ Paths = (ConvertTo-ApStringList (Get-ApMapValue $e.Map 'paths')); Card = $(if ($null -eq $card) { '' } else { [string]$card }) }
    }
  } catch {
    $result.Features = @{}
    $errors.Add((New-ApPlanError 'registry' "The registry YAML cannot be parsed: $($_.Exception.Message)"))
  }
  $result.Errors = $errors.ToArray()
  $result
}

# Text before the first wildcard, e.g. 'src/billing/*.ts' -> 'src/billing/'.
function Get-ApStaticPrefix([string]$Path) {
  $i = $Path.IndexOf('*')
  if ($i -lt 0) { $Path } else { $Path.Substring(0, $i) }
}

function ConvertTo-ApGlobRegex([string]$Glob) {
  $sb = [System.Text.StringBuilder]::new('^')
  $i = 0
  while ($i -lt $Glob.Length) {
    if ($Glob[$i] -eq '*') {
      if ($i + 1 -lt $Glob.Length -and $Glob[$i + 1] -eq '*') {
        $afterStar = $i + 2
        if ($afterStar -lt $Glob.Length -and $Glob[$afterStar] -eq '/') { [void]$sb.Append('(?:.*/)?'); $i = $afterStar + 1; continue }
        # a '/**' at the very end was already emitted as '/' + '**'; fold it back into the optional tail
        if ($afterStar -eq $Glob.Length -and $sb.Length -gt 1 -and $sb[$sb.Length - 1] -eq '/') {
          $sb.Length = $sb.Length - 1
          [void]$sb.Append('(?:/.*)?'); $i = $afterStar; continue
        }
        [void]$sb.Append('.*'); $i = $afterStar; continue
      }
      [void]$sb.Append('[^/]*'); $i++; continue
    }
    [void]$sb.Append([regex]::Escape([string]$Glob[$i])); $i++
  }
  [void]$sb.Append('$')
  $sb.ToString()
}

function Test-ApPathOverlap {
  param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$A, [Parameter(Mandatory, Position = 1)][AllowEmptyString()][string]$B)
  if (-not $A.Trim() -or -not $B.Trim()) { return $true }   # malformed: err towards overlap
  $aGlob = $A.Contains('*'); $bGlob = $B.Contains('*')
  if (-not $aGlob -and -not $bGlob) {
    if ($A -ceq $B) { return $true }
    # defence in depth: a folder written as a literal ('src/billing' or 'src/billing/') covers what is inside it
    $dirA = if ($A.EndsWith('/')) { $A } else { "$A/" }
    $dirB = if ($B.EndsWith('/')) { $B } else { "$B/" }
    return [bool]($B.StartsWith($dirA, [StringComparison]::Ordinal) -or $A.StartsWith($dirB, [StringComparison]::Ordinal))
  }
  if ($aGlob -xor $bGlob) {
    $glob, $lit = if ($aGlob) { $A, $B } else { $B, $A }
    return [bool]([regex]::IsMatch($lit, (ConvertTo-ApGlobRegex $glob), [Text.RegularExpressions.RegexOptions]::CultureInvariant))
  }
  $pa = Get-ApStaticPrefix $A; $pb = Get-ApStaticPrefix $B
  [bool]($pa.StartsWith($pb, [StringComparison]::Ordinal) -or $pb.StartsWith($pa, [StringComparison]::Ordinal))
}

# Returns a message when a touch entry is malformed, else $null.
function Get-ApTouchShapeError([string]$Path) {
  if (-not $Path.Trim()) { return 'A touch path must not be empty.' }
  if ($Path -ne $Path.Trim()) { return "Path '$Path' must not have leading or trailing whitespace." }
  if ($Path.StartsWith('/') -or $Path.Contains('\')) { return "Path '$Path' must be repo-relative with forward slashes." }
  if ($Path -match '[?\[\]{}]') { return "Path '$Path' uses an unsupported glob character; only * and ** are allowed." }
  if ($Path.EndsWith('/')) { return "Path '$Path' must not end with '/'; use a file path or a glob such as 'folder/**'." }
  if (@($Path -split '/' | Where-Object { $_ -in '', '.', '..' }).Count -gt 0) { return "Path '$Path' must not contain empty, '.' or '..' segments." }
  $null
}

function Test-ApPlan {
  param(
    [Parameter(Mandatory)][hashtable]$Plan,
    [Parameter(Mandatory)][hashtable]$Registry,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$RepoFiles,
    [Parameter(Mandatory)][int]$MaxStories
  )
  $errors = [System.Collections.Generic.List[hashtable]]::new()
  $stories = @($Plan.Stories)
  if ($stories.Count -eq 0) { $errors.Add((New-ApPlanError 'stories' 'The plan has no stories.')) }
  if ($stories.Count -gt $MaxStories) { $errors.Add((New-ApPlanError 'stories' "The plan has $($stories.Count) stories; the maximum is $MaxStories. Split the issue instead.")) }

  $folders = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($f in $RepoFiles) {
    $parts = $f.Split('/')
    for ($n = 1; $n -lt $parts.Count; $n++) { [void]$folders.Add(($parts[0..($n - 1)] -join '/')) }
  }
  $files = [System.Collections.Generic.HashSet[string]]::new([string[]]@($RepoFiles), [StringComparer]::Ordinal)
  $features = if ($Registry.Features) { $Registry.Features } else { @{} }

  $ids = @{}   # id -> first index
  for ($i = 0; $i -lt $stories.Count; $i++) {
    $s = $stories[$i]
    $at = "stories[$i]"
    if ($s.Id -cnotmatch '^s\d+$') { $errors.Add((New-ApPlanError "$at.id" "id '$($s.Id)' must look like s1, s2, ...")) }
    if ($ids.ContainsKey($s.Id)) { $errors.Add((New-ApPlanError "$at.id" "Duplicate story id '$($s.Id)'.")) } else { $ids[$s.Id] = $i }

    for ($j = 0; $j -lt @($s.DependsOn).Count; $j++) {
      if (@($stories | ForEach-Object { $_.Id }) -cnotcontains $s.DependsOn[$j]) {
        $errors.Add((New-ApPlanError "$at.depends_on[$j]" "depends_on names '$($s.DependsOn[$j])', which is not a story in this plan."))
      }
    }
    for ($j = 0; $j -lt @($s.Features).Count; $j++) {
      if (-not $features.ContainsKey($s.Features[$j])) { $errors.Add((New-ApPlanError "$at.features[$j]" "Feature '$($s.Features[$j])' is not in the registry.")) }
    }
    for ($j = 0; $j -lt @($s.Touch).Count; $j++) {
      $p = $s.Touch[$j]; $tp = "$at.touch[$j]"
      $shape = Get-ApTouchShapeError $p
      if ($shape) { $errors.Add((New-ApPlanError $tp $shape)); continue }
      if ($p.Contains('*')) {
        $prefix = Get-ApStaticPrefix $p
        $folder = if ($prefix.Contains('/')) { $prefix.Substring(0, $prefix.LastIndexOf('/')) } else { '' }
        if ($folder -and -not $folders.Contains($folder)) { $errors.Add((New-ApPlanError $tp "Glob '$p' is under folder '$folder', which does not exist.")) }
      } else {
        $parent = if ($p.Contains('/')) { $p.Substring(0, $p.LastIndexOf('/')) } else { '' }
        if ($folders.Contains($p)) { $errors.Add((New-ApPlanError $tp "Path '$p' is a folder; use '$p/**' to touch everything in it.")); continue }
        if (-not $files.Contains($p) -and $parent -and -not $folders.Contains($parent)) {
          $errors.Add((New-ApPlanError $tp "Path '$p' does not exist and neither does its folder '$parent'."))
        }
      }
    }
  }

  # Cycle detection (DFS, white/grey/black). A cycle is reported on the story where the DFS re-enters it.
  $byId = @{}
  foreach ($s in $stories) { if (-not $byId.ContainsKey($s.Id)) { $byId[$s.Id] = $s } }
  $state = @{}
  $visit = $null
  $visit = {
    param($id)
    $state[$id] = 1
    foreach ($d in @($byId[$id].DependsOn)) {
      if (-not $byId.ContainsKey($d)) { continue }
      if ($state[$d] -eq 1) {
        $errors.Add((New-ApPlanError "stories[$($ids[$d])].depends_on" "Dependency cycle through '$d'."))
      } elseif (-not $state.ContainsKey($d)) { & $visit $d }
    }
    $state[$id] = 2
  }
  foreach ($s in $stories) { if (-not $state.ContainsKey($s.Id)) { & $visit $s.Id } }

  , $errors.ToArray()
}
