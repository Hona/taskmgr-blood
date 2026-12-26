param([string]$ExePath = "$PSScriptRoot\taskmgr.exe")
$bytes = [System.IO.File]::ReadAllBytes($ExePath)
$pe = [BitConverter]::ToInt32($bytes, 0x3C)
$magic = [BitConverter]::ToUInt16($bytes, $pe + 0x18)
if ([BitConverter]::ToUInt32($bytes, $pe) -ne 0x4550 -or $magic -notin 0x20B, 0x10B) { throw 'Invalid PE header' }
# PE32+ (0x20B) optional header starts at pe+0x18; Subsystem is at +0x44 (pe+0x5C)
$subOff = $pe + 0x5C
$cur = [BitConverter]::ToUInt16($bytes, $subOff)
if ($cur -eq 3) {
  $bytes[$subOff] = 2; $bytes[$subOff + 1] = 0
  [System.IO.File]::WriteAllBytes($ExePath, $bytes)
  Write-Output "Patched PE Subsystem CUI(3) -> GUI(2) at 0x$($subOff.ToString('X'))"
} elseif ($cur -ne 2) {
  throw "Unexpected PE subsystem: $cur"
} else {
  Write-Output "PE Subsystem already $cur (magic=0x$($magic.ToString('X')))"
}