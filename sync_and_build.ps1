param(
  [string]$BloodSource = "$PSScriptRoot\build\upstream",
  [switch]$PrepareOnly,
  [switch]$Verify,
  [switch]$Dev,
  [switch]$PatchGui,
  [ValidateSet('off', 'thin', 'full')][string]$Lto = 'thin',
  [ValidateRange(0, 3)][int]$Opt = 2,
  [string]$Headless = '',
  [ValidateRange(1, 10000)][int]$Frames = 4
)
$ErrorActionPreference = 'Stop'
$revision = 'f3fc22cb0beab5bef698feaf274a7d472deb61af' # anomalyco/blood v0.0.23
$version = & blood --version
if ($LASTEXITCODE -ne 0 -or $version -notmatch '^blood 0\.0\.23( |$)') {
  throw "Expected Blood 0.0.23, got: $version"
}

if ($PrepareOnly -and ($Verify -or $PatchGui -or $Headless)) {
  throw '-PrepareOnly cannot be combined with -Verify, -PatchGui or -Headless.'
}
$oldCC = $env:BLOOD_CC
Push-Location -LiteralPath $PSScriptRoot
try {
  # Export committed sources only. Never overlay an existing hand-managed pkg/.
  $marker = 'pkg\.taskmgr-source'
  if (!(Test-Path -LiteralPath 'pkg')) {
    if (!(Test-Path -LiteralPath $BloodSource -PathType Container)) {
      throw 'Pass -BloodSource pointing to a local anomalyco/blood v0.0.23 checkout (see README).'
    }
    $stage = Join-Path $PSScriptRoot ('build\stage-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    try {
      $archive = Join-Path $stage 'source.tar'
      & git -C $BloodSource archive --format=tar -o $archive $revision pkg/abi pkg/ui
      if ($LASTEXITCODE -ne 0) { throw 'Could not export Blood v0.0.23 from the supplied checkout.' }
      & tar.exe -xf $archive -C $stage
      if ($LASTEXITCODE -ne 0) { throw 'Could not extract Blood sources.' }
      Set-Content -LiteralPath (Join-Path $stage $marker) -Encoding Ascii -Value $revision
      Move-Item -LiteralPath (Join-Path $stage 'pkg') -Destination 'pkg'
    } finally {
      Remove-Item -Recurse -Force -LiteralPath $stage
    }
  }
  if (!(Test-Path -LiteralPath $marker) -or (Get-Content -LiteralPath $marker -Raw).Trim() -ne $revision) {
    throw 'Existing pkg/ is not a managed Blood 0.0.23 export. Move it aside before preparing this workspace.'
  }
  Copy-Item -LiteralPath 'pkg_ui_sw\package.blood' -Destination 'pkg\ui\package.blood' -Force
  Copy-Item -Path 'pkg_ui_sw\*.c','pkg_ui_sw\*.h' -Destination 'pkg\ui\win' -Force
  if ($PrepareOnly) { return }

  if (!$env:BLOOD_CC -and (Test-Path -LiteralPath "$env:ProgramFiles\LLVM\bin\clang.exe")) {
    $env:BLOOD_CC = "$env:ProgramFiles\LLVM\bin\clang.exe"
  }
  if ($Verify) {
    & blood --no-color check taskmgr.main
    if ($LASTEXITCODE -ne 0) { throw 'Blood check failed' }
    & blood --no-color lint apps/taskmgr
    if ($LASTEXITCODE -ne 0) { throw 'Blood lint failed' }
    & blood --no-color test apps/taskmgr/model_tests.blood
    if ($LASTEXITCODE -ne 0) { throw 'Blood model tests failed' }
    & .\tests\native.ps1
  }
  $flags = if ($Dev) { @('--dev') } else { @('--release', "--opt=$Opt", "--lto=$Lto") }
  & blood --no-color build taskmgr.main @flags -o taskmgr.exe
  if ($LASTEXITCODE -ne 0) { throw "Blood build failed ($LASTEXITCODE)" }
  if ($PatchGui) {
    Copy-Item -LiteralPath 'taskmgr.exe' -Destination 'taskmgr-gui.exe' -Force
    & .\patch_subsystem.ps1 -ExePath (Join-Path $PSScriptRoot 'taskmgr-gui.exe')
  }
  if ($Headless) {
    & .\taskmgr.exe --headless-render $Headless --frames $Frames
    if ($LASTEXITCODE -ne 0) { throw "Headless render failed ($LASTEXITCODE)" }
  }
} finally {
  $env:BLOOD_CC = $oldCC
  Pop-Location
}
