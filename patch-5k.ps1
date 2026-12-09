# Raises MiniRTC's encode ceiling from 4K (3840x2160) to 5K (5120x2880).
#
# Every edit must match the upstream source exactly once. If upstream rewrites
# the code, the script throws and the build fails instead of silently shipping
# an unpatched binary.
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

Write-Host "5K patch applied: encode ceiling is now ${Width}x${Height}."
