# Raises MiniRTC's encode ceiling from 4K (3840x2160) to 5K (5120x2880).
#
# The script looks for what the code says, not for where it says it: it does
# not depend on file, table or variable names, so it survives upstream moving
# or renaming the code. It works in four steps:
#
#   1. Every pixel ceiling written as 3840 * 2160 becomes 5120 * 2880.
#   2. Every list of resolutions that ends at 3840x2160 gets a 5120x2880 entry.
#      A list of a fixed length (std::array<T, 8>) is made one longer, wherever
#      it is declared.
#   3. Browser controllers are put back to the 4K ceiling.
#   4. A check: nothing in MiniRTC may still top out at 3840x2160 unless this
#      script knows why.
#
# If upstream expresses the limit in a way steps 1 and 2 do not recognise,
# step 4 fails the build instead of letting it quietly go back to 4K.
param(
  [Parameter(Mandatory = $true)]
  [string]$MiniRtcDir,
  [int]$Width = 5120,
  [int]$Height = 2880
)

$ErrorActionPreference = "Stop"
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

$srcDir = Join-Path $MiniRtcDir "src"
if (!(Test-Path -LiteralPath $srcDir)) {
  throw "Directory not found: src. Upstream moved it; update patch-5k.ps1."
}
$srcRoot = (Resolve-Path -LiteralPath $srcDir).Path
$sourceExtensions = @('.h', '.hh', '.hpp', '.hxx', '.c', '.cc', '.cpp', '.cxx', '.m', '.mm')

# A number as C++ writes it: 3840, 3840LL, 3840.0f, but not 13840 or 3840.5.
function Get-NumberPattern([string]$Value) {
  return "(?<![\w.])$Value(?:\.0+)?[fFuUlL]{0,3}(?![\w.])"
}
$width4K = Get-NumberPattern "3840"
$height4K = Get-NumberPattern "2160"
$area4K = Get-NumberPattern "8294400"
# The pixel count of a 4K picture: 3840 * 2160, 2160 * 3840, or 8294400.
$ceiling4K = "$width4K\s*\*\s*$height4K|$height4K\s*\*\s*$width4K|$area4K"
# A list entry for 3840x2160, with any further numeric columns: {3840, 2160, ...}
$entry4K = '\{\s*3840\s*,\s*2160(?:\s*,\s*\d+)*\s*\}'
$entryNew = "\{\s*$Width\s*,\s*$Height(?:\s*,\s*\d+)*\s*\}"

# Lines that keep 3840 * 2160 on purpose. Step 1 leaves them alone and step 4
# accepts them.
$Keep4K = @(
  # Step 3: browser controllers.
  'config\.max_frame_rate,\s*\{\},\s*3840 \* 2160\s*\)'
)
# Lines that name 3840 or 2160 without limiting anything: the file name and
# the line without its comment.
$Known4K = @(
  # Defaults, replaced by the configured size when the encoder starts.
  @{ File = 'openh264_encoder.h'; Line = '^uint32_t\s+frame_width_\s*=\s*3840;$' }
  @{ File = 'openh264_encoder.h'; Line = '^uint32_t\s+frame_height_\s*=\s*2160;$' }
)

function Get-RelPath([string]$FullName) {
  return "src/" + ($FullName.Substring($srcRoot.Length).TrimStart('\', '/') -replace '\\', '/')
}

# The source files that mention any of the 4K numbers, or the numbers that
# replace them, with their text.
function Get-Candidates {
  Get-ChildItem -LiteralPath $srcRoot -Recurse -File |
    Where-Object { $sourceExtensions -contains $_.Extension.ToLowerInvariant() } |
    Sort-Object FullName |
    ForEach-Object {
      $text = [System.IO.File]::ReadAllText($_.FullName)
      if ($text -match "3'?840|2'?160|8'?294'?400|\b$Width\b|\b$Height\b") {
        @{ Path = $_.FullName; Name = $_.Name; Rel = (Get-RelPath $_.FullName); Text = $text }
      }
    }
}

# The code on a line: no trailing comment, no C++ digit separators (3'840).
function Get-Code([string]$Line) {
  return (($Line -replace '//.*$', '') -replace "(?<=\d)'(?=\d)", '')
}

function Test-Keep4K([string]$Code) {
  foreach ($pattern in $Keep4K) { if ($Code -match $pattern) { return $true } }
  return $false
}

# --- 1. Pixel ceilings -------------------------------------------------------
# Wherever the code computes or names the pixel count of a 4K picture, it means
# "at most 4K". Raise each of them, whatever constant or function holds it.
$raised = 0
foreach ($file in @(Get-Candidates)) {
  # Split keeps the line endings as separate items, so they survive unchanged.
  $parts = [regex]::Split($file.Text, '(\r?\n)')
  $changed = $false
  for ($i = 0; $i -lt $parts.Count; $i += 2) {
    $line = $parts[$i]
    $cut = $line.IndexOf('//')
    $code = if ($cut -ge 0) { $line.Substring(0, $cut) } else { $line }
    $comment = if ($cut -ge 0) { $line.Substring($cut) } else { '' }
    if ($code -notmatch $ceiling4K -or (Test-Keep4K $code)) { continue }
    $newCode = [regex]::Replace($code, $ceiling4K, {
        param($match)
        $value = $match.Value
        if ($value -match '8294400') { return ($value -replace '8294400', "$([int64]$Width * $Height)") }
        return (($value -replace '3840', "$Width") -replace '2160', "$Height")
      })
    $parts[$i] = $newCode + $comment
    $changed = $true
    $raised++
    Write-Host "raised: $($file.Rel):$([int]($i / 2) + 1): $($newCode.Trim())"
  }
  if ($changed) { [System.IO.File]::WriteAllText($file.Path, ($parts -join ''), $utf8NoBom) }
}

# --- 2. Resolution lists -----------------------------------------------------
# MiniRTC steps the picture size up along a list of resolutions and stops at
# its last entry, so a list that ends at 3840x2160 needs one more entry. Any
# further columns of that entry (bitrates, in upstream's table) continue the
# straight line through the last two entries: that is how MiniRTC itself
# interpolates between entries, and it makes the new entry follow upstream when
# it retunes the list.
$topEntry = '(?:(?<prev>\{\s*(?<pw>\d+)\s*,\s*(?<ph>\d+)(?<pcols>(?:\s*,\s*\d+)*)\s*\})\s*,(?:[ \t]*//[^\r\n]*)?\s*)?' +
  '(?<top>\{\s*3840\s*,\s*2160(?<cols>(?:\s*,\s*\d+)*)\s*\})(?<comma>[ \t]*,)?' +
  '(?<tail>[ \t]*(?://[^\r\n]*)?)(?<nl>\r?\n)(?<close>[ \t]*\}(?:\s*\})?\s*;)'

function Get-Columns([string]$Text) {
  return @([regex]::Matches($Text, '\d+') | ForEach-Object { [double]$_.Value })
}

# Every source file with its text, read once: a list can be declared in a file
# that names no resolution at all (a header with only "extern ... kTiers;").
$script:allSources = $null
function Get-AllSources {
  if ($null -eq $script:allSources) {
    $script:allSources = @(Get-ChildItem -LiteralPath $srcRoot -Recurse -File |
      Where-Object { $sourceExtensions -contains $_.Extension.ToLowerInvariant() } |
      Sort-Object FullName |
      ForEach-Object { @{ Path = $_.FullName; Rel = (Get-RelPath $_.FullName); Text = [System.IO.File]::ReadAllText($_.FullName) } })
  }
  return $script:allSources
}

$anyEntry = '\{\s*\d+\s*,\s*\d+(?:\s*,\s*\d+)*\s*\}'

# The list that holds the entry at $Index: how its declaration fixes its
# length, if it does, and how many entries it has.
#   Tier kTiers[] = {...}            Kind 'c',     Size ''
#   Tier kTiers[8] = {...}           Kind 'c',     Size '8'
#   std::array<Tier, 8> kTiers = {{  Kind 'array', Size '8'
#   std::array<Tier, kCount> ...     Size 'kCount': not a number
function Get-ListInfo([string]$Text, [int]$Index) {
  # Walk left to the brace that opens the list.
  $depth = 0
  $open = -1
  for ($i = $Index - 1; $i -ge 0 -and $open -lt 0; $i--) {
    $ch = $Text[$i]
    if ($ch -eq '}') { $depth++ }
    elseif ($ch -eq '{') { if ($depth -gt 0) { $depth-- } else { $open = $i } }
  }
  if ($open -lt 0) { return $null }
  # std::array doubles the brace: = {{ ... }};
  for ($i = $open - 1; $i -ge 0; $i--) {
    if ($Text[$i] -eq '{') { $open = $i } elseif (![char]::IsWhiteSpace($Text[$i])) { break }
  }
  # Walk right to the brace that closes it.
  $depth = 0
  $close = -1
  for ($i = $open; $i -lt $Text.Length; $i++) {
    if ($Text[$i] -eq '{') { $depth++ }
    elseif ($Text[$i] -eq '}') { $depth--; if ($depth -eq 0) { $close = $i; break } }
  }
  if ($close -lt 0) { return $null }
  # The declaration: what stands between the previous statement and the brace.
  $headStart = $Text.LastIndexOfAny([char[]]@(';', '{', '}'), [Math]::Max($open - 1, 0)) + 1
  $head = $Text.Substring($headStart, $open - $headStart)
  $info = @{ Kind = 'none'; Name = ''; Type = ''; Size = ''; SizeIndex = -1
             Entries = [regex]::Matches($Text.Substring($open, $close - $open + 1), $anyEntry).Count }
  $array = [regex]::Match($head, 'array\s*<\s*(?<type>[^;{}]*?)\s*,\s*(?<n>[^,<>;{}]+?)\s*>\s*(?<name>[\w:]+)\s*=?\s*$')
  $plain = [regex]::Match($head, '(?<name>[\w:]+)\s*\[\s*(?<n>[^\]]*?)\s*\]\s*=?\s*$')
  $found = if ($array.Success) { $array } elseif ($plain.Success) { $plain } else { $null }
  if ($found) {
    $info.Kind = if ($array.Success) { 'array' } else { 'c' }
    $info.Name = ($found.Groups['name'].Value -split '::')[-1]
    $info.Type = $found.Groups['type'].Value
    $info.Size = $found.Groups['n'].Value
    $info.SizeIndex = $headStart + $found.Groups['n'].Index
  }
  return $info
}

# Other declarations of the same list, such as "extern const std::array<Tier,
# 8> kTiers;" in a header: the pattern that finds them, with the size in <n>.
function Get-DeclarationPattern($Info) {
  $name = [regex]::Escape($Info.Name)
  if ($Info.Kind -eq 'array') {
    $type = ([regex]::Escape($Info.Type) -replace '(\\ )+', '\s*')
    return "(?<before>array\s*<\s*$type\s*,\s*)(?<n>\d+)(?<after>\s*>\s*(?:\w+::)*$name\b)"
  }
  return "(?<before>\b$name\s*\[\s*)(?<n>\d+)(?<after>\s*\])"
}

$extended = 0
$resized = 0
foreach ($file in @(Get-Candidates)) {
  $text = $file.Text
  if ($text -match $entryNew) { continue }  # this file already has the entry
  $matches4K = [regex]::Matches($text, $topEntry)
  for ($m = $matches4K.Count - 1; $m -ge 0; $m--) {
    $match = $matches4K[$m]
    $top = @(Get-Columns $match.Groups['cols'].Value)
    $previous = @(Get-Columns $match.Groups['pcols'].Value)
    $topPixels = 3840.0 * 2160.0
    $newPixels = [double]$Width * [double]$Height
    $columns = @(for ($c = 0; $c -lt $top.Count; $c++) {
      if ($match.Groups['prev'].Success -and $previous.Count -eq $top.Count) {
        $previousPixels = [double]$match.Groups['pw'].Value * [double]$match.Groups['ph'].Value
        $slope = ($top[$c] - $previous[$c]) / ($topPixels - $previousPixels)
        $value = $top[$c] + $slope * ($newPixels - $topPixels)
        # Round like the entries it continues: 34000 and 50000 give thousands.
        $unit = 1
        while ($unit -lt 1000 -and ($top[$c] % ($unit * 10)) -eq 0 -and ($previous[$c] % ($unit * 10)) -eq 0) {
          $unit *= 10
        }
      } else {
        # No comparable entry below: keep the same amount per pixel.
        $value = $top[$c] * $newPixels / $topPixels
        $unit = 1
      }
      [int64]([math]::Round($value / $unit) * $unit)
    })

    $entry = "{" + ((@($Width, $Height) + $columns) -join ", ") + "},"
    # The indentation of the line the 4K entry is on, and its comment with the
    # name changed, if it has one ("// 4K" becomes "// 5K").
    $lineStart = $text.LastIndexOf("`n", $match.Groups['top'].Index) + 1
    $indent = [regex]::Match($text.Substring($lineStart), '^[ \t]*').Value
    $tail = $match.Groups['tail'].Value
    $note = if ($tail -match '//.*4K') { $tail -replace '4K', '5K' } else { '' }
    $newline = $match.Groups['nl'].Value

    $at = $match.Groups['nl'].Index
    $missingComma = if ($match.Groups['comma'].Success) { '' } else { ',' }
    if ($missingComma) {
      # Put the comma right after the 4K entry, before any comment.
      $text = $text.Insert($match.Groups['top'].Index + $match.Groups['top'].Length, ',')
      $at++
    }
    $text = $text.Insert($at, $newline + $indent + $entry + $note)
    $extended++
    Write-Host "extended: $($file.Rel): $entry"

    # A list of a fixed length needs room for the new entry, here and wherever
    # else it is declared. The declaration stands before the entry, so the
    # insertion above did not move it.
    $list = Get-ListInfo $file.Text $match.Groups['top'].Index
    if ($null -eq $list -or $list.Size -eq '') { continue }
    if ($list.Size -notmatch '^\d+$') {
      throw ("The list '$($list.Name)' in $($file.Rel) gets a ${Width}x${Height} entry, but its length is " +
        "'$($list.Size)', not a number. Teach patch-5k.ps1 to raise that length by one.")
    }
    $size = [int]$list.Size
    if ($size -ne $list.Entries) {
      throw ("The list '$($list.Name)' in $($file.Rel) declares $size entries but has $($list.Entries). " +
        "patch-5k.ps1 does not understand this list; read it before changing its length.")
    }
    $text = $text.Remove($list.SizeIndex, $list.Size.Length).Insert($list.SizeIndex, "$($size + 1)")
    $resized++
    Write-Host "resized: $($file.Rel): $($list.Name) from $size to $($size + 1) entries"
    $declaration = Get-DeclarationPattern $list
    foreach ($other in @(Get-AllSources)) {
      if ($other.Path -eq $file.Path) { continue }
      $otherText = [regex]::Replace($other.Text, $declaration, {
          param($found)
          if ([int]$found.Groups['n'].Value -ne $size) { return $found.Value }
          return $found.Groups['before'].Value + "$($size + 1)" + $found.Groups['after'].Value
        })
      if ($otherText -ne $other.Text) {
        [System.IO.File]::WriteAllText($other.Path, $otherText, $utf8NoBom)
        $other.Text = $otherText
        $resized++
        Write-Host "resized: $($other.Rel): $($list.Name) from $size to $($size + 1) entries"
      }
    }
  }
  if ($text -ne $file.Text) { [System.IO.File]::WriteAllText($file.Path, $text, $utf8NoBom) }
}

# --- 3. Browser controllers --------------------------------------------------
# They keep the 4K ceiling: their decoders are less predictable above it. Not
# required for the desktop client, so a mismatch only warns.
$browserFile = Join-Path $MiniRtcDir "src/transport/web_video_limits.cpp"
$browserCap = New-Object System.Text.RegularExpressions.Regex '(config\.max_frame_rate,\s*\{\},\s*)kMaxVideoPixels(\s*\))'
if (!(Test-Path -LiteralPath $browserFile)) {
  Write-Warning "browser ceiling not set (file not found): src/transport/web_video_limits.cpp"
} else {
  $text = [System.IO.File]::ReadAllText($browserFile)
  if ($text -match $Keep4K[0]) {
    Write-Host "already set: browser ceiling"
  } elseif ($browserCap.Matches($text).Count -eq 1) {
    [System.IO.File]::WriteAllText($browserFile, $browserCap.Replace($text, '${1}3840 * 2160${2}'), $utf8NoBom)
    Write-Host "set: browser ceiling stays 3840x2160: src/transport/web_video_limits.cpp"
  } else {
    Write-Warning "browser ceiling not set ($($browserCap.Matches($text).Count) matches): src/transport/web_video_limits.cpp"
  }
}

# --- 4. Check ----------------------------------------------------------------
# Steps 1 and 2 recognise the usual ways to write the limit, not every possible
# one. After them, MiniRTC must satisfy three rules; anything else stops the
# build until someone has read it.
#   a. No pixel ceiling is still 3840 * 2160, except the lines kept on purpose.
#   b. No list still ends at 3840x2160: a file with a 3840x2160 entry also has
#      a 5120x2880 one. This also stops the build when upstream adds entries
#      above 4K without a 5120x2880 one; the patch has to be thought over then.
#   c. No other line pairs 3840 or 2160 with a word for a picture size, such as
#      a width limit of its own, except the known harmless ones.
#   d. A list of a fixed length holds exactly that many entries, and every
#      declaration of it gives the same length. A wrong length does not compile.
$script:allSources = $null  # read the files again, as the steps above left them
$sizeWord = 'width|height|pixel|resolution|4k'
$problems = New-Object System.Collections.Generic.List[string]
$ceilings = 0
$lists = 0
foreach ($file in @(Get-Candidates)) {
  $hasNewEntry = $file.Text -match $entryNew
  if ($file.Text -match "$Width\s*\*\s*$Height") { $ceilings++ }
  if ($hasNewEntry) { $lists++ }
  foreach ($newEntry in [regex]::Matches($file.Text, $entryNew)) {
    $list = Get-ListInfo $file.Text $newEntry.Index
    if ($null -eq $list -or $list.Size -notmatch '^\d+$') { continue }
    if ([int]$list.Size -ne $list.Entries) {
      $problems.Add("list '$($list.Name)' declares $($list.Size) entries but has $($list.Entries):  $($file.Rel)")
    }
    $declaration = Get-DeclarationPattern $list
    foreach ($other in @(Get-AllSources)) {
      foreach ($found in [regex]::Matches($other.Text, $declaration)) {
        if ($found.Groups['n'].Value -ne $list.Size) {
          $problems.Add("list '$($list.Name)' has $($list.Size) entries in $($file.Rel) but is declared with $($found.Groups['n'].Value):  $($other.Rel)")
        }
      }
    }
  }
  $lineNumber = 0
  foreach ($line in ($file.Text -split "\r?\n")) {
    $lineNumber++
    $code = (Get-Code $line).Trim()
    $where = "  $($file.Rel):${lineNumber}: $code"
    if ($code -match $ceiling4K) {
      if (!(Test-Keep4K $code)) { $problems.Add("still a 4K ceiling:$where") }
      continue
    }
    if ($code -match $entry4K) {
      if (!$hasNewEntry) { $problems.Add("list has 3840x2160 but no ${Width}x${Height} entry:$where") }
      continue
    }
    $hasWidth = $code -match $width4K
    $hasHeight = $code -match $height4K
    if (!(($hasWidth -and $hasHeight) -or (($hasWidth -or $hasHeight) -and ($code -match $sizeWord)))) { continue }
    $known = $false
    foreach ($entry in $Known4K) {
      if ($entry.File -ceq $file.Name -and $code -match $entry.Line) { $known = $true }
    }
    if (!$known) { $problems.Add("unknown mention of 3840 or 2160:$where") }
  }
}
if ($ceilings -eq 0) {
  $problems.Add("no pixel ceiling of $Width * $Height anywhere: upstream no longer writes the limit as 3840 * 2160")
}

if ($problems.Count -gt 0) {
  throw ("MiniRTC may still be limited to 3840x2160 ($($problems.Count) finding(s)):" + [Environment]::NewLine +
    ($problems -join [Environment]::NewLine) + [Environment]::NewLine +
    "Upstream changed how it writes the limit. Read each line: teach patch-5k.ps1 to raise it, " +
    "or add it to `$Keep4K or `$Known4K if it is harmless.")
}
if ($lists -eq 0) {
  Write-Warning "no list of resolutions was found or extended; upstream may no longer use one."
}

Write-Host "check passed: $ceilings file(s) with a ${Width}x${Height} ceiling, $lists with a ${Width}x${Height} list entry."
Write-Host "5K patch applied: encode ceiling is now ${Width}x${Height} ($raised raised, $extended extended, $resized resized this run)."
