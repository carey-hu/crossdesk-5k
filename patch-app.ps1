# Patches CrossDesk's own source (not MiniRTC) for the 5K builds.
#
#   hidpi    Headless Macs. The virtual display CrossDesk creates when no
#            monitor is attached becomes HiDPI (Retina) and reaches 5120x2880.
#            Optional: if upstream rewrites that code the set is skipped with a
#            warning and the build goes on with upstream's display. The build
#            workflow then opens an issue about the macOS installer.
#
#   follow5k Macs whose resolution follows the controller's window, a feature
#            upstream added after v1.7.13-4: the largest sharp size goes from
#            4K to 5K. Releases without the feature have nothing to change.
#            Optional, like hidpi, and separate from it, so that one can apply
#            without the other.
#
#   ipswitch Someone connected over IP direct can change the signalling server
#            and confirm the previous ID after an upgrade; upstream refuses
#            both during any session. Optional, like hidpi, for both
#            installers.
#
#   ipmenu   The part of ipswitch people see: the server menu in the settings
#            stays usable during an IP direct session. Separate, so that a
#            redesigned settings page does not cost the confirmation of the
#            previous ID as well. Applied only together with ipswitch.
#
#   iponly   Upstream's mode "IP direct only" becomes the default: no login on
#            the signalling server, no ID sessions. A machine that is already
#            set up is switched once, when it first starts such a build; ID can
#            be chosen again in the settings. Optional, for both installers.
#
#   channel  Only with -UpdateHost. The app looks for updates on, and downloads
#            installers from, this repository's own host instead of upstream's.
#            Upstream's two update hosts are replaced wherever the app names
#            them, so moving or renaming the constants does not matter.
#            Required: a build that was asked for its own update channel must
#            not ship pointing at upstream's, so a missing host fails the build.
#
# Upstream changes this code every few days, so the sets depend on as little of
# it as they can:
#   - Functions are found by name, in whatever file they are. New lines,
#     comments and moved code around an edit do not matter.
#   - Where possible a set adds lines of its own and leaves upstream's alone.
#   - What makes an edit safe is checked by meaning. If that can no longer be
#     confirmed, the set is skipped: a missing feature is better than one that
#     cuts off the person using it.
# A set is applied completely or not at all. Running the script twice changes
# nothing.
param(
  [Parameter(Mandatory = $true)]
  [string]$SourceDir,
  # Host that serves version.json and the installers, e.g. update.example.com.
  [string]$UpdateHost = "",
  # Receives the names of the optional sets that were skipped, one per line.
  [string]$ReportPath = "",
  # The installer being built. With it, the report lists only the skipped sets
  # that change this platform's installer; without it, every skipped set.
  [ValidateSet("", "windows", "macos")]
  [string]$Platform = ""
)

$ErrorActionPreference = "Stop"
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
# Skipped sets: the ones to report, and all of them.
$skipped = New-Object System.Collections.Generic.List[string]
$skippedAll = New-Object System.Collections.Generic.List[string]

# --- Reading the app ---------------------------------------------------------
$appDir = "apps/desktop/src"
$texts = @{}      # full path -> text, as the sets applied so far left it
$stage = @{}      # full path -> text, as the set being applied changes it
$functions = @{}  # function name -> the files that define a function of that name

# A function definition: starts in the first column and has a body.
$definition = '(?m)^(?![ \t#/}])[^\r\n;{}()=]*?\b(?<name>\w+)[ \t]*\((?<params>(?:[^;{}]|\{\s*\})*?)\)(?<post>[^;{}()]*)\{'

function Read-App {
  $root = Join-Path $SourceDir $appDir
  if (!(Test-Path -LiteralPath $root)) { return }
  $extensions = @('.h', '.hh', '.hpp', '.hxx', '.c', '.cc', '.cpp', '.cxx', '.m', '.mm', '.slint')
  foreach ($file in (Get-ChildItem -LiteralPath $root -Recurse -File | Sort-Object FullName)) {
    if ($extensions -notcontains $file.Extension.ToLowerInvariant()) { continue }
    $text = [System.IO.File]::ReadAllText($file.FullName)
    $texts[$file.FullName] = $text
    if ($file.Extension -eq '.slint') { continue }
    foreach ($match in [regex]::Matches($text, $definition)) {
      $name = $match.Groups['name'].Value
      if (!$functions.ContainsKey($name)) { $functions[$name] = New-Object System.Collections.Generic.List[string] }
      if (!$functions[$name].Contains($file.FullName)) { $functions[$name].Add($file.FullName) }
    }
  }
}

function Get-Text([string]$Path) {
  if ($stage.ContainsKey($Path)) { return $stage[$Path] }
  return $texts[$Path]
}

function Get-RelPath([string]$Path) {
  $root = (Resolve-Path -LiteralPath (Join-Path $SourceDir $appDir)).Path
  return "$appDir/" + ($Path.Substring($root.Length).TrimStart('\', '/') -replace '\\', '/')
}

# The files whose text matches the pattern.
function Find-Files([string]$Pattern, [string]$Extension = '') {
  return @($texts.Keys | Sort-Object | Where-Object {
      ($Extension -eq '' -or $_.EndsWith($Extension)) -and [regex]::IsMatch((Get-Text $_), $Pattern) })
}

# Comments become nothing; strings stay. For checks, not for edits.
function Remove-Comments([string]$Text) {
  return [regex]::Replace($Text, '("(?:\\.|[^"\\\r\n])*")|//[^\r\n]*|/\*[\s\S]*?\*/', '$1')
}

# Every definition of the function, with its body: from after the opening brace
# up to the closing one, which stands in the first column.
function Find-Functions([string]$Name) {
  if (!$functions.ContainsKey($Name)) { return }
  foreach ($path in $functions[$Name]) {
    $text = Get-Text $path
    foreach ($match in [regex]::Matches($text, $definition)) {
      if ($match.Groups['name'].Value -cne $Name) { continue }
      $start = $match.Index + $match.Length
      $lineEnd = $text.IndexOf("`n", $start)
      if ($lineEnd -lt 0) { $lineEnd = $text.Length }
      $line = $text.Substring($start, $lineEnd - $start).TrimEnd()
      if ($line.EndsWith('}')) { $end = $start + $line.Length - 1 }  # all on one line
      else { $end = $text.IndexOf("`n}", $start) }
      if ($end -lt 0) { continue }
      @{ Name = $Name; Path = $path; Start = $start; End = $end
         Params = $match.Groups['params'].Value; Body = $text.Substring($start, $end - $start) }
    }
  }
}

function Find-Function([string]$Name) {
  $found = @(Find-Functions $Name)
  if ($found.Count -ne 1) { throw "expected one definition of $Name(), found $($found.Count)" }
  return $found[0]
}

# The function and the app's functions it calls, directly or through others, so
# that moving part of a function into a helper makes no difference.
function Get-CallTree([string]$Name, [int]$Depth = 3) {
  $seen = @{ $Name = $true }
  $level = @(Find-Functions $Name)
  for ($i = 0; $level.Count -gt 0; $i++) {
    $level
    if ($i -ge $Depth) { break }
    $next = @()
    foreach ($function in $level) {
      foreach ($call in [regex]::Matches((Remove-Comments $function.Body), '(?:\bthis->|(?<![\w.>:]))(?<callee>[A-Z]\w*)\s*\(')) {
        $callee = $call.Groups['callee'].Value
        if ($seen.ContainsKey($callee)) { continue }
        $seen[$callee] = $true
        $next += @(Find-Functions $callee)
      }
    }
    $level = $next
  }
}

function Test-Calls([string]$Name, [string]$Callee) {
  foreach ($function in @(Get-CallTree $Name)) {
    if ((Remove-Comments $function.Body) -cmatch "(?<![\w.])$Callee\s*\(") { return $true }
  }
  return $false
}

function Set-Body($Function, [string]$Body) {
  $text = Get-Text $Function.Path
  $stage[$Function.Path] = $text.Remove($Function.Start, $Function.End - $Function.Start).Insert($Function.Start, $Body)
}

function Get-Newline([string]$Text) {
  if ($Text.Contains("`r`n")) { return "`r`n" }
  return "`n"
}

# Replaces the only match of the pattern in a text; $What names it in the error.
function Edit-Once([string]$Text, [string]$Pattern, [string]$Replacement, [string]$What) {
  $rx = New-Object System.Text.RegularExpressions.Regex $Pattern
  $count = $rx.Matches($Text).Count
  if ($count -ne 1) { throw "expected one $What, found $count" }
  return $rx.Replace($Text, $Replacement)
}

# Runs the edits of an optional set. They change $stage only and throw when
# upstream's code is not what they need; then nothing is written. Returns
# whether the source now has the set.
function Invoke-Set {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    # A pattern that only a patched source matches.
    [Parameter(Mandatory = $true)][string]$Done,
    # Only files whose path matches this can show that; none given means all.
    [string]$DoneIn = '',
    [Parameter(Mandatory = $true)][scriptblock]$Edits,
    # The platforms whose installers the set changes; none given means all.
    [string[]]$Platforms = @()
  )
  if (@(Find-Files $Done | Where-Object { (Get-RelPath $_) -match $DoneIn }).Count -gt 0) {
    Write-Host "already patched ($Name)"
    return $true
  }
  $stage.Clear()
  try {
    & $Edits | Out-Null
    if ($stage.Count -eq 0) { throw "the edits changed nothing" }
  } catch {
    $stage.Clear()
    # GitHub Actions shows this as an annotation on the run.
    Write-Host "::warning::patch-app.ps1 skipped '$Name': upstream changed the code it edits."
    Write-Warning "skipped '$Name': $($_.Exception.Message)"
    $skippedAll.Add($Name)
    if ($Platform -eq "" -or $Platforms.Count -eq 0 -or $Platforms -contains $Platform) {
      $skipped.Add($Name)
    } else {
      Write-Host "not reported: '$Name' changes nothing in the $Platform installer."
    }
    return $false
  }
  foreach ($path in @($stage.Keys | Sort-Object)) {
    [System.IO.File]::WriteAllText($path, $stage[$path], $utf8NoBom)
    $texts[$path] = $stage[$path]
    Write-Host "patched ($Name): $(Get-RelPath $path)"
  }
  $stage.Clear()
  return $true
}

Read-App

# --- hidpi -------------------------------------------------------------------
# Upstream's virtual display is 1x only and stops at 3840x2160. With HiDPI on,
# macOS offers each mode that fits twice into the pixel limit as a Retina mode:
# 1920x1080 is backed by 3840x2160 pixels and 2560x1440 by 5120x2880. The
# same function creates the privacy screen and the temporary one that follows
# the controller's window; those keep the density upstream gives them.
[void](Invoke-Set -Name "hidpi" -Platforms macos -Done '5K build: macOS refused the HiDPI configuration' -Edits {
  # The function that creates the display is the one that sets HiDPI: always off
  # up to v1.7.13, later on for the sizes that follow the controller's window.
  $hiDpiOff = '\.hiDPI\s*=\s*(?<value>[^;=][^;]*?)\s*;'
  $path = @(Find-Files $hiDpiOff '.mm')
  if ($path.Count -ne 1) { throw "expected one file that sets hiDPI, found $($path.Count)" }
  $path = $path[0]
  $create = $null
  foreach ($match in [regex]::Matches((Get-Text $path), $definition)) {
    foreach ($candidate in @(Find-Functions $match.Groups['name'].Value)) {
      if ($candidate.Path -eq $path -and $candidate.Body -match $hiDpiOff) { $create = $candidate }
    }
  }
  if ($null -eq $create) { throw "no function sets hiDPI" }
  $file = Remove-Comments (Get-Text $path)
  $body = $create.Body

  # Which of its displays is the headless one: every call passes a number,
  # written out, as a constant, as the parameter's default value, or as a local
  # variable or a condition that picks between such numbers.
  $serial = [regex]::Match($body, '\.serialNum\s*=\s*(?<name>\w+)\s*;').Groups['name'].Value
  if ($serial -eq '' -or $create.Params -notmatch "\b$serial\b") { throw "the display's serial number is not a parameter of $($create.Name)()" }
  function Get-Numbers([string]$Value, [string]$Body, [int]$Depth = 0) {
    # Of a condition, only what it picks from counts.
    $picks = $Value.IndexOf('?')
    if ($picks -ge 0) { $Value = $Value.Substring($picks + 1) }
    foreach ($pick in [regex]::Split($Value, '(?<!:):(?!:)')) {
      $name = ($pick.Substring($pick.IndexOf('?') + 1) -replace '[()]', '').Trim()
      if ($name -match '^(\d+)[uU]?$') { $Matches[1]; continue }
      $constant = [regex]::Match($file, "\b$([regex]::Escape($name))\s*=\s*(?<n>\d+)[uU]?\s*;")
      if ($name -match '^\w+$' -and $constant.Success) { $constant.Groups['n'].Value; continue }
      # A local variable: whatever the function gives it.
      $given = @()
      if ($name -match '^\w+$' -and $Depth -lt 3) {
        $given = @([regex]::Matches($Body, "(?<![\w.>])$name\s*=(?!=)\s*(?<value>[^;{}]+);"))
      }
      if ($given.Count -eq 0) { throw "cannot tell the number of the display '$name'" }
      foreach ($one in $given) { Get-Numbers $one.Groups['value'].Value $Body ($Depth + 1) }
    }
  }
  $default = [regex]::Match($create.Params, "\b$serial\s*=\s*(?<value>\w+)").Groups['value'].Value
  $callsCreate = "(?<![\w.>:])$($create.Name)\s*\((?<arg>(?:[^(),;{}]|(?<open>\()|(?<-open>\))|(?(open),|(?!)))*)(?(open)(?!))[,)]"
  $own = @()     # the displays of MacHeadlessDisplay: number, argument, function
  $others = @()  # the numbers of all other displays
  $seen = @{}
  $count = 0
  foreach ($function in [regex]::Matches((Get-Text $path), $definition)) {
    $isOwn = $function.Value -match '\bMacHeadlessDisplay::'
    $start = $function.Index + $function.Length
    foreach ($caller in @(Find-Functions $function.Groups['name'].Value | Where-Object { $_.Path -eq $path -and $_.Start -eq $start })) {
      if ($seen.ContainsKey($start)) { continue }
      $seen[$start] = $true
      $code = Remove-Comments $caller.Body
      foreach ($call in [regex]::Matches($code, $callsCreate)) {
        $count++
        $arg = $call.Groups['arg'].Value.Trim()
        if ($arg -eq '') { $arg = $default }
        foreach ($number in @(Get-Numbers $arg $code)) {
          if ($isOwn) { $own += @{ Number = $number; Arg = $arg; In = $caller.Name } } else { $others += $number }
        }
      }
    }
  }
  # Every other mention of the function has to be its definition or a declaration.
  $declared = "(?m)^(?![ \t#/}])[^\r\n;{}()=]*?\b$($create.Name)\s*\((?:[^;{}]|\{\s*\})*?\)\s*[;{]"
  $mentions = [regex]::Matches($file, "\b$($create.Name)\b").Count - [regex]::Matches($file, $declared).Count
  if ($count -ne $mentions) { throw "$($create.Name)() is used in $mentions places, $count of them understood" }
  # Since late December 2026 the class also makes the extra displays someone can
  # add during a session. The headless one is the one Update() keeps alive, or
  # the one that is called that.
  $headless = @($own | ForEach-Object { $_.Number } | Select-Object -Unique)
  if ($headless.Count -gt 1) {
    $main = @($own | Where-Object { $_.In -ceq 'Update' })
    if ($main.Count -eq 0) { $main = @($own | Where-Object { $_.Arg -match 'headless' }) }
    $headless = @($main | ForEach-Object { $_.Number } | Select-Object -Unique)
    $others += @($own | Where-Object { $main -notcontains $_ } | ForEach-Object { $_.Number })
  }
  if ($headless.Count -ne 1) { throw "expected one headless display, found $($headless.Count)" }
  if ($others -contains $headless[0]) { throw "the headless display shares its number with another one" }

  $value = [regex]::Match($body, $hiDpiOff).Groups['value'].Value
  $wanted = if ($value -ceq 'NO') { "$serial == $($headless[0]) ? YES : NO" } else { "($value) || $serial == $($headless[0])" }
  $body = Edit-Once $body $hiDpiOff (".hiDPI = $wanted;" -replace '\$', '$$$$') 'hiDPI setting'

  # Pixel limit: 5120 wide, and 5120 * 9 / 16 = 2880 high.
  $limit = [regex]::Match($body, '\.maxPixelsWide\s*=\s*(?<name>[A-Za-z_]\w*)\s*;').Groups['name'].Value
  if ($limit -eq '') { throw "maxPixelsWide is not set from a constant" }
  if ($body -notmatch "\.maxPixelsHigh\s*=\s*$limit\s*\*\s*9\s*/\s*16\s*;") { throw "maxPixelsHigh does not follow $limit" }

  # Keep upstream's preferred mode first, and keep 4K now that the limit means
  # 5K: the limit's place in the list goes to 2560, 3840 and the limit.
  $list = [regex]::Match($body, "\{(?<items>[^{};]*\b$limit\b[^{};]*)\}\s*\)")
  if (!$list.Success) { throw "no list of display widths with $limit" }
  $items = @($list.Groups['items'].Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  $unit = if ($items -match '^\d+u$') { 'u' } else { '' }
  if ($items[0] -notmatch '^\d+u?$') { throw "the first display width is not a number" }
  $top = @($items | Where-Object { $_ -match "\b$limit\b" })[0]  # may be written int(limit)
  $new = @($items[0], "2560$unit", "3840$unit", $top)
  $new += @($items | Where-Object { $new -notcontains $_ })
  $body = $body.Remove($list.Groups['items'].Index, $list.Groups['items'].Length).Insert($list.Groups['items'].Index, ($new -join ', '))

  # If macOS refuses the HiDPI configuration, fall back to upstream's plain
  # one instead of losing the virtual display.
  $newline = Get-Newline $body
  $body = Edit-Once $body '(?<ind>[ \t]*)return\s+(?<try>\[\w+\s+applySettings:(?<set>\w+)\])\s*\?\s*(?<screen>\w+)\s*:\s*nil\s*;' (
    "`${ind}if (`${try}) return `${screen};$newline" +
    "`${ind}if ($serial != $($headless[0])) return nil;$newline" +
    "`${ind}// 5K build: macOS refused the HiDPI configuration; use the plain one.$newline" +
    "`${ind}`${set}.hiDPI = NO;$newline" +
    "`${ind}return `${try} ? `${screen} : nil;") 'last attempt to apply the settings'

  Set-Body $create $body
  $stage[$path] = Edit-Once $stage[$path] "(?<a>\b$limit\s*=\s*)3840(?<b>[uU]?\s*;)" '${a}5120${b}' "$limit = 3840"
})

# --- follow5k ----------------------------------------------------------------
# When the resolution follows the controller's window, the Mac shows a temporary
# display of that size, 2x when the controller's own screen is scaled. Upstream
# allows it 4096 pixels a side and 3840x2160 in all, and falls back to 1x above
# that: full screen on a 5K monitor, 2560x1440 points, comes out blurred. The
# limits go to 5120 a side and 5120x2880 in all.
#
# A release has the feature when it turns HiDPI on for some of its displays.
$follows = @(Find-Files '\.hiDPI\s*=(?!=)(?!\s*(?:\w+\s*==\s*\d+\s*\?\s*YES\s*:\s*)?NO\s*;)' '.mm').Count -gt 0
if ($follows) {
  $big = '(?:5120\s*\*\s*2880|7680\s*\*\s*4320)\b'
  [void](Invoke-Set -Name "follow5k" -Platforms macos -Done "(?:<=|\bk[A-Z]\w*\s*=)\s*$big" -DoneIn 'mac' -Edits {
    # The one Mac limit of 4K: written out in the function that checks a size,
    # or a constant, which may also be used elsewhere.
    $mac = @($texts.Keys | Sort-Object | Where-Object { (Get-RelPath $_) -match 'mac' })
    $fourK = '3840(?<b>\s*\*\s*)2160\b'
    $constant = "(?<a>\b(?<name>k[A-Z]\w*)\s*=\s*)$fourK(?=\s*;)"
    $named = @($mac | Where-Object { (Get-Text $_) -match $constant })
    if ($named.Count -gt 1) { throw "expected one constant of 3840 * 2160 pixels, found several" }
    if ($named.Count -eq 1) {
      $name = [regex]::Match((Get-Text $named[0]), $constant).Groups['name'].Value
      $stage[$named[0]] = Edit-Once (Get-Text $named[0]) $constant '${a}5120${b}2880' 'constant of 3840 * 2160 pixels'
      $area = "<=\s*$name\b"
    } else {
      $name = ''
      $area = "(?<a><=\s*)$fourK"
    }
    $checks = @()
    foreach ($path in @($mac | Where-Object { (Get-Text $_) -match $area })) {
      $names = @([regex]::Matches((Get-Text $path), $definition) | ForEach-Object { $_.Groups['name'].Value } | Select-Object -Unique)
      foreach ($function in $names) {
        $checks += @(Find-Functions $function | Where-Object { $_.Path -eq $path -and $_.Body -match $area })
      }
    }
    if ($checks.Count -ne 1) { throw "expected one function that limits a followed size to 4K, found $($checks.Count)" }
    $body = $checks[0].Body
    if ($name -eq '') { $body = Edit-Once $body $area '${a}5120${b}2880' 'limit of 3840 * 2160 pixels' }
    $body = [regex]::Replace($body, '(?<a><=\s*)4096\b', '${a}5120')
    # Any other limit, a number or a constant, could keep the old ceiling.
    foreach ($other in [regex]::Matches((Remove-Comments $body), '\b(?:\d{4,}|k[A-Z]\w*)\b')) {
      if (@('5120', '2880', $name) -cnotcontains $other.Value) { throw "$($checks[0].Name)() has another limit, $($other.Value)" }
    }
    Set-Body $checks[0] $body
  })
}

# --- ipswitch ----------------------------------------------------------------
# Upstream refuses to change the signalling server, or to confirm a previous
# ID after an upgrade, while any session is open, an IP direct one included.
# Someone reaching an unattended machine over IP direct, because its ID is not
# online, therefore cannot bring the ID back.
#
# An IP direct session does not depend on the signalling server: upstream's
# own teardown of the ID connection already skips "lan/" sessions and leaves
# the IP listener running. So ServerBusy(), the check behind a server change,
# the confirmation and saving a new server, on macOS and in the Windows
# background host, stops counting them. ID sessions, and sessions this machine
# controls, still block a change. If the change fails, upstream keeps the
# previous server, as before.
#
# How: while an IgnoreIpSessions object exists, HasActiveSession() leaves IP
# direct sessions out. ServerBusy() holds one, so it does not matter how many
# functions upstream puts between the two. Everybody else who asks, such as the
# idle update install, still gets upstream's answer: the app must not restart
# for an update under someone connected over IP direct.
#
# The other settings locked during a session stay locked: codec, autostart,
# the background service and the file path act on the open session or on the
# process that carries it, and the proxy and relay options would be saved but
# not applied until the next reconnect.
$ipSwitch = Invoke-Set -Name "ipswitch" -Done 'struct IgnoreIpSessions\b' -Edits {
  # What makes this safe, checked before anything is changed.
  # 1. Closing the ID connection, the first thing a server change does, leaves
  #    the "lan/" sessions alone.
  $skipsLan = 'rfind\("lan/",\s*0\)\s*!=\s*0|!\s*[\w.]+\.starts_with\("lan/"\)|' +
    '(?:rfind\("lan/",\s*0\)\s*==\s*0|(?<!!\s*[\w.]*)\.starts_with\("lan/"\))\s*\)\s*\{?\s*continue;'
  [void](Find-Function 'CloseConnectionPeer')
  if (@(Get-CallTree 'CloseConnectionPeer' 1 | Where-Object { (Remove-Comments $_.Body) -cmatch $skipsLan }).Count -eq 0) {
    throw 'CloseConnectionPeer() no longer visibly leaves "lan/" sessions alone'
  }
  # 2. Applying the settings after a change keeps a running IP listener:
  #    InitializeLan() returns when there is one, before it touches it.
  $initialize = Remove-Comments (Find-Function 'InitializeLan').Body
  $keeps = [regex]::Match($initialize, '\bif\s*\((?:[^;{}&()]*\|\|)?\s*lan_\s*(?:\|\|[^;{}]*)?\)\s*\{?\s*return\s*;')
  $before = if ($keeps.Success) { $initialize.Substring(0, $keeps.Index) } else { '' }
  if (!$keeps.Success -or $before -cmatch '\blan_\b' -or
      ($before -replace '[^{]', '').Length -ne ($before -replace '[^}]', '').Length) {
    throw 'InitializeLan() no longer visibly keeps a running IP listener'
  }
  # 3. The install of updates while idle does not ask ServerBusy().
  foreach ($name in @($functions.Keys | Where-Object { $_ -cmatch 'Idle' })) {
    if (Test-Calls $name 'ServerBusy') { throw "$name() asks ServerBusy(), which would then ignore IP direct sessions" }
  }
  # 4. ServerBusy() asks HasActiveSession(); otherwise the edits do nothing.
  $busy = Find-Function 'ServerBusy'
  if (!(Test-Calls 'ServerBusy' 'HasActiveSession')) { throw 'ServerBusy() no longer asks HasActiveSession()' }

  # The switch, next to the declaration of HasActiveSession().
  $declared = '(?<line>\n(?<ind>[ \t]+)(?:\[\[nodiscard\]\]\s*)?(?:virtual\s+)?bool\s+HasActiveSession\s*\([^;{}]*;[^\r\n]*)'
  $header = @(Find-Files $declared '.h')
  if ($header.Count -ne 1) { throw "expected one declaration of HasActiveSession(), found $($header.Count)" }
  $text = Get-Text $header[0]
  $nl = Get-Newline $text
  $stage[$header[0]] = Edit-Once $text $declared (
    '${line}' + $nl +
    '${ind}// 5K build: while one of these exists on a thread, HasActiveSession() leaves' + $nl +
    '${ind}// out the IP direct sessions this machine hosts.' + $nl +
    '${ind}struct IgnoreIpSessions {' + $nl +
    '${ind}  IgnoreIpSessions() { ++Depth(); }' + $nl +
    '${ind}  ~IgnoreIpSessions() { --Depth(); }' + $nl +
    '${ind}  IgnoreIpSessions(const IgnoreIpSessions&) = delete;' + $nl +
    '${ind}  IgnoreIpSessions& operator=(const IgnoreIpSessions&) = delete;' + $nl +
    '${ind}  static bool Active() { return Depth() > 0; }' + $nl +
    '${ind} private:' + $nl +
    '${ind}  static int& Depth() { static thread_local int depth = 0; return depth; }' + $nl +
    '${ind}};') 'declaration of HasActiveSession()'

  # HasActiveSession() counts IP direct sessions in two places: the listener,
  # and the "lan/" entries among the controllers' connections.
  $listener = '\blan_\s*&&\s*!?\s*lan_->\w+\(\)'
  $entries = 'connection_status_(?:\.end\(\))?\s*,\s*\[[^\]]*\]\s*\(\s*(?:const\s+)?auto\s*&+\s*(?<entry>\w+)\s*\)\s*\{'
  $loop = '(?<for>\bfor\s*\(\s*(?:const\s+)?auto\s*&+\s*\[\s*(?<id>\w+)\s*,\s*\w+\s*\]\s*:\s*connection_status_\s*\))'
  $edited = 0
  foreach ($name in @(Get-CallTree 'HasActiveSession' | ForEach-Object { $_.Name } | Select-Object -Unique)) {
    $functionCount = @(Find-Functions $name).Count
    for ($i = 0; $i -lt $functionCount; $i++) {
      $function = @(Find-Functions $name)[$i]
      $body = $function.Body
      $code = Remove-Comments $body
      if ($code -cnotmatch '\blan_\b|\bconnection_status_\b') { continue }
      if ([regex]::Replace($code, $listener, '') -cmatch '\blan_\b') { throw "$name() uses the IP listener in a new way" }
      $body = [regex]::Replace($body, "\(($listener)\)", '(!IgnoreIpSessions::Active() && $1)')
      $body = [regex]::Replace($body, "(?<!Active\(\) && )$listener", '(!IgnoreIpSessions::Active() && $0)')
      if ($code -cmatch '\bconnection_status_\b') {
        $newline = Get-Newline $body
        if ($body -match $entries) {
          $body = Edit-Once $body "(?<all>$entries)(?<gap>\s*)" (
            '${all}${gap}if (IgnoreIpSessions::Active() && ${entry}.first.starts_with("lan/")) return false;${gap}') 'look at the connections'
        } elseif ($body -match $loop) {
          $body = Edit-Once $body $loop '${for} if (!IgnoreIpSessions::Active() || !${id}.starts_with("lan/"))' 'loop over the connections'
        } else {
          throw "$name() looks at the connections in a new way"
        }
        $edited++
      }
      Set-Body $function $body
    }
  }
  if ($edited -ne 1) { throw "expected HasActiveSession() to look at the connections once, found $edited" }

  $busy = Find-Function 'ServerBusy'
  $gap = [regex]::Match($busy.Body, '^\s*').Value
  Set-Body $busy ($gap + 'const IgnoreIpSessions ignore_ip_sessions;  // 5K build' +
    $(if ($gap.Contains("`n")) { $gap } else { (Get-Newline (Get-Text $busy.Path)) + '  ' }) + $busy.Body.Substring($gap.Length))
}

# --- ipmenu ------------------------------------------------------------------
# The server menu in the settings gets a lock of its own, which leaves IP
# direct sessions out like ServerBusy() does.
if ($ipSwitch) {
  [void](Invoke-Set -Name "ipmenu" -Done 'settings-id-session-active' -Edits {
    # Where the app tells the page that a session is open, tell it the second
    # answer too: the same expression, without IP direct sessions.
    $tells = '(?<ind>[ \t]*)(?<page>[\w.>()-]*?)\bset_settings_session_active\((?<open>[^;]*)\);'
    $files = @(Find-Files $tells | Where-Object { !$_.EndsWith('.slint') })
    if ($files.Count -eq 0) { throw 'nothing sets settings-session-active' }
    foreach ($path in $files) {
      $text = Get-Text $path
      $nl = Get-Newline $text
      foreach ($match in [regex]::Matches($text, $tells)) {
        if (!$match.Groups['open'].Value.Contains('HasActiveSession(')) { throw 'settings-session-active no longer comes from HasActiveSession()' }
      }
      $stage[$path] = [regex]::Replace($text, $tells, (
        '$0' + $nl + '${ind}// 5K build: an IP direct session does not lock the signalling server.' + $nl +
        '${ind}${page}set_settings_id_session_active([&]() -> bool {' + $nl +
        '${ind}  const IgnoreIpSessions ignore_ip_sessions;' + $nl +
        '${ind}  return ${open};' + $nl + '${ind}}());'))
    }

    # The page: a property for it, and the server menu's lock uses it.
    $property = '(?<line>\n(?<head>[ \t]*(?:in|in-out)\s+property\s*<bool>\s*)settings-session-active\s*(?::[^;]*)?;)'
    $pages = @(Find-Files $property '.slint')
    if ($pages.Count -ne 1) { throw "expected one page with settings-session-active, found $($pages.Count)" }
    $text = Get-Text $pages[0]
    $nl = Get-Newline $text
    $text = Edit-Once $text $property ('${line}' + $nl + '${head}settings-id-session-active: false;') 'property settings-session-active'

    $menu = [regex]::Matches($text, '<=>\s*root\.server-index(?![\w-])')
    if ($menu.Count -ne 1) { throw "expected one menu bound to server-index, found $($menu.Count)" }
    # The element around that binding.
    $depth = 0
    for ($open = $menu[0].Index; $open -ge 0; $open--) {
      if ($text[$open] -eq '}') { $depth++ } elseif ($text[$open] -eq '{') { if ($depth -eq 0) { break }; $depth-- }
    }
    $depth = 0
    for ($close = $menu[0].Index; $close -lt $text.Length; $close++) {
      if ($text[$close] -eq '{') { $depth++ } elseif ($text[$close] -eq '}') { if ($depth -eq 0) { break }; $depth-- }
    }
    if ($open -lt 0 -or $close -ge $text.Length) { throw 'cannot find the element around the server menu' }
    $element = Edit-Once $text.Substring($open, $close - $open) '(?<a>\benabled\s*:[^;{}]*\broot\.)settings-session-active(?![\w-])' '${a}settings-id-session-active' 'lock on the server menu'
    $stage[$pages[0]] = $text.Remove($open, $close - $open).Insert($open, $element)
  })
}

# --- iponly ------------------------------------------------------------------
# Upstream has a mode "IP direct only": no login on the signalling server and
# no ID sessions, while the IP listener runs as always. Its default is ID and
# IP together. Here the mode is the default.
#
# A machine that is already set up has upstream's default in its file, so a new
# default alone would change nothing there. The mode is therefore applied once
# to every configuration that lacks the mark below. The mark is written with
# it, so whoever goes back to ID in the settings keeps that choice. The mode
# itself stays in upstream's own setting: a later build without this set leaves
# the machine as it is.
#
# On Windows the background service has a configuration of its own, a string
# inside the machine's shared identity. It gets the same treatment where it is
# read, and carries the mark from the first time it is written again.
[void](Invoke-Set -Name "iponly" -Done '"ip_only_default_5k"' -Edits {
  $mark = '"ip_only_default_5k"'
  $setting = '"ip_direct_only"'

  # Without ID, a machine is reachable only if the IP listener runs, also where
  # someone had switched IP direct off.
  $enabled = Remove-Comments (Find-Function 'IsIpDirectEnabled').Body
  if ($enabled -cnotmatch '\bip_direct_only_(?:\.load\(\))?\s*\|\||\|\|\s*ip_direct_only_') {
    throw 'IsIpDirectEnabled() no longer visibly keeps the IP listener in the IP-only mode'
  }

  # A new installation starts from the member's initial value.
  $initial = '(?<a>\bip_direct_only_\s*(?:=\s*|\{\s*))false(?<b>\s*\}?\s*;)'
  $headers = @(Find-Files $initial '.h')
  if ($headers.Count -ne 1) { throw "expected one initial value of ip_direct_only_, found $($headers.Count)" }
  $stage[$headers[0]] = Edit-Once (Get-Text $headers[0]) $initial '${a}true${b}' 'initial value of ip_direct_only_'

  # Reading the file: the first thing that looks at the setting.
  $read = '(?<=\n)(?<ind>[ \t]*)(?<all>ip_direct_only_(?:\s*=\s*|\.store\(\s*)(?<ini>\w+(?:->|\.))GetBoolValue\(\s*(?<sec>\w+)\s*,\s*"ip_direct_only"\s*,\s*false\s*\)\s*\)?\s*;)'
  $files = @(Find-Files $read)
  if ($files.Count -ne 1) { throw "expected one file that reads $setting, found $($files.Count)" }
  $path = $files[0]
  $text = Get-Text $path
  $nl = Get-Newline $text
  $at = [regex]::Match($text, $read).Index
  # Upstream's flag for "write the file again", if the function still has it.
  $load = @(Find-Functions 'Load' | Where-Object { $_.Path -eq $path -and $_.Start -le $at -and $_.End -gt $at })
  if ($load.Count -ne 1) { throw "$setting is no longer read in Load()" }
  $save = ''
  if ($text.Substring($load[0].Start, $at - $load[0].Start) -cmatch '\bbool\s+persist_config_migration\b') {
    $save = '${ind}  persist_config_migration = true;' + $nl
  }
  $text = Edit-Once $text $read (
    '${ind}// 5K build: IP direct only is the default. Applied once to a configuration' + $nl +
    '${ind}// from before that; what is chosen in the settings afterwards stays.' + $nl +
    '${ind}if (!${ini}GetBoolValue(${sec}, ' + $mark + ', false)) {' + $nl +
    '${ind}  ${ini}SetBoolValue(${sec}, ' + $setting + ', true);' + $nl +
    '${ind}  ${ini}SetBoolValue(${sec}, ' + $mark + ', true);' + $nl + $save +
    '${ind}}' + $nl + '${ind}${all}') "place that reads $setting"

  # Writing it: the file and the service's copy both carry the mark.
  $write = '(?<=\n)(?<ind>[ \t]*)(?<ini>\w+(?:->|\.))SetBoolValue\(\s*(?<sec>\w+)\s*,\s*"ip_direct_only"\s*,(?!\s*true\s*\))[^;]*;'
  $writes = @([regex]::Matches($text, $write))
  if ($writes.Count -ne 2) { throw "expected two places that write $setting, found $($writes.Count)" }
  if ($writes[0].Groups['ini'].Value -ceq $writes[1].Groups['ini'].Value) { throw "$setting is written in a new way" }
  $text = [regex]::Replace($text, $write, ('$0' + $nl + '${ind}${ini}SetBoolValue(${sec}, ' + $mark + ', true);'))

  # Reading the service's copy.
  $import = '(?<=\?\s*)(?<ini>\w+(?:->|\.))GetBoolValue\(\s*(?<sec>\w+)\s*,\s*"ip_direct_only"\s*,\s*false\s*\)(?=\s*:)'
  $stage[$path] = Edit-Once $text $import (
    '($0 || !${ini}GetBoolValue(${sec}, ' + $mark + ', false))') "place that reads the service's $setting"

  # The service answers before anybody signs in only if it has the IP address
  # book and password that upstream copies for it when the mode is chosen in
  # the settings. Nobody chooses it here, so the app does that when it starts.
  $prepare = Find-Function 'PrepareUnattendedLan'
  if ($prepare.Params.Trim() -ne '') { throw 'PrepareUnattendedLan() takes arguments now' }
  $attach = Find-Function 'AttachExistingGuiIdentity'
  Set-Body $attach (Edit-Once $attach.Body '(?<=\n)(?<ind>[ \t]*)managed_host_frontend_\s*=\s*true;' (
    '$0' + $nl + '${ind}// 5K build: IP direct only is the default, so give the service what it needs' + $nl +
    '${ind}// to accept IP connections before anybody signs in.' + $nl +
    '${ind}if (config_center_->IsIpDirectOnly() && !PrepareUnattendedLan())' + $nl +
    '${ind}  LOG_WARN("Cannot prepare IP access before sign-in");') 'attachment to the service')
})

# --- channel -----------------------------------------------------------------
# The app fetches https://<host>/version.json and downloads the installer from
# https://<host>/<file name>. Both are constants; the signature check uses the
# public key given to the build as CROSSDESK_UPDATE_PUBLIC_KEY.
if ($UpdateHost -ne "") {
  if ($UpdateHost -cnotmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') {
    throw "UpdateHost must be a bare lowercase host name such as update.example.com, got '$UpdateHost'."
  }
  # Upstream's two update hosts are replaced wherever the desktop app names
  # them in a string, whatever constant or file holds them. Each must be found
  # at least once, or already be replaced; otherwise nothing is written.
  $hostPattern = [regex]::Escape($UpdateHost)
  $hostRules = @(
    @{ What = "update check host"
       Old = '(?<=")version\.crossdesk\.cn(?=")'
       New = $UpdateHost
       Done = ('"' + $hostPattern + '"') }
    @{ What = "installer download origin"
       Old = '(?<=")https://downloads\.crossdesk\.cn(?=["/])'
       New = "https://$UpdateHost"
       Done = ('"https://' + $hostPattern + '["/]') }
  )
  $appRoot = Join-Path $SourceDir "apps/desktop/src"
  if (!(Test-Path -LiteralPath $appRoot)) {
    throw "Cannot apply 'channel': directory not found: apps/desktop/src. Update patch-app.ps1."
  }
  $appRootPath = (Resolve-Path -LiteralPath $appRoot).Path
  $pending = @{}
  foreach ($rule in $hostRules) { $rule.Found = $false }
  $appFiles = Get-ChildItem -LiteralPath $appRootPath -Recurse -File |
    Where-Object { @('.h', '.hh', '.hpp', '.hxx', '.c', '.cc', '.cpp', '.cxx', '.m', '.mm') -contains $_.Extension.ToLowerInvariant() } |
    Sort-Object FullName
  foreach ($file in $appFiles) {
    $text = [System.IO.File]::ReadAllText($file.FullName)
    if ($text -notmatch 'crossdesk\.cn' -and $text -notmatch $hostPattern) { continue }
    $newText = $text
    foreach ($rule in $hostRules) {
      $newText = [regex]::Replace($newText, $rule.Old, $rule.New)
      if ($newText -match $rule.Done) { $rule.Found = $true }
    }
    if ($newText -ne $text) { $pending[$file.FullName] = $newText }
  }
  $missing = @($hostRules | Where-Object { !$_.Found } | ForEach-Object { $_.What })
  if ($missing.Count -gt 0) {
    throw ("Cannot apply 'channel': upstream's $($missing -join ' and ') no longer appears in apps/desktop/src. " +
      "Upstream changed its update hosts; update patch-app.ps1.")
  }
  foreach ($path in ($pending.Keys | Sort-Object)) {
    [System.IO.File]::WriteAllText($path, $pending[$path], $utf8NoBom)
    $rel = "apps/desktop/src/" + ($path.Substring($appRootPath.Length).TrimStart('\', '/') -replace '\\', '/')
    Write-Host "patched (channel): $rel"
  }
  if ($pending.Count -eq 0) { Write-Host "already patched (channel)" }
} else {
  Write-Host "no update host given: the app keeps upstream's update channel."
}

if ($ReportPath -ne "") {
  [System.IO.File]::WriteAllLines($ReportPath, $skipped, $utf8NoBom)
}
if ($skippedAll.Count -gt 0) {
  Write-Host "App patches applied, except: $($skippedAll -join ', ')."
} else {
  Write-Host "App patches applied."
}
