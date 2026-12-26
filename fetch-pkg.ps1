# Fills pkg/ with Blood's abi and ui packages, then lays this repo's software renderer (pkg_ui_sw/) over them.
$ErrorActionPreference = 'Stop'
$commit = '2d107f137191b2c89b36998034017627a48fbf34'  # anomalyco/blood v0.0.19
$src = Join-Path $PSScriptRoot '.blood-src'
function Invoke-Git { git -C $src -c core.autocrlf=false -c core.symlinks=false @args; if ($LASTEXITCODE -ne 0) { throw "git $args failed" } }
if (-not (Test-Path (Join-Path $src 'LICENSE'))) {
    New-Item -ItemType Directory -Force $src | Out-Null
    Invoke-Git init -q
    Invoke-Git sparse-checkout set pkg/abi pkg/ui
    Invoke-Git fetch -q --depth 1 --filter=blob:none https://github.com/anomalyco/blood.git $commit
    Invoke-Git checkout -q -f FETCH_HEAD
}
Invoke-Git checkout -q -f -- pkg
Invoke-Git apply (Join-Path $PSScriptRoot 'pkg_ui_sw/blood.patch')

$pkg = Join-Path $PSScriptRoot 'pkg'
New-Item -ItemType Directory -Force $pkg | Out-Null
Copy-Item -Recurse -Force (Join-Path $src 'pkg/*') $pkg
Copy-Item -Force (Join-Path $src 'LICENSE') $pkg
$overlay = Join-Path $PSScriptRoot 'pkg_ui_sw'
Copy-Item -Force (Join-Path $overlay '*.blood') (Join-Path $pkg 'ui')
Copy-Item -Force (Join-Path $overlay '*.c'), (Join-Path $overlay '*.h') (Join-Path $pkg 'ui/win')
