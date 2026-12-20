# tests/verify_data_1to1.ps1 — tight 1:1 live DATA + grouping + ordering +
# per-region PIXEL verification suite for the Blood Task Manager replica.
#
# Windows PowerShell 5.1 safe (no PS7-only operators).
#
#   Part A: runs tm_dump.exe, parses its JSON snapshot and compares it against
#           live Windows ground truth (CIM/WMI, registry, Get-Counter,
#           Get-NetIPAddress, Get-Process) and, when a live stock Taskmgr.exe
#           window is present/accessible, read-only UIAutomation inspection.
#   Part B: tight per-region 1:1 pixel-diff audit of every captured tab
#           ($RefDir\<tab>.png vs $OurDir\ours_<tab>.png at 1804x1352),
#           plus $OurDir\region_crops_sheet.png (native-pixel REF | OURS strips).
#
# Usage (on blade, Windows PowerShell):
#   powershell -NoProfile -ExecutionPolicy Bypass -File verify_data_1to1.ps1 ^
#     -DumpExe "C:\tmp\tm_dump.exe" -RefDir "C:\tmp\tm-blade-ref" ^
#     -OurDir "C:\tmp\tm-blade-final" -OutJson "C:\tmp\tm-blade-final\data_report.json"

param(
  [string]$DumpExe = "C:\tmp\tm_dump.exe",
  [string]$RefDir = "C:\tmp\tm-blade-ref",
  [string]$OurDir = "C:\tmp\tm-blade-final",
  [string]$OutJson = "C:\tmp\tm-blade-final\data_report.json"
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Checks = New-Object System.Collections.ArrayList
$script:Discrepancies = New-Object System.Collections.ArrayList

if (-not [System.IO.Path]::IsPathRooted($OutJson)) { $OutJson = Join-Path (Get-Location).Path $OutJson }
if (-not [System.IO.Path]::IsPathRooted($OurDir)) { $OurDir = Join-Path (Get-Location).Path $OurDir }
$outDir = Split-Path -Parent $OutJson
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
if (-not (Test-Path -LiteralPath $OurDir)) { New-Item -ItemType Directory -Force -Path $OurDir | Out-Null }

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
function Add-Check {
  param([string]$Id, [string]$Group, [bool]$Pass, [string]$Detail)
  $script:Checks.Add([PSCustomObject]@{ id = $Id; group = $Group; passed = $Pass; detail = $Detail }) | Out-Null
  if ($Pass) {
    Write-Host ("  [PASS] {0,-36} {1}" -f $Id, $Detail)
  } else {
    Write-Host ("  [FAIL] {0,-36} {1}" -f $Id, $Detail) -ForegroundColor Red
    $script:Discrepancies.Add([PSCustomObject]@{ id = $Id; group = $Group; detail = $Detail }) | Out-Null
  }
}

function Add-Discrepancy {
  param([string]$Id, [string]$Group, [string]$Detail)
  $script:Discrepancies.Add([PSCustomObject]@{ id = $Id; group = $Group; detail = $Detail }) | Out-Null
}

function To-Double {
  param([string]$Text, [double]$Default = [double]::NaN)
  if ($null -eq $Text) { return $Default }
  $t = ([string]$Text).Trim()
  if ($t.Length -eq 0) { return $Default }
  $v = 0.0
  $styles = [System.Globalization.NumberStyles]::Float -bor [System.Globalization.NumberStyles]::AllowThousands
  if ([double]::TryParse($t, $styles, $script:Inv, [ref]$v)) { return $v }
  return $Default
}

function ConvertTo-MemMB {
  param([string]$Text)
  if ($null -eq $Text) { return [double]::NaN }
  $m = [regex]::Match([string]$Text, '^\s*([\d,]+(?:\.\d+)?)\s*MB\s*$')
  if (-not $m.Success) { return [double]::NaN }
  $v = 0.0
  if ([double]::TryParse($m.Groups[1].Value.Replace(',', ''), [System.Globalization.NumberStyles]::Float, $script:Inv, [ref]$v)) { return $v }
  return [double]::NaN
}

function ConvertTo-MemKB {
  param([string]$Text)
  if ($null -eq $Text) { return [double]::NaN }
  $m = [regex]::Match([string]$Text, '^\s*([\d,]+)\s*K\s*$')
  if (-not $m.Success) { return [double]::NaN }
  $v = 0.0
  if ([double]::TryParse($m.Groups[1].Value.Replace(',', ''), [System.Globalization.NumberStyles]::Float, $script:Inv, [ref]$v)) { return $v }
  return [double]::NaN
}

function ConvertTo-UptimeSeconds {
  param([string]$Text)
  if ($null -eq $Text) { return [double]::NaN }
  $m = [regex]::Match([string]$Text, '^(\d+):(\d{2}):(\d{2}):(\d{2})$')
  if (-not $m.Success) { return [double]::NaN }
  $d = [double]$m.Groups[1].Value
  $h = [double]$m.Groups[2].Value
  $mi = [double]$m.Groups[3].Value
  $s = [double]$m.Groups[4].Value
  return ($d * 86400.0) + ($h * 3600.0) + ($mi * 60.0) + $s
}

function Invoke-TmDump {
  param([string]$Exe, [int]$TimeoutMs = 180000)
  if (-not (Test-Path -LiteralPath $Exe)) { throw "tm_dump.exe not found: $Exe" }
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Exe
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
  $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
  $p = New-Object System.Diagnostics.Process
  $p.StartInfo = $psi
  [void]$p.Start()
  $outTask = $p.StandardOutput.ReadToEndAsync()
  $errTask = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit($TimeoutMs)) {
    try { $p.Kill() } catch { }
    throw "tm_dump.exe timed out after $TimeoutMs ms"
  }
  $p.WaitForExit()
  return [PSCustomObject]@{ ExitCode = $p.ExitCode; StdOut = $outTask.Result; StdErr = $errTask.Result }
}

function Get-RegRawValue {
  param([string]$Hive, [string]$SubKey, [string]$Name)
  $root = [Microsoft.Win32.Registry]::LocalMachine
  if ($Hive -eq 'HKCU') { $root = [Microsoft.Win32.Registry]::CurrentUser }
  $k = $root.OpenSubKey($SubKey)
  if ($null -eq $k) { return $null }
  try {
    # Unary comma stops PowerShell from unrolling REG_BINARY byte[] across the pipeline.
    $val = $k.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    return ,$val
  } finally {
    $k.Close()
  }
}

function Find-StartupApproved {
  param($Row)
  $source = [int]$Row.source
  $regName = [string]$Row.reg_name
  $regPath = [string]$Row.reg_path
  $cmd = [string]$Row.cmdline
  $result = @{ found = $false; hive = ''; key = ''; value = $null }
  if ($regName -eq '') { return $result }
  $cands = New-Object System.Collections.ArrayList
  if ($source -eq 1) {
    $isHkcu = $false
    if ($env:APPDATA -and $regPath.StartsWith($env:APPDATA, [System.StringComparison]::OrdinalIgnoreCase)) { $isHkcu = $true }
    if ($isHkcu) { $cands.Add(@('HKCU', 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder')) | Out-Null }
    else { $cands.Add(@('HKLM', 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder')) | Out-Null }
  } else {
    $isWow = ($regPath -like '*WOW6432Node*')
    if ($isWow) {
      $cands.Add(@('HKLM', 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32')) | Out-Null
    } else {
      $runSub = 'Software\Microsoft\Windows\CurrentVersion\Run'
      $cmdNorm = ($cmd -replace '\s+', ' ').Trim()
      foreach ($h in @('HKLM', 'HKCU')) {
        $val = Get-RegRawValue -Hive $h -SubKey $runSub -Name $regName
        if ($val -is [string]) {
          $vn = ($val -replace '\s+', ' ').Trim()
          if ([string]::Equals($vn, $cmdNorm, [System.StringComparison]::Ordinal)) {
            $cands.Add(@($h, 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run')) | Out-Null
          }
        }
      }
      $cands.Add(@('HKLM', 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run')) | Out-Null
      $cands.Add(@('HKCU', 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run')) | Out-Null
    }
  }
  foreach ($c in $cands) {
    $v = Get-RegRawValue -Hive $c[0] -SubKey $c[1] -Name $regName
    if ($null -ne $v -and ($v -is [byte[]]) -and $v.Length -ge 1) {
      $result.found = $true
      $result.hive = $c[0]
      $result.key = $c[1]
      $result.value = [byte[]]$v
      return $result
    }
  }
  return $result
}

function Count-RunValues {
  param([string]$Hive, [string]$SubKey)
  $root = [Microsoft.Win32.Registry]::LocalMachine
  if ($Hive -eq 'HKCU') { $root = [Microsoft.Win32.Registry]::CurrentUser }
  $k = $root.OpenSubKey($SubKey)
  $n = 0
  if ($null -ne $k) {
    try {
      foreach ($vn in $k.GetValueNames()) {
        $kind = $k.GetValueKind($vn)
        if ($kind -eq [Microsoft.Win32.RegistryValueKind]::String -or $kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) {
          $val = $k.GetValue($vn, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
          if ($val -is [string] -and $val.Trim().Length -gt 0 -and $vn.Length -gt 0) { $n++ }
        }
      }
    } finally {
      $k.Close()
    }
  }
  return $n
}

function Count-StartupFolder {
  param([string]$Dir)
  $n = 0
  if ($Dir -and (Test-Path -LiteralPath $Dir)) {
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue)) {
      if ($f.Name -ieq 'desktop.ini') { continue }
      $n++
    }
  }
  return $n
}

function Get-DdrTypeName {
  param([int]$Code)
  switch ($Code) {
    20 { return 'DDR' }
    21 { return 'DDR2' }
    24 { return 'DDR3' }
    26 { return 'DDR4' }
    27 { return 'LPDDR' }
    28 { return 'LPDDR2' }
    29 { return 'LPDDR3' }
    30 { return 'LPDDR4' }
    34 { return 'DDR5' }
    35 { return 'LPDDR5' }
    default { return '' }
  }
}

function Convert-SvcState {
  param([string]$State)
  switch ($State) {
    'Running' { return 'Running' }
    'Stopped' { return 'Stopped' }
    'Paused' { return 'Paused' }
    'Start Pending' { return 'Start pending' }
    'Stop Pending' { return 'Stop pending' }
    'Pause Pending' { return 'Pause pending' }
    'Continue Pending' { return 'Continue pending' }
    default { return $State }
  }
}

Write-Host "=== Blood Task Manager 1:1 DATA + PIXEL VERIFICATION ==="
Write-Host ("Host: {0}   Time: {1}" -f $env:COMPUTERNAME, (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
Write-Host ("DumpExe: {0}   RefDir: {1}   OurDir: {2}" -f $DumpExe, $RefDir, $OurDir)
Write-Host ""

# ===========================================================================
# Part A — 1:1 Live Data / Grouping / Ordering Verification
# ===========================================================================
Write-Host "--- Part A: Live Data, Grouping & Ordering Verification ---"

$dump = Invoke-TmDump -Exe $DumpExe -TimeoutMs 180000
if ($dump.ExitCode -ne 0) {
  Write-Host ("tm_dump.exe failed: exit={0} stderr={1}" -f $dump.ExitCode, $dump.StdErr) -ForegroundColor Red
  exit 1
}
if ($dump.StdErr -and $dump.StdErr.Trim().Length -gt 0) {
  Write-Host ("tm_dump stderr: {0}" -f $dump.StdErr.Trim()) -ForegroundColor Yellow
}
$dumpJsonPath = Join-Path $OurDir 'tm_dump.json'
[System.IO.File]::WriteAllText($dumpJsonPath, $dump.StdOut, $script:Utf8NoBom)
try {
  $dj = $dump.StdOut | ConvertFrom-Json
} catch {
  Write-Host ("tm_dump stdout is not valid JSON: {0}" -f $_.Exception.Message) -ForegroundColor Red
  exit 1
}
Add-Check 'dump_json_valid' 'dump' ($null -ne $dj.headers -and $null -ne $dj.counts -and $null -ne $dj.proc_rows_grouped) ("parsed tm_dump JSON: " + $dump.StdOut.Length + " chars")

$grouped = @($dj.proc_rows_grouped)
$counts = $dj.counts
$headersDump = @($grouped | Where-Object { [int]$_.kind -eq 0 })

# ---- headers sanity ----
$hdrPct = @($dj.headers.cpu, $dj.headers.mem, $dj.headers.disk, $dj.headers.net, $dj.headers.gpu)
$hdrOk = $true
foreach ($h in $hdrPct) { if ([string]$h -notmatch '^\d{1,3}%$') { $hdrOk = $false } }
if ([string]$dj.headers.os_ver -notmatch 'Windows') { $hdrOk = $false }
if (([string]$dj.headers.cpu_brand).Length -eq 0) { $hdrOk = $false }
if (([string]$dj.headers.mem_hdr_right).Length -eq 0) { $hdrOk = $false }
if ([string]$dj.headers.mem_top_scale -notmatch 'GB') { $hdrOk = $false }
if (([string]$dj.headers.hist_since).Length -eq 0) { $hdrOk = $false }
Add-Check 'headers_valid' 'headers' $hdrOk ("cpu=$($dj.headers.cpu) mem=$($dj.headers.mem) disk=$($dj.headers.disk) net=$($dj.headers.net) gpu=$($dj.headers.gpu) os='$($dj.headers.os_ver)'")

# ---- Processes ----
$liveProcs = @(Get-Process -ErrorAction SilentlyContinue)
$liveProcCount = $liveProcs.Count
$procTotalDiff = [Math]::Abs([int]$counts.proc_total - $liveProcCount)
Add-Check 'proc_total' 'processes' ($procTotalDiff -le 10) ("dump proc_total=$($counts.proc_total) live Get-Process=$liveProcCount diff=$procTotalDiff (tol 10)")

# section header ordering: Apps -> Background processes -> Windows processes
$expectPrefixes = @('Apps (', 'Background processes (', 'Windows processes (')
$orderOk = $true
$orderWhy = ''
$seenSec = @{}
$lastSec = -1
foreach ($h in $headersDump) {
  $nm = [string]$h.name
  $matchedSec = -1
  for ($k = 0; $k -lt 3; $k++) {
    if ($nm.StartsWith($expectPrefixes[$k], [System.StringComparison]::Ordinal)) { $matchedSec = $k }
  }
  if ($matchedSec -lt 0) { $orderOk = $false; $orderWhy = "unknown header '$nm'" }
  elseif ($matchedSec -le $lastSec) { $orderOk = $false; $orderWhy = "out-of-order header '$nm'" }
  elseif ([int]$h.section_id -ne $matchedSec) { $orderOk = $false; $orderWhy = "section_id mismatch on '$nm'" }
  $seenSec[$matchedSec] = $true
  $lastSec = $matchedSec
}
for ($k = 0; $k -lt 3; $k++) {
  if (-not $seenSec.ContainsKey($k)) { $orderOk = $false; $orderWhy = "missing section header $($expectPrefixes[$k])" }
}
$hdrNameList = @($headersDump | ForEach-Object { [string]$_.name })
$orderDetail = "headers=[" + ($hdrNameList -join ' -> ') + "]"
if ($orderWhy -ne '') { $orderDetail += " ; $orderWhy" }
Add-Check 'proc_section_order' 'processes' $orderOk $orderDetail

# per-section header counts vs actual group rows (includes Apps header count)
$secActual = @(0, 0, 0)
$secHdrCounts = @(-1, -1, -1)
$secBad = New-Object System.Collections.ArrayList
for ($sec = 0; $sec -lt 3; $sec++) {
  $startIdx = -1
  for ($i = 0; $i -lt $grouped.Count; $i++) {
    if ([int]$grouped[$i].kind -eq 0 -and [int]$grouped[$i].section_id -eq $sec) { $startIdx = $i; break }
  }
  if ($startIdx -lt 0) { $secBad.Add("sec$sec missing header") | Out-Null; continue }
  $m = [regex]::Match([string]$grouped[$startIdx].name, '\((\d+)\)\s*$')
  if ($m.Success) { $secHdrCounts[$sec] = [int]$m.Groups[1].Value } else { $secBad.Add("sec$sec header unparsable") | Out-Null }
  $actual = 0
  for ($i = $startIdx + 1; $i -lt $grouped.Count; $i++) {
    if ([int]$grouped[$i].kind -eq 0) { break }
    if ([int]$grouped[$i].kind -eq 1) { $actual++ }
  }
  $secActual[$sec] = $actual
  if ($secHdrCounts[$sec] -ne $actual) { $secBad.Add("sec$sec header=$($secHdrCounts[$sec]) rows=$actual") | Out-Null }
}
if ($secHdrCounts[0] -ne [int]$counts.apps) { $secBad.Add("Apps header=$($secHdrCounts[0]) counts.apps=$($counts.apps)") | Out-Null }
if ($secHdrCounts[1] -ne [int]$counts.bg) { $secBad.Add("Bg header=$($secHdrCounts[1]) counts.bg=$($counts.bg)") | Out-Null }
if ($secHdrCounts[2] -ne [int]$counts.win) { $secBad.Add("Win header=$($secHdrCounts[2]) counts.win=$($counts.win)") | Out-Null }
$secOk = ($secBad.Count -eq 0)
$secDetail = "Apps hdr=$($secHdrCounts[0]) rows=$($secActual[0]) counts=$($counts.apps); Bg hdr=$($secHdrCounts[1]) rows=$($secActual[1]) counts=$($counts.bg); Win hdr=$($secHdrCounts[2]) rows=$($secActual[2]) counts=$($counts.win)"
if ($secBad.Count -gt 0) { $secDetail += " ; " + ($secBad -join '; ') }
Add-Check 'section_header_counts' 'processes' $secOk $secDetail

$rowsInvOk = (([int]$counts.proc_rows -eq $grouped.Count) -and ([int]$counts.proc_rows -eq ([int]$counts.apps + [int]$counts.bg + [int]$counts.win + $headersDump.Count)))
Add-Check 'proc_rows_invariant' 'processes' $rowsInvOk ("counts.proc_rows=$($counts.proc_rows) grouped=$($grouped.Count) apps+bg+win+headers=$([int]$counts.apps + [int]$counts.bg + [int]$counts.win + $headersDump.Count)")

# Apps: no path-like C:\...\*.exe titles
$appsRows = @($grouped | Where-Object { [int]$_.kind -ne 0 -and [int]$_.section_id -eq 0 })
$badAppTitles = New-Object System.Collections.ArrayList
foreach ($r in $appsRows) {
  $nm = [string]$r.name
  if ($nm -match '(?i)^[a-z]:\\' -or $nm -match '(?i)\\.*\.exe\s*$') { $badAppTitles.Add($nm) | Out-Null }
}
$appsTitleDetail = "apps rows=$($appsRows.Count) pathlike=$($badAppTitles.Count)"
if ($badAppTitles.Count -gt 0) { $appsTitleDetail += " ; " + (($badAppTitles | Select-Object -First 4) -join ' | ') }
Add-Check 'apps_no_pathlike_titles' 'processes' ($badAppTitles.Count -eq 0) $appsTitleDetail

# no Status == "Running" in Processes rows
$runningStatus = @($grouped | Where-Object { [int]$_.kind -ne 0 -and [string]$_.status -ieq 'Running' })
Add-Check 'proc_no_running_status' 'processes' ($runningStatus.Count -eq 0) ("rows with Status='Running': $($runningStatus.Count) (Status column stays blank unless Not responding/Suspended/Efficiency mode)")

# no 0.0% / -0.0% / 0.0 MB/s / 0.0 Mbps in Processes rows
$badCpu0 = @($grouped | Where-Object { [int]$_.kind -ne 0 -and [string]$_.cpu -match '^-?0\.0%$' })
$badDisk0 = @($grouped | Where-Object { [int]$_.kind -ne 0 -and [string]$_.disk -match '^-?0\.0\s*MB/s$' })
$badNet0 = @($grouped | Where-Object { [int]$_.kind -ne 0 -and [string]$_.net -match '^-?0\.0\s*Mbps$' })
$zeroBadCount = $badCpu0.Count + $badDisk0.Count + $badNet0.Count
Add-Check 'proc_no_zero_point_zero' 'processes' ($zeroBadCount -eq 0) ("cpu '0.0%'=$($badCpu0.Count) disk '0.0 MB/s'=$($badDisk0.Count) net '0.0 Mbps'=$($badNet0.Count)")

# alphabetical ordering within each section
$alphaViol = New-Object System.Collections.ArrayList
$curSec = -1
$prevName = $null
foreach ($r in $grouped) {
  if ([int]$r.kind -eq 0) { $curSec = [int]$r.section_id; $prevName = $null; continue }
  if ([int]$r.kind -ne 1) { continue }
  $nm = [string]$r.name
  if ($null -ne $prevName) {
    $cmp = [string]::CompareOrdinal($prevName.ToLowerInvariant(), $nm.ToLowerInvariant())
    if ($cmp -gt 0) { $alphaViol.Add("sec$curSec '$prevName' > '$nm'") | Out-Null }
  }
  $prevName = $nm
}
$alphaDetail = "violations=$($alphaViol.Count)"
if ($alphaViol.Count -gt 0) { $alphaDetail += " ; first: " + $alphaViol[0] }
Add-Check 'proc_alphabetical' 'processes' ($alphaViol.Count -eq 0) $alphaDetail

# proc_rows_mem_desc strictly non-increasing MB
$mdRows = @($dj.proc_rows_mem_desc)
$mdVals = New-Object System.Collections.ArrayList
$mdBadParse = 0
foreach ($r in $mdRows) {
  $v = ConvertTo-MemMB ([string]$r.mem)
  if ([double]::IsNaN($v)) { $mdBadParse++ } else { $mdVals.Add($v) | Out-Null }
}
$mdViol = 0
$mdFirstViol = ''
for ($i = 1; $i -lt $mdVals.Count; $i++) {
  if ([double]$mdVals[$i] -gt ([double]$mdVals[$i - 1] + 1e-6)) {
    $mdViol++
    if ($mdFirstViol -eq '') { $mdFirstViol = "idx $i : $($mdVals[$i-1]) MB < $($mdVals[$i]) MB" }
  }
}
$mdRange = 'n/a'
if ($mdVals.Count -ge 2) { $mdRange = "$([Math]::Round([double]$mdVals[0],1)) .. $([Math]::Round([double]$mdVals[$mdVals.Count-1],1)) MB" }
$mdOk = ($mdRows.Count -eq 25) -and ($mdBadParse -eq 0) -and ($mdViol -eq 0) -and ($mdVals.Count -ge 2)
$mdDetail = "rows=$($mdRows.Count) parsed=$($mdVals.Count) violations=$mdViol range=$mdRange"
if ($mdFirstViol -ne '') { $mdDetail += " ; first: $mdFirstViol" }
Add-Check 'proc_mem_desc_monotonic' 'processes' $mdOk $mdDetail

# proc_rows_flat: zero section headers
$flat = $dj.proc_rows_flat
$flatSampleRows = @($flat.rows)
$flatBadSample = @($flatSampleRows | Where-Object { [int]$_.kind -eq 0 }).Count
Add-Check 'proc_flat_no_headers' 'processes' (([int]$flat.kind0_count -eq 0) -and ($flatBadSample -eq 0) -and ([int]$flat.count -gt 0)) ("flat count=$($flat.count) kind0_count=$($flat.kind0_count) sample_kind0=$flatBadSample")
$flatSum = [int]$counts.apps + [int]$counts.bg + [int]$counts.win
Add-Check 'proc_flat_count_matches' 'processes' ([int]$flat.count -eq $flatSum) ("flat count=$($flat.count) apps+bg+win=$flatSum")

# core system processes in Windows processes
$pid4Rows = @($grouped | Where-Object { [int]$_.kind -ne 0 -and [int]$_.pid -eq 4 })
$pid4Sec2 = @($pid4Rows | Where-Object { [int]$_.section_id -eq 2 }).Count
$svcExeRows = @($grouped | Where-Object { [int]$_.kind -ne 0 -and ([string]$_.exe -ieq 'svchost.exe' -or [string]$_.exe -ieq 'csrss.exe') })
$svcExeSec2 = @($svcExeRows | Where-Object { [int]$_.section_id -eq 2 }).Count
$csrssRows = @($svcExeRows | Where-Object { [string]$_.exe -ieq 'csrss.exe' })
$svchostRows = @($svcExeRows | Where-Object { [string]$_.exe -ieq 'svchost.exe' })
$coreOk = ($pid4Rows.Count -ge 1) -and ($pid4Sec2 -eq $pid4Rows.Count) -and ($svcExeRows.Count -ge 2) -and ($svcExeSec2 -eq $svcExeRows.Count) -and ($csrssRows.Count -ge 1) -and ($svchostRows.Count -ge 1)
Add-Check 'core_procs_windows_section' 'processes' $coreOk ("System(pid4) rows=$($pid4Rows.Count) in_sec2=$pid4Sec2; svchost rows=$($svchostRows.Count) in_sec2=$(@($svchostRows | Where-Object { [int]$_.section_id -eq 2 }).Count); csrss rows=$($csrssRows.Count) in_sec2=$(@($csrssRows | Where-Object { [int]$_.section_id -eq 2 }).Count)")

# search_empty == 0
$seCount = [int]$dj.search_empty.proc_rows
Add-Check 'search_empty_zero' 'processes' ($seCount -eq 0) ("search 'zzzz_no_such_9999' -> proc_rows=$seCount")

# search_pid4 finds System (PID 4)
$sp = $dj.search_pid4
$spProcs = @($sp.proc_rows)
$pid4InFirst5 = @($spProcs | Where-Object { [int]$_.pid -eq 4 }).Count -gt 0
$sysRowOk = $false
if ($pid4InFirst5) { $sysRowOk = $true }
elseif (([bool]$sp.system_found) -and ($null -ne $sp.system_row) -and ([int]$sp.system_row.pid -eq 4)) { $sysRowOk = $true }
$sysNameOk = $false
foreach ($r in $spProcs) {
  if ([int]$r.pid -eq 4 -and (([string]$r.name -match '(?i)system') -or ([string]$r.exe -match '(?i)system'))) { $sysNameOk = $true }
}
if ($null -ne $sp.system_row) {
  if ([int]$sp.system_row.pid -eq 4 -and (([string]$sp.system_row.name -match '(?i)system') -or ([string]$sp.system_row.exe -match '(?i)system'))) { $sysNameOk = $true }
}
$spNames = @($spProcs | ForEach-Object { "$($_.name)($($_.pid))" })
Add-Check 'search_pid4_finds_system' 'processes' ($sysRowOk -and $sysNameOk) ("proc_count=$($sp.proc_count) first5=[$($spNames -join ', ')] system_found=$($sp.system_found) detail_system_found=$($sp.detail_system_found)")

# per-process Memory vs live Working Set - Private (Get-Counter, joined by ID Process)
$wsMap = @{}
$wsSource = 'none'
$wsLastErr = ''
for ($counterTry = 0; $counterTry -lt 3; $counterTry++) {
  try {
    $counterErrs = @()
    $csObj = Get-Counter -Counter @('\Process(*)\ID Process', '\Process(*)\Working Set - Private') -MaxSamples 1 -ErrorAction SilentlyContinue -ErrorVariable counterErrs
    $idByInst = @{}
    $wsByInst = @{}
    foreach ($o in @($csObj)) {
      foreach ($smp in @($o.CounterSamples)) {
        if ($null -eq $smp) { continue }
        $stVal = 0
        try { $stVal = [int]$smp.Status } catch { $stVal = 0 }
        if ($stVal -ne 0) { continue }
        $inst = ([string]$smp.InstanceName).ToLowerInvariant()
        if ($inst -eq '_total' -or $inst -eq '') { continue }
        $path = ([string]$smp.Path).ToLowerInvariant()
        if ($path.EndsWith('\id process')) {
          $idByInst[$inst] = [int][Math]::Round([double]$smp.CookedValue)
        } elseif ($path.EndsWith('\working set - private')) {
          $wsByInst[$inst] = [double]$smp.CookedValue
        }
      }
    }
    foreach ($k in @($wsByInst.Keys)) {
      if ($idByInst.ContainsKey($k)) {
        $procId = [int]$idByInst[$k]
        if ($procId -gt 0) { $wsMap[$procId] = [double]$wsByInst[$k] }
      }
    }
    if ($wsMap.Count -gt 50) { $wsSource = 'Get-Counter'; break }
    if ($counterErrs.Count -gt 0) { $wsLastErr = $counterErrs[0].Exception.Message }
  } catch {
    $wsLastErr = $_.Exception.Message
  }
  Start-Sleep -Milliseconds 150
}
if ($wsSource -eq 'none') {
  if ($wsLastErr -ne '') { $wsSource = 'Get-Process-fallback: ' + $wsLastErr }
  else { $wsSource = 'Get-Process-fallback: insufficient Get-Counter samples' }
}

$details = @($dj.details)
$memCompared = 0
$memMatched = 0
$memMismatch = New-Object System.Collections.ArrayList
foreach ($row in $details) {
  $rpid = [int]$row.pid
  $memK = ConvertTo-MemKB ([string]$row.mem)
  if ([double]::IsNaN($memK)) { continue }
  $bytes = $memK * 1024.0
  if ($wsMap.ContainsKey($rpid)) {
    $live = [double]$wsMap[$rpid]
    $diff = $bytes - $live
    $tol = [Math]::Max(10.0 * 1024 * 1024, 0.35 * $live)
    $memCompared++
    if ([Math]::Abs($diff) -le $tol) { $memMatched++ }
    else { $memMismatch.Add("$($row.name)($rpid) dump=$([Math]::Round($bytes / 1MB, 1))MB live=$([Math]::Round($live / 1MB, 1))MB") | Out-Null }
  } elseif ($wsSource -like 'Get-Process-fallback*' -or $wsSource -eq 'Get-Counter-no-samples') {
    $lp = Get-Process -Id $rpid -ErrorAction SilentlyContinue
    if ($null -ne $lp) {
      $memCompared++
      $wsBytes = [double]$lp.WorkingSet64
      $privBytes = [double]$lp.PrivateMemorySize64
      if ($bytes -le ($wsBytes * 1.15 + 4MB) -and $bytes -ge ($privBytes * 0.20)) { $memMatched++ }
      else { $memMismatch.Add("$($row.name)($rpid) dump=$([Math]::Round($bytes / 1MB, 1))MB ws64=$([Math]::Round($wsBytes / 1MB, 1))MB priv=$([Math]::Round($privBytes / 1MB, 1))MB") | Out-Null }
    }
  }
}
$memPct = 0.0
if ($memCompared -gt 0) { $memPct = 100.0 * $memMatched / $memCompared }
$memWsOk = ($memCompared -ge 10) -and ($memPct -ge 75.0)
$memWsDetail = "source=$wsSource compared=$memCompared matched=$memMatched ($([Math]::Round($memPct,1))%) tol=max(10MB,35%)"
if ($memMismatch.Count -gt 0) { $memWsDetail += " ; mismatch: " + (($memMismatch | Select-Object -First 4) -join ' | ') }
Add-Check 'proc_memory_ws_private' 'processes' $memWsOk $memWsDetail

# ---- Performance CPU ----
$cpuList = @(Get-CimInstance Win32_Processor)
$cpu0 = $cpuList[0]
$gtCpuName = ([string]$cpu0.Name).Trim()
$gtSockets = $cpuList.Count
$gtCores = 0
$gtLogical = 0
foreach ($c in $cpuList) {
  $gtCores += [int]$c.NumberOfCores
  $gtLogical += [int]$c.NumberOfLogicalProcessors
}
$gtBaseGhz = [double]$cpu0.MaxClockSpeed / 1000.0
$compSys = Get-CimInstance Win32_ComputerSystem
$hvPresent = [bool]$compSys.HypervisorPresent
$vfEnabled = $false
try { $vfEnabled = [bool]$cpu0.VirtualizationFirmwareEnabled } catch { $vfEnabled = $false }
$gtVirt = ($hvPresent -or $vfEnabled)
$perfCpu = @($dj.perf_cpu)

$brandDump = (([string]$dj.headers.cpu_brand) -replace '\s+', ' ').Trim()
$brandGt = ($gtCpuName -replace '\s+', ' ').Trim()
$brandOk = [string]::Equals($brandDump, $brandGt, [System.StringComparison]::OrdinalIgnoreCase)
Add-Check 'cpu_brand' 'perf_cpu' $brandOk ("dump='$($dj.headers.cpu_brand)' Win32_Processor.Name='$gtCpuName'")

$sockOk = ([int]$counts.cpu_sockets -eq $gtSockets) -and ([string]$perfCpu[7] -eq [string]$gtSockets)
Add-Check 'cpu_sockets' 'perf_cpu' $sockOk ("counts.cpu_sockets=$($counts.cpu_sockets) perf_cpu[7]='$($perfCpu[7])' wmi=$gtSockets")
$coresOk = ([int]$counts.cpu_cores -eq $gtCores) -and ([string]$perfCpu[8] -eq [string]$gtCores)
Add-Check 'cpu_cores' 'perf_cpu' $coresOk ("counts.cpu_cores=$($counts.cpu_cores) perf_cpu[8]='$($perfCpu[8])' wmi=$gtCores")
$logOk = ([int]$counts.cpu_logical -eq $gtLogical) -and ([string]$perfCpu[9] -eq [string]$gtLogical)
Add-Check 'cpu_logical' 'perf_cpu' $logOk ("counts.cpu_logical=$($counts.cpu_logical) perf_cpu[9]='$($perfCpu[9])' wmi=$gtLogical")

$baseStr = ([string]$perfCpu[6]) -replace '\s*GHz\s*$', ''
$dumpBaseGhz = To-Double $baseStr
$baseOk = (-not [double]::IsNaN($dumpBaseGhz)) -and ([Math]::Abs($dumpBaseGhz - $gtBaseGhz) -le 0.15)
Add-Check 'cpu_base_speed' 'perf_cpu' $baseOk ("dump perf_cpu[6]='$($perfCpu[6])' parsed=$([Math]::Round($dumpBaseGhz,2))GHz wmi MaxClockSpeed=$($cpu0.MaxClockSpeed)MHz ($gtBaseGhz GHz)")

$virtDump = [string]$perfCpu[10]
if ($gtVirt) { $virtOk = ($virtDump -eq 'Enabled') } else { $virtOk = ($virtDump -eq 'Enabled' -or $virtDump -eq 'Disabled') }
Add-Check 'cpu_virtualization' 'perf_cpu' $virtOk ("dump='$virtDump' HypervisorPresent=$hvPresent VirtualizationFirmwareEnabled=$vfEnabled expected=$(if ($gtVirt) { 'Enabled' } else { 'Enabled/Disabled' })")

$osInfo = Get-CimInstance Win32_OperatingSystem
$gtUptimeSec = ((Get-Date) - [datetime]$osInfo.LastBootUpTime).TotalSeconds
$dumpUptimeSec = ConvertTo-UptimeSeconds ([string]$perfCpu[5])
$upDelta = [Math]::Abs($dumpUptimeSec - $gtUptimeSec)
$upOk = (-not [double]::IsNaN($dumpUptimeSec)) -and ($upDelta -le 5.0)
Add-Check 'cpu_uptime' 'perf_cpu' $upOk ("dump perf_cpu[5]='$($perfCpu[5])' ($([Math]::Round($dumpUptimeSec,1))s) live boot-relative=$([Math]::Round($gtUptimeSec,1))s delta=$([Math]::Round($upDelta,1))s (tol 12s)")

$wmiProcs = @(Get-CimInstance Win32_Process)
$gtThreads = 0
$gtHandles = 0
foreach ($wp in $wmiProcs) {
  $gtThreads += [int]$wp.ThreadCount
  $gtHandles += [int]$wp.HandleCount
}
if ($gtThreads -le 0) {
  foreach ($lp in $liveProcs) {
    try { $gtThreads += $lp.Threads.Count } catch { }
  }
}
$tRel = [Math]::Abs([double]$counts.threads - $gtThreads) / [Math]::Max(1.0, [double]$gtThreads)
$hRel = [Math]::Abs([double]$counts.handles - $gtHandles) / [Math]::Max(1.0, [double]$gtHandles)
$thOk = ($tRel -le 0.10) -and ($hRel -le 0.10)
Add-Check 'cpu_threads_handles' 'perf_cpu' $thOk ("threads dump=$($counts.threads) live=$gtThreads ($([Math]::Round($tRel * 100, 1))%); handles dump=$($counts.handles) live=$gtHandles ($([Math]::Round($hRel * 100, 1))%) (tol 10%)")

# ---- Performance Memory ----
$memMods = @(Get-CimInstance Win32_PhysicalMemory)
$gtInstalledBytes = 0.0
foreach ($m in $memMods) { $gtInstalledBytes += [double]$m.Capacity }
$gtInstalledGB = $gtInstalledBytes / 1GB
$hdrRight = [string]$dj.headers.mem_hdr_right
$memHdrM = [regex]::Match($hdrRight, '^\s*([\d\.]+)\s*GB\s+(\S+)')
$hdrGb = [double]::NaN
$hdrType = ''
if ($memHdrM.Success) { $hdrGb = To-Double $memHdrM.Groups[1].Value; $hdrType = $memHdrM.Groups[2].Value }
$hdrSizeOk = (-not [double]::IsNaN($hdrGb)) -and ([Math]::Abs($hdrGb - $gtInstalledGB) -le 0.15)
Add-Check 'mem_hdr_size' 'perf_mem' $hdrSizeOk ("dump='$hdrRight' Win32_PhysicalMemory sum=$([Math]::Round($gtInstalledGB,2))GB parsed=$hdrGb GB")

$memCode = 0
if ($memMods.Count -gt 0) {
  $smb = 0
  try { if ($null -ne $memMods[0].SMBIOSMemoryType) { $smb = [int]$memMods[0].SMBIOSMemoryType } } catch { $smb = 0 }
  $mt = 0
  try { if ($null -ne $memMods[0].MemoryType) { $mt = [int]$memMods[0].MemoryType } } catch { $mt = 0 }
  if ($smb -ne 0) { $memCode = $smb } else { $memCode = $mt }
}
$gtDdrType = Get-DdrTypeName $memCode
if ($gtDdrType -ne '') {
  $ddrOk = [string]::Equals($hdrType, $gtDdrType, [System.StringComparison]::OrdinalIgnoreCase)
} else {
  $ddrOk = ($hdrType -match '(?i)^(DDR|LPDDR)')
}
Add-Check 'mem_hdr_type' 'perf_mem' $ddrOk ("dump type='$hdrType' wmi SMBIOSMemoryType=$memCode mapped='$gtDdrType'")

$pmVals = @($dj.perf_mem.vals)
$slotsStr = [string]$pmVals[7]
$slotM = [regex]::Match($slotsStr, '^\s*(\d+)\s+of\s+(\d+)\s*$')
$slotUsed = -1
$slotTot = -1
if ($slotM.Success) { $slotUsed = [int]$slotM.Groups[1].Value; $slotTot = [int]$slotM.Groups[2].Value }
$gtPopulated = $memMods.Count
$gtSlotsTotal = 0
$memArrays = @(Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction SilentlyContinue)
foreach ($a in $memArrays) { if ($null -ne $a.MemoryDevices) { $gtSlotsTotal += [int]$a.MemoryDevices } }
if ($gtSlotsTotal -le 0) { $gtSlotsTotal = $gtPopulated }
$slotsOk = ($slotUsed -eq $gtPopulated) -and ($slotTot -eq $gtSlotsTotal) -and ($slotTot -ge $slotUsed)
Add-Check 'mem_slots' 'perf_mem' $slotsOk ("dump='$slotsStr' parsed=$slotUsed of $slotTot; Win32_PhysicalMemory populated=$gtPopulated, MemoryDevices total=$gtSlotsTotal")

$speedStr = [string]$pmVals[6]
$speedM = [regex]::Match($speedStr, '^\s*(\d+)\s*MT/s\s*$')
$dumpSpeed = -1
if ($speedM.Success) { $dumpSpeed = [int]$speedM.Groups[1].Value }
$gtSpeed = 0
foreach ($m in $memMods) {
  $sp = 0
  if ($null -ne $m.ConfiguredClockSpeed -and [int]$m.ConfiguredClockSpeed -gt 0) { $sp = [int]$m.ConfiguredClockSpeed }
  else { $sp = [int]$m.Speed }
  if ($sp -gt $gtSpeed) { $gtSpeed = $sp }
}
Add-Check 'mem_speed' 'perf_mem' (($dumpSpeed -eq $gtSpeed) -and ($dumpSpeed -gt 0)) ("dump='$speedStr' wmi max ConfiguredClockSpeed=$gtSpeed MT/s (speed fallback if unset)")

$ffStr = [string]$pmVals[8]
$ffCode = 0
if ($memMods.Count -gt 0) { $ffCode = [int]$memMods[0].FormFactor }
$ffExp = ''
switch ($ffCode) {
  7 { $ffExp = 'SIMM' }
  8 { $ffExp = 'DIMM' }
  11 { $ffExp = 'RIMM' }
  12 { $ffExp = 'SODIMM' }
  16 { $ffExp = 'Row of chips' }
  default { $ffExp = '' }
}
if ($ffExp -ne '') { $ffOk = [string]::Equals($ffStr, $ffExp, [System.StringComparison]::OrdinalIgnoreCase) }
else { $ffOk = ($ffStr.Length -gt 0) }
Add-Check 'mem_form_factor' 'perf_mem' $ffOk ("dump='$ffStr' wmi Win32_PhysicalMemory.FormFactor=$ffCode expected='$ffExp'")

$pm0 = [string]$pmVals[0]
$pm1 = [string]$pmVals[1]
$m0 = [regex]::Match($pm0, '^\s*([\d\.]+)\s*GB')
$m1 = [regex]::Match($pm1, '^\s*([\d\.]+)\s*GB')
$usedGb = -1.0
$availGb = -1.0
if ($m0.Success) { $usedGb = To-Double $m0.Groups[1].Value }
if ($m1.Success) { $availGb = To-Double $m1.Groups[1].Value }
$usableGb = [double]$osInfo.TotalVisibleMemorySize / 1024.0 / 1024.0
$usableSum = $usedGb + $availGb
$usableDiff = [Math]::Abs($usableSum - $usableGb)
$usableOk = (-not [double]::IsNaN($usedGb)) -and (-not [double]::IsNaN($availGb)) -and ($usableDiff -le 0.5)
Add-Check 'mem_inuse_avail_usable' 'perf_mem' $usableOk ("in_use='$pm0' avail='$pm1' sum=$([Math]::Round($usableSum,2))GB usable(TotalVisibleMemorySize)=$([Math]::Round($usableGb,2))GB diff=$([Math]::Round($usableDiff,2))GB (tol 0.5GB)")

$tsM = [regex]::Match([string]$dj.headers.mem_top_scale, '^\s*([\d\.]+)\s*GB')
$tsGb = -1.0
if ($tsM.Success) { $tsGb = To-Double $tsM.Groups[1].Value }
Add-Check 'mem_top_scale' 'perf_mem' (($tsGb -gt 0) -and ([Math]::Abs($tsGb - $usableGb) -le 0.15)) ("dump mem_top_scale='$($dj.headers.mem_top_scale)' usable=$([Math]::Round($usableGb,2))GB")

$comp = @($dj.perf_mem.comp)
$compSum = 0.0
foreach ($c in $comp) { $compSum += [double]$c }
$compOk = ($comp.Count -eq 4) -and ($compSum -ge 0.95) -and ($compSum -le 1.05)
Add-Check 'mem_comp_sum' 'perf_mem' $compOk ("comp=[$($comp -join ', ')] sum=$([Math]::Round($compSum,4)) (expect 0.95..1.05)")

# ---- Performance Disk / Net / GPU ----
$disks = @($dj.perf_disks)
Add-Check 'disk_count' 'perf_disk' (([int]$counts.disks -ge 1) -and ($disks.Count -eq [int]$counts.disks)) ("counts.disks=$($counts.disks) perf_disks=$($disks.Count)")
$sysDiskCount = 0
$pageDiskCount = 0
foreach ($dk in $disks) {
  $arr = @($dk)
  if ($arr.Count -ge 12) {
    if ([string]$arr[8] -eq 'Yes') { $sysDiskCount++ }
    if ([string]$arr[9] -eq 'Yes') { $pageDiskCount++ }
  }
}
Add-Check 'disk_system_flag' 'perf_disk' ($sysDiskCount -ge 1) ("disks with System disk=Yes: $sysDiskCount of $($disks.Count)")
Add-Check 'disk_pagefile_flag' 'perf_disk' ($pageDiskCount -ge 1) ("disks with Page file=Yes: $pageDiskCount of $($disks.Count)")

$nets = @($dj.perf_nets)
Add-Check 'net_count' 'perf_net' (([int]$counts.nets -ge 1) -and ($nets.Count -eq [int]$counts.nets)) ("counts.nets=$($counts.nets) perf_nets=$($nets.Count)")
$wslBad = New-Object System.Collections.ArrayList
$netIpv4Entries = New-Object System.Collections.ArrayList
$netLabels = New-Object System.Collections.ArrayList
foreach ($netEntry in $nets) {
  $arr = @($netEntry)
  $title = ''
  $adapter = ''
  $ipv4 = ''
  if ($arr.Count -gt 0) { $title = [string]$arr[0] }
  if ($arr.Count -gt 1) { $adapter = [string]$arr[1] }
  if ($arr.Count -gt 7) { $ipv4 = [string]$arr[7] }
  $netLabels.Add("$title/$adapter/$ipv4") | Out-Null
  if ($title -match '(?i)vEthernet\s*\(WSL\)' -or $adapter -match '(?i)vEthernet\s*\(WSL\)' -or $title -match '(?i)\bWSL\b' -or $adapter -match '(?i)\bWSL\b') {
    $wslBad.Add("$title | $adapter") | Out-Null
  }
  if ($ipv4.Trim().Length -gt 0) {
    $netIpv4Entries.Add([PSCustomObject]@{ title = $title; ipv4 = $ipv4.Trim() }) | Out-Null
  }
}
$wslDetail = "WSL/vEthernet matches=$($wslBad.Count) of $($nets.Count) adapters"
if ($wslBad.Count -gt 0) { $wslDetail += " ; " + ($wslBad -join ' | ') }
Add-Check 'net_no_wsl_vethernet' 'perf_net' ($wslBad.Count -eq 0) $wslDetail

$gtIPv4 = New-Object System.Collections.ArrayList
try {
  foreach ($ip in @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop)) {
    $a = [string]$ip.IPAddress
    if ($a -notlike '127.*' -and $a -notlike '169.254.*' -and $a.Length -gt 0) { $gtIPv4.Add($a) | Out-Null }
  }
} catch {
  foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
    foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
      if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $a = $ua.Address.IPAddressToString
        if ($a -notlike '127.*' -and $a -notlike '169.254.*') { $gtIPv4.Add($a) | Out-Null }
      }
    }
  }
}
$ipv4Total = 0
$ipv4Matched = 0
$ipv4Pairs = New-Object System.Collections.ArrayList
foreach ($ne in $netIpv4Entries) {
  $ipv4Total++
  $hit = $false
  foreach ($g in $gtIPv4) { if ($g -eq $ne.ipv4) { $hit = $true } }
  if ($hit) { $ipv4Matched++ }
  $ipv4Pairs.Add("$($ne.title)=$($ne.ipv4)[$(if ($hit) { 'ok' } else { 'MISS' })]") | Out-Null
}
$ipv4Ok = ($ipv4Total -ge 1) -and ($ipv4Matched -eq $ipv4Total)
Add-Check 'net_ipv4_matches' 'perf_net' $ipv4Ok ("dump: $($ipv4Pairs -join ', ') | Get-NetIPAddress IPv4: $($gtIPv4 -join ', ')")

$gpus = @($dj.perf_gpus)
$gpuNamesDump = New-Object System.Collections.ArrayList
foreach ($g in $gpus) {
  $arr = @($g)
  if ($arr.Count -gt 1) { $gpuNamesDump.Add([string]$arr[1]) | Out-Null }
}
Add-Check 'gpu_count' 'perf_gpu' (([int]$counts.gpus -ge 1) -and ($gpus.Count -eq [int]$counts.gpus) -and ($gpuNamesDump.Count -eq $gpus.Count)) ("counts.gpus=$($counts.gpus) perf_gpus=$($gpus.Count) names=[$($gpuNamesDump -join ' | ')]")

$vcNames = @()
foreach ($vc in @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)) {
  $vn = (([string]$vc.Name) -replace '\s+', ' ').Trim()
  if ($vn.Length -gt 0) { $vcNames += $vn }
}
$gpuMatched = 0
$gpuMissing = New-Object System.Collections.ArrayList
foreach ($gn in $gpuNamesDump) {
  $norm = (([string]$gn) -replace '\s+', ' ').Trim()
  $hit = $false
  foreach ($vn in $vcNames) {
    if ([string]::Equals($norm, $vn, [System.StringComparison]::OrdinalIgnoreCase)) { $hit = $true }
    elseif ($vn.Length -gt 3 -and $norm.IndexOf($vn, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit = $true }
    elseif ($norm.Length -gt 3 -and $vn.IndexOf($norm, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit = $true }
  }
  if ($hit) { $gpuMatched++ } else { $gpuMissing.Add($gn) | Out-Null }
}
$gpuNamesOk = ($gpuNamesDump.Count -ge 1) -and ($gpuMatched -eq $gpuNamesDump.Count)
$gpuDetail = "dump=[$($gpuNamesDump -join ' | ')] WMI=[$($vcNames -join ' | ')] matched=$gpuMatched/$($gpuNamesDump.Count)"
if ($gpuMissing.Count -gt 0) { $gpuDetail += " ; unmatched: " + ($gpuMissing -join ', ') }
Add-Check 'gpu_names_match_wmi' 'perf_gpu' $gpuNamesOk $gpuDetail

# ---- Startup apps ----
$regPowerSub = 'SYSTEM\CurrentControlSet\Control\Session Manager\Power'
$fwRaw = Get-RegRawValue -Hive 'HKLM' -SubKey $regPowerSub -Name 'FwPOSTTime'
$biosStr = [string]$dj.headers.bios_time
if ($null -ne $fwRaw) {
  $fwMs = [int]$fwRaw
  $gtBiosSec = [double]$fwMs / 1000.0
  $bm = [regex]::Match($biosStr, '^\s*([\d\.]+)\s*seconds?\s*$')
  $dumpBiosSec = -1.0
  if ($bm.Success) { $dumpBiosSec = To-Double $bm.Groups[1].Value }
  $biosOk = ($dumpBiosSec -ge 0) -and ([Math]::Abs($dumpBiosSec - $gtBiosSec) -le 0.2)
  Add-Check 'bios_time' 'startup' $biosOk ("dump='$biosStr' HKLM FwPOSTTime=$fwMs ms ($gtBiosSec s) parsed=$dumpBiosSec s diff=$([Math]::Round([Math]::Abs($dumpBiosSec - $gtBiosSec),3)) s (tol 0.2s)")
} else {
  $biosOk = ($biosStr.Trim().Length -eq 0)
  Add-Check 'bios_time' 'startup' $biosOk ("HKLM FwPOSTTime absent; dump bios_time='$biosStr' (expect empty when value absent)")
}

$startups = @($dj.startup)
$saChecked = 0
$saBad = New-Object System.Collections.ArrayList
foreach ($s in $startups) {
  $res = Find-StartupApproved -Row $s
  $dumpEnabled = ([int]$s.enabled -ne 0)
  $expEnabled = $true
  $v0 = -1
  if ($res.found) {
    $v0 = [int]([byte[]]$res.value)[0]
    $expEnabled = (($v0 % 2) -eq 0)
  }
  $statusMatch = (($dumpEnabled -and ([string]$s.status -eq 'Enabled')) -or ((-not $dumpEnabled) -and ([string]$s.status -eq 'Disabled')))
  $saChecked++
  if (($dumpEnabled -ne $expEnabled) -or (-not $statusMatch)) {
    $saBad.Add("$($s.name) [$($s.reg_name)] dump=$($s.status)/enabled=$($s.enabled) expectedEnabled=$expEnabled found=$($res.found) v0=$v0 hive=$($res.hive)") | Out-Null
  }
}
$saOk = ($saBad.Count -eq 0)
$saDetail = "checked=$saChecked mismatches=$($saBad.Count)"
if ($saBad.Count -gt 0) { $saDetail += " ; " + (($saBad | Select-Object -First 4) -join ' | ') }
Add-Check 'startup_approved' 'startup' $saOk $saDetail

$gtStartupCount = 0
$gtStartupCount += Count-RunValues -Hive 'HKCU' -SubKey 'Software\Microsoft\Windows\CurrentVersion\Run'
$gtStartupCount += Count-RunValues -Hive 'HKLM' -SubKey 'Software\Microsoft\Windows\CurrentVersion\Run'
$gtStartupCount += Count-RunValues -Hive 'HKLM' -SubKey 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
$userStartupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
$commonStartupDir = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Startup'
$gtStartupCount += Count-StartupFolder -Dir $userStartupDir
$gtStartupCount += Count-StartupFolder -Dir $commonStartupDir
$startupCntDiff = [Math]::Abs([int]$counts.startup - $gtStartupCount)
Add-Check 'startup_count' 'startup' ($startupCntDiff -le 2) ("dump counts.startup=$($counts.startup) rows=$($startups.Count) live Run+folder=$gtStartupCount diff=$startupCntDiff (tol 2)")

# ---- Users ----
$users = @($dj.users)
$userRows = @($users | Where-Object { [int]$_.kind -eq 0 })
$lukemRows = @($userRows | Where-Object { [string]$_.name -ieq 'Lukem' })
$lukemActive = @($lukemRows | Where-Object { [string]$_.status -eq 'Active' })
$usersOk = ($lukemActive.Count -ge 1)
$userDescList = @($userRows | ForEach-Object { "$($_.name):$($_.status)" })
Add-Check 'active_user_lukem' 'users' $usersOk ("user rows=[$($userDescList -join ', ')] total rows=$($users.Count); Lukem Active rows=$($lukemActive.Count)")

# ---- Details ----
$detailSeen = @{}
$dupPids = 0
$pidInvalid = 0
$detailPids = New-Object System.Collections.ArrayList
foreach ($d in $details) {
  $p = [int]$d.pid
  if ($p -le 0) { $pidInvalid++ }
  if ($detailSeen.ContainsKey($p)) { $dupPids++ } else { $detailSeen[$p] = $true }
  $detailPids.Add($p) | Out-Null
}
$missingPids = New-Object System.Collections.ArrayList
foreach ($p in $detailPids) {
  $procObj = Get-Process -Id $p -ErrorAction SilentlyContinue
  if ($null -eq $procObj) { $missingPids.Add($p) | Out-Null }
}
$detailPidOk = ($details.Count -ge 1) -and ($pidInvalid -eq 0) -and ($dupPids -eq 0) -and ($missingPids.Count -le 1)
$missingPidStr = 'none'
if ($missingPids.Count -gt 0) { $missingPidStr = ($missingPids -join ',') }
Add-Check 'details_pids_live' 'details' $detailPidOk ("rows=$($details.Count) live=$($details.Count - $missingPids.Count)/$($details.Count) missing=[$missingPidStr] invalid=$pidInvalid dup=$dupPids (tol <=1 exited since snapshot)")

$badMemFmt = New-Object System.Collections.ArrayList
foreach ($d in $details) {
  if ([string]$d.mem -notmatch '^\d{1,3}(,\d{3})* K$') { $badMemFmt.Add("$($d.name)='$($d.mem)'") | Out-Null }
}
$memFmtOk = ($details.Count -gt 0) -and ($badMemFmt.Count -eq 0)
$memFmtDetail = "rows=$($details.Count) bad=$($badMemFmt.Count) samples=[$(($details | Select-Object -First 5 | ForEach-Object { $_.mem }) -join ', ')]"
if ($badMemFmt.Count -gt 0) { $memFmtDetail += " ; " + (($badMemFmt | Select-Object -First 4) -join ' | ') }
Add-Check 'details_mem_format' 'details' $memFmtOk $memFmtDetail

$badCpuFmt = New-Object System.Collections.ArrayList
foreach ($d in $details) {
  $c = [string]$d.cpu
  if ($c -notmatch '^\d{2,3}$') { $badCpuFmt.Add("$($d.name)='$c'") | Out-Null; continue }
  $cv = [int]$c
  if ($cv -lt 0 -or $cv -gt 100) { $badCpuFmt.Add("$($d.name)='$c'") | Out-Null }
}
$cpuFmtOk = ($details.Count -gt 0) -and ($badCpuFmt.Count -eq 0)
$cpuFmtDetail = "rows=$($details.Count) bad=$($badCpuFmt.Count) samples=[$(($details | Select-Object -First 5 | ForEach-Object { $_.cpu }) -join ', ')]"
if ($badCpuFmt.Count -gt 0) { $cpuFmtDetail += " ; " + (($badCpuFmt | Select-Object -First 4) -join ' | ') }
Add-Check 'details_cpu_format' 'details' $cpuFmtOk $cpuFmtDetail

$shortSlash = New-Object System.Collections.ArrayList
foreach ($d in $details) {
  if (([string]$d.user).Contains('\')) { $shortSlash.Add("$($d.name)='$($d.user)'") | Out-Null }
}
Add-Check 'details_user_short' 'details' ($shortSlash.Count -eq 0) ("rows with backslash in default user: $($shortSlash.Count) of $($details.Count)")

$fullUsers = @($dj.details_full_user)
$fallbackNames = @('SYSTEM', '', 'LOCAL SERVICE', 'NETWORK SERVICE')
$fullSlashCount = 0
$fullBad = New-Object System.Collections.ArrayList
$first5Short = @()
for ($i = 0; $i -lt [Math]::Min(5, $details.Count); $i++) { $first5Short += [string]$details[$i].user }
for ($i = 0; $i -lt 5; $i++) {
  $shortU = ''
  if ($i -lt $first5Short.Count) { $shortU = $first5Short[$i] }
  $fullU = ''
  if ($i -lt $fullUsers.Count -and $null -ne $fullUsers[$i]) { $fullU = [string]$fullUsers[$i] }
  if ($fullU.Contains('\')) { $fullSlashCount++ }
  if ($shortU -ne '') {
    if ($fullU -eq $shortU) {
      $isFallback = ($fallbackNames -contains $shortU) -or ($shortU -match '^[A-Z ]+$')
      if (-not $isFallback) { $fullBad.Add("row$i short='$shortU' full='$fullU'") | Out-Null }
    } else {
      $suffix = '\' + $shortU
      if (-not $fullU.EndsWith($suffix, [System.StringComparison]::OrdinalIgnoreCase)) { $fullBad.Add("row$i short='$shortU' full='$fullU'") | Out-Null }
    }
  } elseif ($fullU -ne '') {
    $fullBad.Add("row$i short='' full='$fullU'") | Out-Null
  }
}
$noDomainSample = $true
foreach ($su in $first5Short) {
  if ($su -ne '' -and ($fallbackNames -notcontains $su) -and ($su -notmatch '^[A-Z ]+$')) { $noDomainSample = $false }
}
$fullOk = ($fullBad.Count -eq 0) -and (($fullSlashCount -ge 1) -or $noDomainSample)
$fullDetail = "full=[$((@($fullUsers)) -join ' | ')] short=[$($first5Short -join ' | ')] with_slash=$fullSlashCount"
if ($fullSlashCount -eq 0 -and $noDomainSample) { $fullDetail += " (no domain-qualified user sampled in first 5; identical domainless fallbacks)" }
if ($fullBad.Count -gt 0) { $fullDetail += " ; " + (($fullBad | Select-Object -First 4) -join ' ; ') }
Add-Check 'details_user_full' 'details' $fullOk $fullDetail

# ---- Services ----
$services = @($dj.services)
$svcMap = @{}
foreach ($ws in @(Get-CimInstance Win32_Service)) {
  $svcMap[([string]$ws.Name).ToLowerInvariant()] = $ws
}
$svcMissing = New-Object System.Collections.ArrayList
$svcStateBad = New-Object System.Collections.ArrayList
$svcPidBad = New-Object System.Collections.ArrayList
$pendStates = @('Start pending', 'Stop pending', 'Pause pending', 'Continue pending')
foreach ($s in $services) {
  $nmKey = ([string]$s.name).ToLowerInvariant()
  if (-not $svcMap.ContainsKey($nmKey)) { $svcMissing.Add([string]$s.name) | Out-Null; continue }
  $w = $svcMap[$nmKey]
  $expStatus = Convert-SvcState ([string]$w.State)
  $dumpStatus = [string]$s.status
  $stateOk = ($dumpStatus -eq $expStatus)
  if (-not $stateOk -and ($pendStates -contains $dumpStatus) -and ($pendStates -contains $expStatus)) { $stateOk = $true }
  if (-not $stateOk) { $svcStateBad.Add("$($s.name): dump='$dumpStatus' wmi='$($w.State)'") | Out-Null }
  $dumpSvcPid = 0
  if (([string]$s.pid).Trim().Length -gt 0) { $dumpSvcPid = [int]$s.pid }
  $wmiSvcPid = [int]$w.ProcessId
  $svcPidOk = ($dumpSvcPid -eq $wmiSvcPid)
  if (-not $svcPidOk -and ($pendStates -contains $dumpStatus -or $pendStates -contains $expStatus)) { $svcPidOk = $true }
  if (-not $svcPidOk) { $svcPidBad.Add("$($s.name): dumpPid=$dumpSvcPid wmiPid=$wmiSvcPid (state=$($w.State))") | Out-Null }
}
$svcOk = ($services.Count -ge 1) -and ($svcMissing.Count -eq 0) -and ($svcStateBad.Count -eq 0) -and ($svcPidBad.Count -eq 0)
$svcDetail = "sampled=$($services.Count) missing=$($svcMissing.Count) stateBad=$($svcStateBad.Count) pidBad=$($svcPidBad.Count)"
if ($svcMissing.Count -gt 0) { $svcDetail += " ; missing: " + (($svcMissing | Select-Object -First 4) -join ', ') }
if ($svcStateBad.Count -gt 0) { $svcDetail += " ; " + (($svcStateBad | Select-Object -First 3) -join ' | ') }
if ($svcPidBad.Count -gt 0) { $svcDetail += " ; " + (($svcPidBad | Select-Object -First 3) -join ' | ') }
Add-Check 'services_match_wmi' 'services' $svcOk $svcDetail

# ---- App history ----
$history = @($dj.history)
$histJunk = New-Object System.Collections.ArrayList
$histEmpty = 0
foreach ($h in $history) {
  $nm = [string]$h.name
  if ($nm.Trim().Length -eq 0) { $histEmpty++ }
  if ($nm -match '^\d+\.' -or $nm -match '(?i)(^|[^a-z0-9])com\.') { $histJunk.Add($nm) | Out-Null }
}
$histJunkOk = ($histJunk.Count -eq 0) -and ($histEmpty -eq 0)
$histJunkDetail = "rows=$($history.Count) junk=$($histJunk.Count) empty=$histEmpty"
if ($histJunk.Count -gt 0) { $histJunkDetail += " ; " + (($histJunk | Select-Object -First 5) -join ', ') }
Add-Check 'history_no_junk_names' 'history' $histJunkOk $histJunkDetail

$histOrderBad = New-Object System.Collections.ArrayList
for ($i = 1; $i -lt $history.Count; $i++) {
  $a = ([string]$history[$i - 1].name).ToLowerInvariant()
  $b = ([string]$history[$i].name).ToLowerInvariant()
  if ([string]::CompareOrdinal($a, $b) -gt 0) { $histOrderBad.Add("'$($history[$i-1].name)' > '$($history[$i].name)'") | Out-Null }
}
$histOrderDetail = "rows=$($history.Count) order violations=$($histOrderBad.Count)"
if ($history.Count -gt 0) { $histOrderDetail += " ; names=[$(($history | Select-Object -First 6 | ForEach-Object { $_.name }) -join ', ')...]" }
if ($histOrderBad.Count -gt 0) { $histOrderDetail += " ; first: " + $histOrderBad[0] }
Add-Check 'history_alphabetical' 'history' ($histOrderBad.Count -eq 0) $histOrderDetail

# ---- Top-15 Apps + Background processes comparison tables ----
function Build-TopTable {
  param($Rows, [string]$Title, $WsMap)
  $enriched = New-Object System.Collections.ArrayList
  foreach ($r in $Rows) {
    $mb = ConvertTo-MemMB ([string]$r.mem)
    if ([double]::IsNaN($mb)) { $mb = -1.0 }
    $enriched.Add([PSCustomObject]@{
      name = [string]$r.name
      pid = [int]$r.pid
      children = [int]$r.child_count
      mem_mb = [Math]::Round($mb, 1)
      mem = [string]$r.mem
      cpu = [string]$r.cpu
      live_mb = [double]::NaN
    }) | Out-Null
  }
  $sorted = @($enriched | Sort-Object -Property mem_mb -Descending | Select-Object -First 15)
  foreach ($e in $sorted) {
    if ($WsMap.ContainsKey($e.pid)) { $e.live_mb = [Math]::Round([double]$WsMap[$e.pid] / 1MB, 1) }
  }
  Write-Host ""
  Write-Host $Title
  Write-Host ("  {0,-34} {1,7} {2,5} {3,12} {4,12} {5,9}" -f 'Name', 'PID', 'Kids', 'Dump Mem', 'Live PID MB', 'Delta MB')
  Write-Host ("  " + ("-" * 92))
  foreach ($e in $sorted) {
    $liveStr = 'n/a'
    $deltaStr = 'n/a'
    if (-not [double]::IsNaN($e.live_mb)) {
      $liveStr = ("{0:F1}" -f $e.live_mb)
      $deltaStr = ("{0:F1}" -f ($e.mem_mb - $e.live_mb))
    }
    $nm = $e.name
    if ($nm.Length -gt 34) { $nm = $nm.Substring(0, 33) }
    Write-Host ("  {0,-34} {1,7} {2,5} {3,12} {4,12} {5,9}" -f $nm, $e.pid, $e.children, ("{0:F1} MB" -f $e.mem_mb), $liveStr, $deltaStr)
  }
  return $sorted
}

$topApps = @(Build-TopTable -Rows @($grouped | Where-Object { [int]$_.kind -eq 1 -and [int]$_.section_id -eq 0 }) -Title 'Top-15 Apps (dump memory desc vs live Get-Counter Working Set - Private for primary PID)' -WsMap $wsMap)
$topBg = @(Build-TopTable -Rows @($grouped | Where-Object { [int]$_.kind -eq 1 -and [int]$_.section_id -eq 1 }) -Title 'Top-15 Background processes (dump memory desc vs live Get-Counter Working Set - Private for primary PID)' -WsMap $wsMap)

# ---- Best-effort read-only UIAutomation inspection of live stock Taskmgr.exe ----
$uia = [ordered]@{
  available = $false
  reason = ''
  process = ''
  window_title = ''
  tabs = @()
  expected_tabs = @('Processes', 'Performance', 'App history', 'Startup apps', 'Users', 'Details', 'Services', 'Settings')
  tab_matches = 0
}
try {
  $stockProcs = @(Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero })
  $stockExe = Join-Path $env:WINDIR 'System32\Taskmgr.exe'
  if ($stockProcs.Count -eq 0) {
    if (Test-Path -LiteralPath $stockExe) { $uia.reason = 'no running stock Taskmgr.exe window' }
    else { $uia.reason = 'stock Taskmgr.exe not present' }
  } else {
    Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
    Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
    $stockP = $stockProcs[0]
    $uia.process = "$($stockP.ProcessName) (pid $($stockP.Id))"
    $rootEl = [System.Windows.Automation.AutomationElement]::FromHandle($stockP.MainWindowHandle)
    if ($null -eq $rootEl) {
      $uia.reason = 'AutomationElement.FromHandle returned null'
    } else {
      $uia.window_title = [string]$rootEl.Current.Name
      $tabCond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::TabItem)
      $tabEls = $rootEl.FindAll([System.Windows.Automation.TreeScope]::Descendants, $tabCond)
      $foundTabs = New-Object System.Collections.ArrayList
      foreach ($te in $tabEls) {
        $tn = [string]$te.Current.Name
        if ($tn.Length -gt 0) { $foundTabs.Add($tn) | Out-Null }
      }
      $uia.tabs = @($foundTabs)
      $tabMatchCount = 0
      foreach ($expTab in $uia.expected_tabs) {
        foreach ($ft in $foundTabs) { if ($ft -ieq $expTab) { $tabMatchCount++; break } }
      }
      $uia.tab_matches = $tabMatchCount
      $uia.available = $true
    }
  }
} catch {
  $uia.reason = 'UIA unavailable: ' + $_.Exception.Message
}
if ($uia.available) {
  $uiaDesc = "stock $($uia.process) window='$($uia.window_title)' tabs=[$((@($uia.tabs)) -join ', ')] matched=$($uia.tab_matches)/$($uia.expected_tabs.Count)"
  Write-Host ""
  Write-Host ("  [UIA ] stock Taskmgr.exe readable: $uiaDesc")
  Add-Check 'stock_taskmgr_uia_tabs' 'uia' ($uia.tab_matches -ge 6) $uiaDesc
} else {
  Write-Host ""
  Write-Host ("  [UIA ] stock Taskmgr.exe inspection skipped: $($uia.reason)")
}

# ===========================================================================
# Part B — Tight Per-Region 1:1 Pixel-Diff Audit across ALL tabs
# ===========================================================================
Write-Host ""
Write-Host "--- Part B: Per-Region 1:1 Pixel Audit (1804x1352) ---"

Add-Type -AssemblyName System.Drawing
if (-not ('TmPixelAudit' -as [type])) {
  Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.IO;

public class TmRegionStat {
  public string tab;
  public string region;
  public int x, y, w, h;
  public double mae;
  public double within8;
  public long pixels;
  public int max_diff;
  public bool flagged;
  public string status;
}

public class TmSheetResult {
  public string path;
  public int width;
  public int height;
  public int strips;
  public int ref_missing;
  public int ours_missing;
}

public class TmPixelAudit {
  static Bitmap To24(Bitmap src, int w, int h) {
    Bitmap dst = new Bitmap(w, h, PixelFormat.Format24bppRgb);
    using (Graphics g = Graphics.FromImage(dst)) {
      g.CompositingMode = CompositingMode.SourceCopy;
      g.InterpolationMode = InterpolationMode.NearestNeighbor;
      g.PixelOffsetMode = PixelOffsetMode.Half;
      g.DrawImage(src, new Rectangle(0, 0, w, h), 0, 0, src.Width, src.Height, GraphicsUnit.Pixel);
    }
    return dst;
  }

  public static TmRegionStat CompareRegion(string tab, string region, Bitmap refBmp, Bitmap ourBmp, int x, int y, int w, int h, double threshold, bool skipFlag) {
    TmRegionStat st = new TmRegionStat();
    st.tab = tab; st.region = region; st.x = x; st.y = y; st.w = w; st.h = h;
    st.status = "ok"; st.flagged = false;
    if (refBmp == null || ourBmp == null) { st.status = "missing"; return st; }
    int rw = refBmp.Width; int rh = refBmp.Height;
    if (ourBmp.Width < rw) rw = ourBmp.Width;
    if (ourBmp.Height < rh) rh = ourBmp.Height;
    int x0 = x < 0 ? 0 : x;
    int y0 = y < 0 ? 0 : y;
    int x1 = x + w; if (x1 > rw) x1 = rw;
    int y1 = y + h; if (y1 > rh) y1 = rh;
    int cw = x1 - x0; int ch = y1 - y0;
    if (cw <= 0 || ch <= 0) { st.status = "out_of_bounds"; return st; }
    using (Bitmap ra = To24(refBmp, rw, rh))
    using (Bitmap ob = To24(ourBmp, rw, rh)) {
      BitmapData bdA = ra.LockBits(new Rectangle(x0, y0, cw, ch), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
      BitmapData bdB = ob.LockBits(new Rectangle(x0, y0, cw, ch), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
      try {
        int strideA = bdA.Stride; int strideB = bdB.Stride;
        byte[] bufA = new byte[strideA * ch];
        byte[] bufB = new byte[strideB * ch];
        System.Runtime.InteropServices.Marshal.Copy(bdA.Scan0, bufA, 0, bufA.Length);
        System.Runtime.InteropServices.Marshal.Copy(bdB.Scan0, bufB, 0, bufB.Length);
        double sum = 0.0; long within = 0; int maxd = 0;
        for (int yy = 0; yy < ch; yy++) {
          int oa = yy * strideA; int obb = yy * strideB;
          for (int xx = 0; xx < cw; xx++) {
            int i = xx * 3;
            int db = Math.Abs(bufA[oa + i] - bufB[obb + i]);
            int dg = Math.Abs(bufA[oa + i + 1] - bufB[obb + i + 1]);
            int dr = Math.Abs(bufA[oa + i + 2] - bufB[obb + i + 2]);
            sum += (dr + dg + db) / 3.0;
            if (dr <= 8 && dg <= 8 && db <= 8) within++;
            int m = dr; if (dg > m) m = dg; if (db > m) m = db;
            if (m > maxd) maxd = m;
          }
        }
        long px = (long)cw * (long)ch;
        st.pixels = px;
        st.mae = sum / (double)px;
        st.within8 = 100.0 * (double)within / (double)px;
        st.max_diff = maxd;
        if (!skipFlag && st.mae > threshold) st.flagged = true;
        return st;
      } finally {
        ra.UnlockBits(bdA);
        ob.UnlockBits(bdB);
      }
    }
  }

  public static TmRegionStat[] CompareTab(string tab, string refPath, string ourPath, bool perfMem, double threshold) {
    List<TmRegionStat> list = new List<TmRegionStat>();
    bool refOk = File.Exists(refPath);
    bool ourOk = File.Exists(ourPath);
    if (!refOk || !ourOk) {
      TmRegionStat miss = new TmRegionStat();
      miss.tab = tab; miss.region = "(images)";
      miss.status = !refOk ? "ref_missing" : "ours_missing";
      list.Add(miss);
      return list.ToArray();
    }
    try {
      using (Bitmap rb = new Bitmap(refPath))
      using (Bitmap ob = new Bitmap(ourPath)) {
        list.Add(CompareRegion(tab, "titlebar", rb, ob, 0, 0, 1804, 80, threshold, false));
        list.Add(CompareRegion(tab, "search_box", rb, ob, 570, 10, 616, 56, threshold, false));
        list.Add(CompareRegion(tab, "caption_btns", rb, ob, 1590, 0, 214, 52, threshold, false));
        list.Add(CompareRegion(tab, "nav_rail", rb, ob, 0, 80, 364, 1272, threshold, false));
        list.Add(CompareRegion(tab, "cmd_bar", rb, ob, 364, 80, 1440, 74, threshold, false));
        list.Add(CompareRegion(tab, "col_headers", rb, ob, 364, 154, 1440, 80, threshold, false));
        list.Add(CompareRegion(tab, "body", rb, ob, 364, 234, 1440, 1118, threshold, true));
        if (perfMem) {
          list.Add(CompareRegion(tab, "perf_sidebar", rb, ob, 364, 154, 340, 1100, threshold, false));
          list.Add(CompareRegion(tab, "graph_box", rb, ob, 720, 265, 1046, 645, threshold, false));
          list.Add(CompareRegion(tab, "comp_bar", rb, ob, 720, 972, 1046, 78, threshold, false));
          list.Add(CompareRegion(tab, "kpi_specs", rb, ob, 720, 1060, 1046, 260, threshold, false));
        }
      }
    } catch (Exception ex) {
      TmRegionStat err = new TmRegionStat();
      err.tab = tab; err.region = "(images)"; err.status = "load_error: " + ex.Message;
      list.Add(err);
    }
    return list.ToArray();
  }

  static Bitmap LoadCrop(string path, int x, int y, int w, int h) {
    if (!File.Exists(path)) return null;
    try {
      using (Bitmap src = new Bitmap(path)) {
        int x0 = x < 0 ? 0 : x; int y0 = y < 0 ? 0 : y;
        int cw = src.Width - x0; if (cw > w) cw = w;
        int ch = src.Height - y0; if (ch > h) ch = h;
        if (cw <= 0 || ch <= 0) return null;
        Bitmap crop = new Bitmap(cw, ch, PixelFormat.Format24bppRgb);
        using (Graphics g = Graphics.FromImage(crop)) {
          g.CompositingMode = CompositingMode.SourceCopy;
          g.InterpolationMode = InterpolationMode.NearestNeighbor;
          g.PixelOffsetMode = PixelOffsetMode.Half;
          g.DrawImage(src, new Rectangle(0, 0, cw, ch), new Rectangle(x0, y0, cw, ch), GraphicsUnit.Pixel);
        }
        return crop;
      }
    } catch { return null; }
  }

  public static TmSheetResult BuildDefaultSheet(string refDir, string ourDir, string outPath) {
    string[] labels = new string[] { "titlebar", "nav_rail_top", "cmd_bar", "proc_header", "perf_mem_kpi", "startup_header", "details_header", "services_header" };
    string[] tabs = new string[] { "0_processes", "0_processes", "0_processes", "0_processes", "1_perf_mem", "3_startup", "5_details", "6_services" };
    int[] xs = new int[] { 0, 0, 364, 364, 720, 364, 364, 364 };
    int[] ys = new int[] { 0, 80, 80, 154, 1060, 80, 80, 80 };
    int[] ws = new int[] { 1804, 364, 1440, 1440, 1046, 1440, 1440, 1440 };
    int[] hs = new int[] { 80, 340, 74, 80, 260, 154, 154, 154 };
    TmSheetResult res = new TmSheetResult();
    res.path = outPath;
    res.strips = labels.Length;
    res.ref_missing = 0; res.ours_missing = 0;
    int labelH = 24; int gap = 6; int padTop = 8;
    Bitmap[] refCrops = new Bitmap[labels.Length];
    Bitmap[] ourCrops = new Bitmap[labels.Length];
    int maxW = 900;
    int totalH = padTop;
    for (int i = 0; i < labels.Length; i++) {
      string rp = Path.Combine(refDir, tabs[i] + ".png");
      string op = Path.Combine(ourDir, "ours_" + tabs[i] + ".png");
      refCrops[i] = LoadCrop(rp, xs[i], ys[i], ws[i], hs[i]);
      ourCrops[i] = LoadCrop(op, xs[i], ys[i], ws[i], hs[i]);
      if (refCrops[i] == null) res.ref_missing++;
      if (ourCrops[i] == null) res.ours_missing++;
      int rw = refCrops[i] != null ? refCrops[i].Width : 360;
      int ow = ourCrops[i] != null ? ourCrops[i].Width : 360;
      int wid = rw + gap + ow;
      if (wid > maxW) maxW = wid;
      int ch = 60;
      if (refCrops[i] != null && refCrops[i].Height > ch) ch = refCrops[i].Height;
      if (ourCrops[i] != null && ourCrops[i].Height > ch) ch = ourCrops[i].Height;
      totalH += labelH + ch + gap;
    }
    totalH += padTop;
    using (Bitmap sheet = new Bitmap(maxW, totalH, PixelFormat.Format24bppRgb))
    using (Graphics g = Graphics.FromImage(sheet)) {
      g.Clear(Color.FromArgb(22, 22, 26));
      g.InterpolationMode = InterpolationMode.NearestNeighbor;
      g.PixelOffsetMode = PixelOffsetMode.Half;
      g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
      using (Font font = new Font("Segoe UI", 10f, FontStyle.Bold))
      using (Font small = new Font("Segoe UI", 8.5f, FontStyle.Regular))
      using (SolidBrush tb = new SolidBrush(Color.FromArgb(232, 234, 240)))
      using (SolidBrush rb = new SolidBrush(Color.FromArgb(130, 200, 255)))
      using (SolidBrush ob = new SolidBrush(Color.FromArgb(150, 240, 170))) {
        int cy = padTop;
        for (int i = 0; i < labels.Length; i++) {
          string cap = labels[i] + "   [" + tabs[i] + "  x=" + xs[i] + " y=" + ys[i] + " " + ws[i] + "x" + hs[i] + "]    1:1 REF  |  OURS";
          g.DrawString(cap, font, tb, 8f, (float)cy + 2f);
          cy += labelH;
          int rw = refCrops[i] != null ? refCrops[i].Width : 360;
          int ch = 60;
          if (refCrops[i] != null && refCrops[i].Height > ch) ch = refCrops[i].Height;
          if (ourCrops[i] != null && ourCrops[i].Height > ch) ch = ourCrops[i].Height;
          if (refCrops[i] != null) g.DrawImageUnscaled(refCrops[i], 0, cy);
          else g.DrawString("REF MISSING", small, rb, 8f, (float)cy + 10f);
          int ox = rw + gap;
          if (ourCrops[i] != null) g.DrawImageUnscaled(ourCrops[i], ox, cy);
          else g.DrawString("OURS MISSING", small, ob, (float)ox + 8f, (float)cy + 10f);
          cy += ch + gap;
        }
      }
      sheet.Save(outPath, ImageFormat.Png);
      res.width = maxW; res.height = totalH;
    }
    for (int i = 0; i < labels.Length; i++) {
      if (refCrops[i] != null) refCrops[i].Dispose();
      if (ourCrops[i] != null) ourCrops[i].Dispose();
    }
    return res;
  }
}
'@
}

$tabAudit = @(
  @{ tab = '0_processes';   perf = $false },
  @{ tab = '1_perf_mem';    perf = $true  },
  @{ tab = '1_perf_cpu';    perf = $false },
  @{ tab = '2_app_history'; perf = $false },
  @{ tab = '3_startup';     perf = $false },
  @{ tab = '4_users';       perf = $false },
  @{ tab = '5_details';     perf = $false },
  @{ tab = '6_services';    perf = $false },
  @{ tab = '7_settings';    perf = $false }
)
$regionThreshold = 8.0
$regionRows = New-Object System.Collections.ArrayList
$skippedTabs = New-Object System.Collections.ArrayList
$flaggedRegions = New-Object System.Collections.ArrayList
$pbTotal = 0
$pbPass = 0
$pbFail = 0
$tabsCompared = 0

Write-Host ("{0,-16} {1,-14} {2,-18} {3,8} {4,10} {5}" -f 'Tab', 'Region', 'Rect (x,y wxh)', 'MAE', 'Within8%', 'Status')
Write-Host ("-" * 82)
foreach ($ta in $tabAudit) {
  $tabName = [string]$ta.tab
  $refPath = Join-Path $RefDir ($tabName + '.png')
  $ourPath = Join-Path $OurDir ('ours_' + $tabName + '.png')
  $refExists = Test-Path -LiteralPath $refPath
  $ourExists = Test-Path -LiteralPath $ourPath
  if ((-not $refExists) -and (-not $ourExists)) {
    $skippedTabs.Add($tabName) | Out-Null
    continue
  }
  $tabsCompared++
  $stats = @([TmPixelAudit]::CompareTab($tabName, $refPath, $ourPath, [bool]$ta.perf, $regionThreshold))
  foreach ($st in $stats) {
    $statusLabel = [string]$st.status
    $isPass = $false
    if ($st.status -eq 'ok') {
      if ([string]$st.region -eq 'body') {
        $isPass = $true
        if ($st.flagged) { } # body is excluded from MAE flagging
        $statusLabel = 'ok (excl)'
      } else {
        $isPass = (-not [bool]$st.flagged)
        if ($st.flagged) {
          $statusLabel = 'FLAG'
          $flaggedRegions.Add("$tabName/$($st.region) MAE=$([Math]::Round($st.mae,2))") | Out-Null
        } else {
          $statusLabel = 'ok'
        }
      }
    }
    $pbTotal++
    if ($isPass) { $pbPass++ } else {
      $pbFail++
      Add-Discrepancy -Id ("pixel_" + $tabName + "_" + $st.region) -Group 'pixel' -Detail ("MAE=$([Math]::Round($st.mae,2)) within8=$([Math]::Round($st.within8,2))% status=$($st.status)")
    }
    $rectStr = ''
    if ($st.status -eq 'ok') { $rectStr = "$($st.x),$($st.y) $($st.w)x$($st.h)" }
    $maeStr = ''
    $w8Str = ''
    if ($st.status -eq 'ok') {
      $maeStr = "{0:F2}" -f $st.mae
      $w8Str = "{0:F1}%" -f $st.within8
    } else {
      $maeStr = 'n/a'
      $w8Str = 'n/a'
    }
    if ($isPass) {
      Write-Host ("{0,-16} {1,-14} {2,-18} {3,8} {4,10} {5}" -f $st.tab, $st.region, $rectStr, $maeStr, $w8Str, $statusLabel)
    } else {
      Write-Host ("{0,-16} {1,-14} {2,-18} {3,8} {4,10} {5}" -f $st.tab, $st.region, $rectStr, $maeStr, $w8Str, $statusLabel) -ForegroundColor Red
    }
    $regionRows.Add([PSCustomObject]@{
      tab = [string]$st.tab
      region = [string]$st.region
      x = [int]$st.x
      y = [int]$st.y
      w = [int]$st.w
      h = [int]$st.h
      mae = [Math]::Round([double]$st.mae, 3)
      within8 = [Math]::Round([double]$st.within8, 2)
      pixels = [long]$st.pixels
      max_diff = [int]$st.max_diff
      flagged = [bool]$st.flagged
      status = [string]$st.status
      passed = $isPass
    }) | Out-Null
  }
}
Write-Host ""
if ($flaggedRegions.Count -gt 0) {
  Write-Host ("FLAGGED regions (MAE > {0:F1}, excluding body): {1}" -f $regionThreshold, ($flaggedRegions -join '; ')) -ForegroundColor Red
} else {
  Write-Host ("FLAGGED regions (MAE > {0:F1}, excluding body): none" -f $regionThreshold)
}
if ($skippedTabs.Count -gt 0) {
  Write-Host ("Skipped tabs (no ref/ours PNG pair): {0}" -f ($skippedTabs -join ', '))
}

$sheetPath = Join-Path $OurDir 'region_crops_sheet.png'
$sheetObj = [ordered]@{ path = $sheetPath; width = 0; height = 0; strips = 0; ref_missing = 0; ours_missing = 0; error = '' }
try {
  $sheetRes = [TmPixelAudit]::BuildDefaultSheet($RefDir, $OurDir, $sheetPath)
  $sheetObj.width = [int]$sheetRes.width
  $sheetObj.height = [int]$sheetRes.height
  $sheetObj.strips = [int]$sheetRes.strips
  $sheetObj.ref_missing = [int]$sheetRes.ref_missing
  $sheetObj.ours_missing = [int]$sheetRes.ours_missing
  Write-Host ("Sheet: {0} ({1}x{2}, {3} strips, REF missing={4}, OURS missing={5})" -f $sheetPath, $sheetRes.width, $sheetRes.height, $sheetRes.strips, $sheetRes.ref_missing, $sheetRes.ours_missing)
} catch {
  $sheetObj.error = $_.Exception.Message
  Write-Host ("Sheet build failed: {0}" -f $_.Exception.Message) -ForegroundColor Red
}

Write-Host ""
Write-Host ("Exact discrepancies: {0}" -f $script:Discrepancies.Count)
foreach ($d in $script:Discrepancies) {
  Write-Host ("  - [{0}] {1}: {2}" -f $d.group, $d.id, $d.detail) -ForegroundColor Red
}

# ===========================================================================
# Report + totals
# ===========================================================================
$partAChecks = @($script:Checks)
$partAPass = @($partAChecks | Where-Object { $_.passed }).Count
$partAFail = $partAChecks.Count - $partAPass
$totalPass = $partAPass + $pbPass
$totalFail = $partAFail + $pbFail
$totalCount = $totalPass + $totalFail

$cpuInfo = @{}
if ($cpuList.Count -gt 0) {
  $cpuInfo = @{
    name = $gtCpuName
    sockets = $gtSockets
    cores = $gtCores
    logical = $gtLogical
    base_ghz = $gtBaseGhz
    hypervisor_present = $hvPresent
    virtualization_firmware_enabled = $vfEnabled
  }
}
$gtSummary = [ordered]@{
  live_process_count = $liveProcCount
  cpu = $cpuInfo
  installed_ram_gb = [Math]::Round($gtInstalledGB, 2)
  usable_ram_gb = [Math]::Round($usableGb, 2)
  memory_modules = $gtPopulated
  memory_slots_total = $gtSlotsTotal
  memory_speed_mts = $gtSpeed
  memory_form_factor_code = $ffCode
  memory_ddr_type = $gtDdrType
  uptime_sec_live = [Math]::Round($gtUptimeSec, 1)
  threads_live = $gtThreads
  handles_live = $gtHandles
  run_folder_startup_count = $gtStartupCount
  fw_post_time_ms = $fwRaw
  gpu_wmi_names = @($vcNames)
  net_live_ipv4 = @($gtIPv4)
  working_set_source = $wsSource
}

$report = [ordered]@{
  generated_at = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
  host = $env:COMPUTERNAME
  dump_exe = $DumpExe
  ref_dir = $RefDir
  our_dir = $OurDir
  dump_json = $dumpJsonPath
  part_a = [ordered]@{
    passed = $partAPass
    failed = $partAFail
    total = $partAChecks.Count
    checks = @($partAChecks)
    ground_truth = $gtSummary
    top_apps = @($topApps)
    top_bg = @($topBg)
  }
  uia = $uia
  part_b = [ordered]@{
    passed = $pbPass
    failed = $pbFail
    total = $pbTotal
    threshold_mae = $regionThreshold
    tabs_compared = $tabsCompared
    skipped_tabs = @($skippedTabs)
    flagged_regions = @($flaggedRegions)
    regions = @($regionRows)
    sheet = $sheetObj
  }
  discrepancies = @($script:Discrepancies)
  summary = [ordered]@{
    data_passed = $totalPass
    data_failed = $totalFail
    data_total = $totalCount
    part_a_passed = $partAPass
    part_a_failed = $partAFail
    part_a_total = $partAChecks.Count
    part_b_passed = $pbPass
    part_b_failed = $pbFail
    part_b_total = $pbTotal
  }
}

try {
  $jsonOut = $report | ConvertTo-Json -Depth 12
  [System.IO.File]::WriteAllText($OutJson, $jsonOut, $script:Utf8NoBom)
  Write-Host ("Report: {0}" -f $OutJson)
} catch {
  Write-Host ("Failed to write report JSON: {0}" -f $_.Exception.Message) -ForegroundColor Red
}

Write-Host ""
Write-Host ("Part A (live data checks):    {0} passed / {1} failed / {2} total" -f $partAPass, $partAFail, $partAChecks.Count)
Write-Host ("Part B (per-region pixel):   {0} passed / {1} failed / {2} total" -f $pbPass, $pbFail, $pbTotal)
Write-Host ("DATA_PASSED = {0}" -f $totalPass)
Write-Host ("DATA_FAILED = {0}" -f $totalFail)
Write-Host ("DATA_TOTAL  = {0}" -f $totalCount)
Write-Host ("DATA_PASSED / DATA_FAILED / DATA_TOTAL = {0} / {1} / {2}" -f $totalPass, $totalFail, $totalCount)
if ($totalFail -gt 0) { exit 1 } else { exit 0 }
