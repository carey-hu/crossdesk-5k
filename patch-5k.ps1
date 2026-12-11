# Raises MiniRTC's encode ceiling from 4K (3840x2160) to 5K (5120x2880).
#
# Every edit must match the upstream source exactly once. If upstream rewrites
# the code, the script throws and the build fails instead of silently shipping
# an unpatched binary.
#
# After the edits, the script also fails if MiniRTC spells out 3840x2160
# anywhere it does not already know about (see step 4).
param(
  [Parameter(Mandatory = $true)]
  [string]$MiniRtcDir,
  [int]$Width = 5120,
  [int]$Height = 2880
)

$ErrorActionPreference = "Stop"
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Edit-Source {
  param(
    [Parameter(Mandatory = $true)][string]$RelPath,
    [Parameter(Mandatory = $true)][string]$Pattern,
    [Parameter(Mandatory = $true)][string]$Replacement,
    [Parameter(Mandatory = $true)][string]$DonePattern,
    [switch]$Optional
  )

  $path = Join-Path $MiniRtcDir $RelPath
  if (!(Test-Path -LiteralPath $path)) {
    if ($Optional) { Write-Warning "skipped (file not found): $RelPath"; return }
    throw "File not found: $RelPath. Upstream moved it; update patch-5k.ps1."
  }

  $text = [System.IO.File]::ReadAllText($path)
  if ([regex]::IsMatch($text, $DonePattern)) {
    Write-Host "already patched: $RelPath"
    return
  }

  $rx = New-Object System.Text.RegularExpressions.Regex $Pattern
  $count = $rx.Matches($text).Count
  if ($count -ne 1) {
    if ($Optional) { Write-Warning "skipped ($count matches): $RelPath"; return }
    throw "Expected exactly 1 match in $RelPath, found $count. Upstream changed this code; update patch-5k.ps1."
  }

  [System.IO.File]::WriteAllText($path, $rx.Replace($text, $Replacement), $utf8NoBom)
  Write-Host "patched: $RelPath"
}

# 1. Pixel ceiling used by the highest quality level.
Edit-Source `
  -RelPath "src/media/resolution_adapter/video_resolution_limit.h" `
  -Pattern '(inline\s+constexpr\s+int\s+kMaxVideoPixels\s*=\s*)3840\s*\*\s*2160(\s*;)' `
  -Replacement ('${1}' + "$Width * $Height" + '${2}') `
  -DonePattern "kMaxVideoPixels\s*=\s*$Width\s*\*\s*$Height\s*;"

# Adds a tier for the new ceiling to MiniRTC's table of screen bitrates.
#
# The table lists, per resolution, the recommended and the maximum bitrate at
# 60 fps, and MiniRTC interpolates in a straight line between two tiers. The
# new tier continues the line through the last two tiers, so it carries
# upstream's own tuning forward instead of numbers chosen here: if upstream
# retunes the table, the new tier follows.
function Add-ScreenBitrateTier {
  param([Parameter(Mandatory = $true)][string]$RelPath)

  $path = Join-Path $MiniRtcDir $RelPath
  $text = [System.IO.File]::ReadAllText($path)
  if ([regex]::IsMatch($text, "\{\s*$Width,\s*$Height,\s*\d+,\s*\d+\s*\},")) {
    Write-Host "already patched: $RelPath (tier)"
    return
  }

  $table = [regex]::Match($text,
    'kScreenBitrateTiers\[\]\s*=\s*\{(?<body>(?:(?!\};)[\s\S])*?,)[ \t]*(?<nl>\r?\n)(?<close>[ \t]*\};)')
  $tiers = [regex]::Matches($table.Groups['body'].Value,
    '\{\s*(\d+),\s*(\d+),\s*(\d+),\s*(\d+)\s*\}')
  if (!$table.Success -or $tiers.Count -lt 2) {
    throw "Cannot read kScreenBitrateTiers in $RelPath. Upstream changed this code; update patch-5k.ps1."
  }
  $top = $tiers[$tiers.Count - 1]
  $below = $tiers[$tiers.Count - 2]
  if ($top.Groups[1].Value -ne '3840' -or $top.Groups[2].Value -ne '2160') {
    throw ("The top tier in $RelPath is $($top.Groups[1].Value)x$($top.Groups[2].Value), not 3840x2160. " +
      "Upstream changed the table; update patch-5k.ps1.")
  }

  $topPixels = [double]$top.Groups[1].Value * [double]$top.Groups[2].Value
  $belowPixels = [double]$below.Groups[1].Value * [double]$below.Groups[2].Value
  $newPixels = [double]$Width * [double]$Height
  if ($newPixels -le $topPixels -or $topPixels -le $belowPixels) {
    throw "Cannot extend kScreenBitrateTiers in $RelPath to ${Width}x${Height}."
  }
  # Columns 3 and 4: recommended and maximum kbps at 60 fps, rounded like
  # upstream's own entries.
  $values = foreach ($column in 3, 4) {
    $topValue = [double]$top.Groups[$column].Value
    $slope = ($topValue - [double]$below.Groups[$column].Value) / ($topPixels - $belowPixels)
    [int]([math]::Round(($topValue + $slope * ($newPixels - $topPixels)) / 1000.0) * 1000)
  }

  $newline = $table.Groups['nl'].Value
  $tier = "    {$Width, $Height, $($values[0]), $($values[1])},"
  $at = $table.Groups['nl'].Index
  $text = $text.Substring(0, $at) + $newline + $tier + $text.Substring($at)
  [System.IO.File]::WriteAllText($path, $text, $utf8NoBom)
  Write-Host "patched: $RelPath (tier ${Width}x${Height}: $($values[0]) / $($values[1]) kbps at 60 fps)"
}

# 2. The ceiling of the highest quality level, and the top of the resolution
#    ladder. Step-wise upgrades stop at the ladder's last entry, so 4K must no
#    longer be the top tier.
$tiersHeader = "src/api/screen_bitrate.h"
if (Test-Path -LiteralPath (Join-Path $MiniRtcDir $tiersHeader)) {
  # Upstream v1.7.10 and later: the ladder is a table of bitrate tiers, and
  # each quality level has its own pixel ceiling next to it.
  Edit-Source `
    -RelPath $tiersHeader `
    -Pattern '(case\s+MiniRtcVideoQualityHigh:\s*return\s+)3840\s*\*\s*2160(\s*;)' `
    -Replacement ('${1}' + "$Width * $Height" + '${2}') `
    -DonePattern "MiniRtcVideoQualityHigh:\s*return\s+$Width\s*\*\s*$Height\s*;"
  Add-ScreenBitrateTier -RelPath $tiersHeader
} else {
  # Up to upstream v1.7.9: a plain list of resolution steps.
  Edit-Source `
    -RelPath "src/media/resolution_adapter/resolution_adapter.cpp" `
    -Pattern '(kResolutionSteps\[\]\s*=\s*\{(?:(?!\};)[\s\S])*?\{3840,\s*2160\},[^\r\n]*)(\r?\n)(\s*\};)' `
    -Replacement ('${1}${2}' + "    {$Width, $Height},  // 5K" + '${2}${3}') `
    -DonePattern "\{$Width,\s*$Height\},"
}

# 3. Browser controllers keep the 4K ceiling: their decoders are less
#    predictable above it. Not required for the desktop client.
Edit-Source -Optional `
  -RelPath "src/transport/web_video_limits.cpp" `
  -Pattern '(config\.max_frame_rate,\s*\{\},\s*)kMaxVideoPixels(\s*\))' `
  -Replacement '${1}3840 * 2160${2}' `
  -DonePattern 'config\.max_frame_rate,\s*\{\},\s*3840 \* 2160'

# 4. Look for 4K limits this script does not know about.
#
#    The edits above fail when upstream rewrites the code they target, but
#    they cannot notice a second ceiling added somewhere else: the build would
#    succeed and quietly go back to 4K. So every line of MiniRTC that still
#    spells out 3840x2160 must be one of the known, harmless ones listed here.
#    Anything else stops the build until someone has read it.
#
#    This catches the usual spellings, not every possible way to write a
#    limit. Each entry is the file name, the line without its comment, and how
#    many times it may appear.
$Known4K = @(
  # A step of the resolution ladder, now below the 5K step added in edit 2:
  # the bitrate tier from v1.7.10 on, the plain step before that. The tier
  # shares its line with other tiers.
  @{ File = 'screen_bitrate.h'
     Line = '^(\{\d+,\s*\d+,\s*\d+,\s*\d+\},\s*)*\{3840,\s*2160,\s*\d+,\s*\d+\},(\s*\{\d+,\s*\d+,\s*\d+,\s*\d+\},)*$'
     Max = 1; Seen = 0 }
  @{ File = 'resolution_adapter.cpp'; Line = '^\{\s*3840,\s*2160\s*\},$'; Max = 1; Seen = 0 }
  # Defaults, replaced by the configured size when the encoder starts.
  @{ File = 'openh264_encoder.h'; Line = '^uint32_t\s+frame_width_\s*=\s*3840;$'; Max = 1; Seen = 0 }
  @{ File = 'openh264_encoder.h'; Line = '^uint32_t\s+frame_height_\s*=\s*2160;$'; Max = 1; Seen = 0 }
  # Edit 3: browser controllers stay at 4K on purpose.
  @{ File = 'web_video_limits.cpp'; Line = '^config\.max_frame_rate,\s*\{\},\s*3840 \* 2160\);$'; Max = 1; Seen = 0 }
)

$srcDir = Join-Path $MiniRtcDir "src"
if (!(Test-Path -LiteralPath $srcDir)) {
  throw "Directory not found: src. Upstream moved it; update patch-5k.ps1."
}
$srcRoot = (Resolve-Path -LiteralPath $srcDir).Path

# A number as C++ writes it: 3840, 3840LL, 3840.0f, but not 13840 or 3840.5.
function Get-NumberPattern([string]$Value) {
  return "(?<![\w.])$Value(?:\.0+)?[fFuUlL]{0,3}(?![\w.])"
}
$width4K = Get-NumberPattern "3840"
$height4K = Get-NumberPattern "2160"
$area4K = Get-NumberPattern "8294400"
$sizeWord = 'width|height|pixel|resolution|4k'
$sourceExtensions = @('.h', '.hh', '.hpp', '.hxx', '.c', '.cc', '.cpp', '.cxx', '.m', '.mm')

$unknown = New-Object System.Collections.Generic.List[string]
$knownCount = 0
$sourceFiles = Get-ChildItem -LiteralPath $srcRoot -Recurse -File |
  Where-Object { $sourceExtensions -contains $_.Extension.ToLowerInvariant() } |
  Sort-Object FullName
foreach ($file in $sourceFiles) {
  $text = [System.IO.File]::ReadAllText($file.FullName)
  # Most files mention none of the numbers; skip them without a line scan.
  if ($text -notmatch "3'?840|2'?160|8'?294'?400") { continue }

  $relPath = $file.FullName.Substring($srcRoot.Length).TrimStart('\', '/') -replace '\\', '/'
  $lineNumber = 0
  foreach ($line in ($text -split "\r?\n")) {
    $lineNumber++
    # Drop the trailing comment and C++ digit separators (3'840).
    $code = (($line -replace '//.*$', '') -replace "(?<=\d)'(?=\d)", '').Trim()
    $hasWidth = $code -match $width4K
    $hasHeight = $code -match $height4K
    # Both numbers on one line, their product, or one of them next to a word
    # that says it is a picture size.
    $suspect = ($hasWidth -and $hasHeight) -or ($code -match $area4K) -or
      (($hasWidth -or $hasHeight) -and ($code -match $sizeWord))
    if (!$suspect) { continue }

    $isKnown = $false
    foreach ($known in $Known4K) {
      if ($known.File -ceq $file.Name -and $known.Seen -lt $known.Max -and $code -match $known.Line) {
        $known.Seen++
        $isKnown = $true
        break
      }
    }
    if ($isKnown) { $knownCount++ } else { $unknown.Add("  src/${relPath}:${lineNumber}: $code") }
  }
}

if ($unknown.Count -gt 0) {
  $found = $unknown -join [Environment]::NewLine
  throw ("MiniRTC spells out 3840x2160 in $($unknown.Count) place(s) patch-5k.ps1 does not know:" +
    [Environment]::NewLine + $found + [Environment]::NewLine +
    "Upstream may have added another 4K ceiling. Read each line: if it limits the encoded size, " +
    "patch it in this script; if it is harmless, add it to `$Known4K.")
}
Write-Host "4K scan: $knownCount known line(s), nothing new."

Write-Host "5K patch applied: encode ceiling is now ${Width}x${Height}."
