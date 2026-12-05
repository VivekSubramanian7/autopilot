#Requires -Version 7.4
$script:ApSecretPatterns = @(
  'ghp_[A-Za-z0-9]{20,}'
  'gho_[A-Za-z0-9]{20,}'
  'ghs_[A-Za-z0-9]{20,}'
  'github_pat_[A-Za-z0-9_]{20,}'
  'sk-ant-[A-Za-z0-9_-]{20,}'
  'Bearer\s+[A-Za-z0-9._-]{20,}'
)
$script:ApSecretRegex = [regex]::new('(?:' + ($script:ApSecretPatterns -join '|') + ')')

function ConvertFrom-ApDuration {
  [CmdletBinding()]
  [OutputType([TimeSpan])]
  param([Parameter(Mandatory)][string]$Value)
  if ($Value -notmatch '^(\d+)(m|h|d)$') {
    throw (New-ApError -Id 'ApConfigError' -Message "Invalid duration '$Value': expected a number followed by m, h or d (for example 15m, 2h, 7d).")
  }
  $n = [double]$Matches[1]
  switch ($Matches[2]) {
    'm' { [TimeSpan]::FromMinutes($n) }
    'h' { [TimeSpan]::FromHours($n) }
    'd' { [TimeSpan]::FromDays($n) }
  }
}

function Merge-ApHashtable {
  [CmdletBinding()]
  [OutputType([System.Collections.Specialized.OrderedDictionary])]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$Base,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Override
  )
  $result = [ordered]@{}
  foreach ($k in $Base.Keys) {
    $v = $Base[$k]
    # Plain if-statement, not an if-expression: an expression would unroll arrays (one item becomes a scalar, none becomes $null).
    if ($v -is [System.Collections.IDictionary]) { $result[$k] = Merge-ApHashtable -Base $v -Override @{} } else { $result[$k] = $v }
  }
  foreach ($k in $Override.Keys) {
    $v = $Override[$k]
    if ($v -is [System.Collections.IDictionary] -and $result.Contains($k) -and $result[$k] -is [System.Collections.IDictionary]) {
      $result[$k] = Merge-ApHashtable -Base $result[$k] -Override $v
    } elseif ($v -is [System.Collections.IDictionary]) {
      $result[$k] = Merge-ApHashtable -Base $v -Override @{}
    } else {
      $result[$k] = $v
    }
  }
  $result
}

function Test-ApContainsSecret {
  [CmdletBinding()]
  [OutputType([bool])]
  param([AllowNull()][AllowEmptyString()][string]$Text)
  if ([string]::IsNullOrEmpty($Text)) { return $false }
  $script:ApSecretRegex.IsMatch($Text)
}

function Protect-ApText {
  [CmdletBinding()]
  [OutputType([string])]
  param([AllowNull()][AllowEmptyString()][string]$Text)
  if ([string]::IsNullOrEmpty($Text)) { return '' }
  $script:ApSecretRegex.Replace($Text, '[REDACTED]')
}

# Text for a terminal: every C0 and C1 control character (and DEL) becomes a visible \xHH escape, so a file name or other
# text someone else wrote cannot move the cursor, recolour the screen or fake a line. Tabs and newlines are escaped too.
function ConvertTo-ApPrintable {
  [CmdletBinding()]
  [OutputType([string])]
  param([AllowNull()][AllowEmptyString()][string]$Text)
  if ([string]::IsNullOrEmpty($Text)) { return '' }
  [regex]::Replace($Text, '[\x00-\x1f\x7f-\x9f]', { param($m) '\x{0:x2}' -f [int][char]$m.Value })
}

# Writes UTF-8 text (no BOM) atomically: a temp file in the same folder, then one move over the target. Creates the folder.
function Write-ApFileAtomic {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
  $full = [IO.Path]::GetFullPath($Path)
  $dir = Split-Path -Parent $full
  [void][IO.Directory]::CreateDirectory($dir)
  $tmp = Join-Path $dir ".$(Split-Path -Leaf $full).$([guid]::NewGuid().ToString('N')).tmp"
  try {
    [IO.File]::WriteAllText($tmp, $Text, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tmp, $full, $true)
  } finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  }
}
