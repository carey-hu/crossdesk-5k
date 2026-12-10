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

# 2. Resolution ladder. Step-wise upgrades stop at its last entry, so 4K must
#    no longer be the top tier.
Edit-Source `
  -RelPath "src/media/resolution_adapter/resolution_adapter.cpp" `
  -Pattern '(kResolutionSteps\[\]\s*=\s*\{(?:(?!\};)[\s\S])*?\{3840,\s*2160\},[^\r\n]*)(\r?\n)(\s*\};)' `
  -Replacement ('${1}${2}' + "    {$Width, $Height},  // 5K" + '${2}${3}') `
  -DonePattern "\{$Width,\s*$Height\},"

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
  # A step of the resolution ladder, now below the 5K step added in edit 2.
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
