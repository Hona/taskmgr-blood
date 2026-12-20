param(
  [switch]$Dev,
  [switch]$PatchGui,
  [ValidateSet('off', 'thin', 'full')][string]$Lto = 'thin',
  [ValidateRange(0, 3)][int]$Opt = 2,
  [string]$Headless = "",
  [int]$Frames = 4
)
$ErrorActionPreference = 'Stop'
$src = "C:\Users\Lukem\code\taskmgr-blood"
$mesh = "C:\Users\Lukem\AppData\Local\Programs\mesh\mesh.exe"
& $mesh cp "$src\workspace.blood" "blade:C:\blood-work\taskmgr-blood\workspace.blood"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& $mesh exec blade -c "New-Item -ItemType Directory -Force -Path C:\blood-work\taskmgr-blood\apps | Out-Null"
& $mesh cp -r "$src\apps" "blade:C:\blood-work\taskmgr-blood\apps"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$buildArgs = if ($Dev) { "--dev" } else { "--release --opt=$Opt --lto=$Lto" }
$hl = ""
if ($Headless -ne "") {
  $hl = @"
& C:\blood-work\taskmgr-blood\taskmgr.exe --headless-render '$Headless' --frames $Frames 2>&1
Write-Output "HEADLESS_EXIT=`$LASTEXITCODE"
if (Test-Path '$Headless') { Get-Item '$Headless' | Select-Object Name, Length }
"@
}
$guiBlock = ""
if ($PatchGui) {
  $guiBlock = @'
if (Test-Path C:\blood-work\taskmgr-blood\taskmgr.exe) {
  Copy-Item -Force C:\blood-work\taskmgr-blood\taskmgr.exe C:\blood-work\taskmgr-blood\taskmgr-gui.exe
  $g = [System.IO.File]::ReadAllBytes('C:\blood-work\taskmgr-blood\taskmgr-gui.exe')
  $pe = [BitConverter]::ToInt32($g, 0x3C)
  $sig = [BitConverter]::ToUInt32($g, $pe)
  if ($sig -ne 0x00004550) { Write-Output ("PATCH_GUI_FAIL not a PE file at 0x{0:X}" -f $pe); exit 2 }
  $magic = [BitConverter]::ToUInt16($g, $pe + 0x18)
  if ($magic -ne 0x20B -and $magic -ne 0x10B) { Write-Output ("PATCH_GUI_FAIL unknown PE magic 0x{0:X}" -f $magic); exit 2 }
  $subOff = $pe + 0x5C
  $cur = [BitConverter]::ToUInt16($g, $subOff)
  if ($cur -eq 3) {
    $g[$subOff] = 2
    $g[$subOff + 1] = 0
    [System.IO.File]::WriteAllBytes('C:\blood-work\taskmgr-blood\taskmgr-gui.exe', $g)
    Write-Output ("PATCH_GUI taskmgr-gui.exe Subsystem CUI(3)->GUI(2) at 0x{0:X}" -f $subOff)
  } elseif ($cur -eq 2) {
    Write-Output "PATCH_GUI taskmgr-gui.exe Subsystem already GUI(2)"
  } else {
    Write-Output ("PATCH_GUI_FAIL unexpected PE Subsystem {0}" -f $cur)
    exit 2
  }
  $gfi = Get-Item C:\blood-work\taskmgr-blood\taskmgr-gui.exe
  $gn = $gfi.Length
  Write-Output ("SIZE taskmgr-gui.exe bytes={0} KiB={1:F2} MiB={2:F4}" -f $gn, ($gn / 1KB), ($gn / 1MB))
}
'@
}
$remote = @"
`$ErrorActionPreference = 'Continue'
Set-Location C:\blood-work\taskmgr-blood
# Guard against mesh cp -r nesting apps/apps
if (Test-Path C:\blood-work\taskmgr-blood\apps\apps) {
  Copy-Item -Recurse -Force C:\blood-work\taskmgr-blood\apps\apps\* C:\blood-work\taskmgr-blood\apps\
  Remove-Item -Recurse -Force C:\blood-work\taskmgr-blood\apps\apps
}
`$env:BLOOD_STD_STORE = 'C:\blood-work\v0012\bin\share\blood\std-store'
`$sw = [System.Diagnostics.Stopwatch]::StartNew()
& C:\blood-work\v0012\bin\bin\blood.exe --no-color build taskmgr.main $buildArgs -o C:\blood-work\taskmgr-blood\taskmgr.exe 2>&1
`$ec = `$LASTEXITCODE
`$sw.Stop()
Write-Output "BUILD_EXIT=`$ec ms=`$([math]::Round(`$sw.Elapsed.TotalMilliseconds,0))"
if (`$ec -ne 0) { exit `$ec }
`$fi = Get-Item C:\blood-work\taskmgr-blood\taskmgr.exe
`$n = `$fi.Length
Write-Output ("SIZE taskmgr.exe bytes={0} KiB={1:F2} MiB={2:F4}" -f `$n, (`$n / 1KB), (`$n / 1MB))
`$fi | Select-Object Name, Length
$guiBlock
$hl
"@
$remote | & $mesh exec --timeout 180 --no-stall blade -s
exit $LASTEXITCODE
