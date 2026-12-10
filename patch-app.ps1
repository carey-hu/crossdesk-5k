# Patches CrossDesk's own source (not MiniRTC) for the 5K builds.
#
#   hidpi    Headless Macs. The virtual display CrossDesk creates when no
#            monitor is attached becomes HiDPI (Retina) and reaches 5120x2880.
#            Optional: if upstream rewrites that code the set is skipped with a
#            warning and the build goes on with upstream's display.
#
#   channel  Only with -UpdateHost. The app looks for updates on, and downloads
#            installers from, this repository's own host instead of upstream's.
#            Required: a build that was asked for its own update channel must
#            not ship pointing at upstream's, so a mismatch fails the build.
#
# A set is applied completely or not at all, and every edit in it must match
# the upstream source exactly once. Running the script twice changes nothing.
param(
  [Parameter(Mandatory = $true)]
  [string]$SourceDir,
  # Host that serves version.json and the installers, e.g. update.example.com.
  [string]$UpdateHost = "",
  # Receives the names of the optional sets that were skipped, one per line.
  [string]$ReportPath = ""
)

$ErrorActionPreference = "Stop"
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
$skipped = New-Object System.Collections.Generic.List[string]

function Invoke-EditSet {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    # Each edit: RelPath and Pattern, then either Require = $true (the pattern
    # only has to be there) or Replacement and DonePattern.
    [Parameter(Mandatory = $true)][hashtable[]]$Edits,
    [switch]$Optional
  )

  $texts = @{}
  $changed = @{}
  $problems = New-Object System.Collections.Generic.List[string]
  foreach ($edit in $Edits) {
    $path = Join-Path $SourceDir $edit.RelPath
    if (!$texts.ContainsKey($path)) {
      if (!(Test-Path -LiteralPath $path)) {
        $problems.Add("file not found: $($edit.RelPath)")
        continue
      }
      $texts[$path] = [System.IO.File]::ReadAllText($path)
    }
    $text = $texts[$path]
    if (!$edit.Require -and [regex]::IsMatch($text, $edit.DonePattern)) { continue }

    $rx = New-Object System.Text.RegularExpressions.Regex $edit.Pattern
    $count = $rx.Matches($text).Count
    if ($count -ne 1) {
      $problems.Add("expected exactly 1 match in $($edit.RelPath), found ${count}: $($edit.Pattern)")
      continue
    }
    if ($edit.Require) { continue }
    $texts[$path] = $rx.Replace($text, $edit.Replacement)
    $changed[$path] = $edit.RelPath
  }

  if ($problems.Count -gt 0) {
    $details = $problems -join [Environment]::NewLine
    if ($Optional) {
      # GitHub Actions shows this as an annotation on the run.
      Write-Host "::warning::patch-app.ps1 skipped '$Name': upstream changed the code it edits."
      Write-Warning ("skipped '$Name':" + [Environment]::NewLine + $details)
      $skipped.Add($Name)
      return
    }
    throw ("Cannot apply '$Name'. Upstream changed this code; update patch-app.ps1." +
      [Environment]::NewLine + $details)
  }

  foreach ($path in $changed.Keys) {
    [System.IO.File]::WriteAllText($path, $texts[$path], $utf8NoBom)
    Write-Host "patched ($Name): $($changed[$path])"
  }
  if ($changed.Count -eq 0) { Write-Host "already patched ($Name)" }
}

# --- hidpi -------------------------------------------------------------------
# Upstream's virtual display is 1x only and stops at 3840x2160. With HiDPI on,
# macOS offers each mode that fits twice into the pixel limit as a Retina mode:
# 1920x1080 is backed by 3840x2160 pixels and 2560x1440 by 5120x2880. The
# privacy screen (serial 2) is created by the same function and stays 1x.
$headless = "apps/desktop/src/platform/macos/virtual_display/headless_display.mm"
Invoke-EditSet -Optional -Name "hidpi" -Edits @(
  # The HiDPI edit below relies on this parameter name.
  @{ RelPath = $headless; Require = $true
     Pattern = 'CDVirtualDisplay\*\s+CreateDisplay\(unsigned\s+serial\s*=\s*1\)' }
  # Pixel limit: 5120 wide, and 5120 * 9 / 16 = 2880 high.
  @{ RelPath = $headless
     Pattern = '(constexpr\s+uint32_t\s+kMaxDisplayWidth\s*=\s*)3840(\s*;)'
     Replacement = '${1}5120${2}'
     DonePattern = 'kMaxDisplayWidth\s*=\s*5120\s*;' }
  @{ RelPath = $headless
     Pattern = '(settings\.hiDPI\s*=\s*)NO(\s*;)'
     Replacement = '${1}serial == 1 ? YES : NO${2}'
     DonePattern = 'settings\.hiDPI\s*=\s*serial\s*==\s*1\s*\?\s*YES\s*:\s*NO\s*;' }
  # Keep 1080p first (upstream's preferred mode) and keep 4K now that
  # kMaxDisplayWidth means 5K.
  @{ RelPath = $headless
     Pattern = '(for\s*\(NSUInteger\s+width\s*:\s*\{)1920u,\s*kMaxDisplayWidth,\s*2560u,\s*1600u,\s*1280u(\}\))'
     Replacement = '${1}1920u, 2560u, 3840u, kMaxDisplayWidth, 1600u, 1280u${2}'
     DonePattern = '\{1920u,\s*2560u,\s*3840u,\s*kMaxDisplayWidth,\s*1600u,\s*1280u\}' }
  # If macOS refuses the HiDPI configuration, fall back to upstream's plain
  # one instead of losing the virtual display.
  @{ RelPath = $headless
     Pattern = '(settings\.modes\s*=\s*standardModes;[ \t]*(\r?\n))([ \t]*)return\s+\[screen applySettings:settings\]\s*\?\s*screen\s*:\s*nil;'
     Replacement = ('${1}${3}if ([screen applySettings:settings]) return screen;${2}' +
       '${3}// 5K build: macOS refused the HiDPI configuration; use the plain one.${2}' +
       '${3}settings.hiDPI = NO;${2}' +
       '${3}return [screen applySettings:settings] ? screen : nil;')
     DonePattern = 'settings\.hiDPI\s*=\s*NO;\s*\r?\n\s*return\s+\[screen applySettings:settings\]' }
)

# --- channel -----------------------------------------------------------------
# The app fetches https://<host>/version.json and downloads the installer from
# https://<host>/<file name>. Both are constants; the signature check uses the
# public key given to the build as CROSSDESK_UPDATE_PUBLIC_KEY.
if ($UpdateHost -ne "") {
  if ($UpdateHost -cnotmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') {
    throw "UpdateHost must be a bare lowercase host name such as update.example.com, got '$UpdateHost'."
  }
  $hostPattern = [regex]::Escape($UpdateHost)
  Invoke-EditSet -Name "channel" -Edits @(
    @{ RelPath = "apps/desktop/src/version_checker/version_checker.h"
       Pattern = '(inline\s+constexpr\s+char\s+kUpdateServerHost\[\]\s*=\s*")version\.crossdesk\.cn("\s*;)'
       Replacement = ('${1}' + $UpdateHost + '${2}')
       DonePattern = ('kUpdateServerHost\[\]\s*=\s*"' + $hostPattern + '"\s*;') }
    @{ RelPath = "apps/desktop/src/updater/update_core.cpp"
       Pattern = '(constexpr\s+const\s+char\*\s+kDownloadOrigin\s*=\s*")https://downloads\.crossdesk\.cn("\s*;)'
       Replacement = ('${1}https://' + $UpdateHost + '${2}')
       DonePattern = ('kDownloadOrigin\s*=\s*"https://' + $hostPattern + '"\s*;') }
  )
} else {
  Write-Host "no update host given: the app keeps upstream's update channel."
}

if ($ReportPath -ne "") {
  [System.IO.File]::WriteAllLines($ReportPath, $skipped, $utf8NoBom)
}
if ($skipped.Count -gt 0) {
  Write-Host "App patches applied, except: $($skipped -join ', ')."
} else {
  Write-Host "App patches applied."
}
