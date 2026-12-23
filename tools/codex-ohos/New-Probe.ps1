# SPDX-License-Identifier: Apache-2.0
# Assemble a fresh local project outside the checkout so signing stays local.
param(
  [Parameter(Mandatory)][string]$CodexRoot,
  [Parameter(Mandatory)][string]$Binary,
  [Parameter(Mandatory)][string]$NativeSdk,
  [Parameter(Mandatory)][string]$DshPrepared,
  [string]$WasiSh = $env:WASI_SH_DIR,
  [Parameter(Mandatory)][string]$Destination
)
$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Destination) { throw 'Choose a new destination. Existing projects are preserved.' }
if (!$WasiSh) { throw 'Set WASI_SH_DIR to the verified wasi-sh 0.11.0 package, see ash/README.md' }
$repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$dest = [IO.Path]::GetFullPath($Destination)
if ($dest.StartsWith("$repo\", [StringComparison]::OrdinalIgnoreCase)) { throw 'Use a destination outside this checkout.' }
$strip = (Get-Item -LiteralPath "$NativeSdk\llvm\bin\llvm-strip.exe").FullName
$binaryPath = (Get-Item -LiteralPath $Binary).FullName
$headers = & "$NativeSdk\llvm\bin\llvm-readelf.exe" -hld $binaryPath
if ($LASTEXITCODE -or !($headers -match 'AArch64') -or ($headers -match 'FLAGS_1.*PIE') -or
    !($headers -match 'SONAME.*libcodex_ohos\.so')) { throw 'Expected the OHOS arm64 Codex shared library.' }
$symbols = & "$NativeSdk\llvm\bin\llvm-nm.exe" -D --defined-only $binaryPath
if ($LASTEXITCODE -or !($symbols -match ' T swai_codex_run$')) { throw 'Codex entry point missing.' }
$node = Join-Path $DshPrepared 'libnode.so'
$archive = Join-Path $DshPrepared 'swai-dsh.zip'
$expected = (Get-Content "$repo\deps.json" -Raw | ConvertFrom-Json).binaries[0].sha256
if ((Get-FileHash $node).Hash -ne $expected -or !(Test-Path -LiteralPath $archive)) {
  throw 'Prepare and verify DSH dependencies first'
}
Copy-Item -LiteralPath "$PSScriptRoot\probe" -Destination $dest -Recurse
foreach ($file in 'AppScope\resources\base\media\background.png',
                    'AppScope\resources\base\media\foreground.png',
                    'AppScope\resources\base\media\layered_image.json',
                    'entry\src\main\resources\base\media\startIcon.png') {
  [IO.Directory]::CreateDirectory((Split-Path "$dest\$file")) | Out-Null
  [IO.File]::Copy("$repo\$file", "$dest\$file", $false)
}
$raw = "$dest\entry\src\main\resources\rawfile"
[IO.Directory]::CreateDirectory($raw) | Out-Null
& node "$PSScriptRoot\ash\bundle.mjs" $WasiSh "$raw\ash.html"
if ($LASTEXITCODE) { throw 'Cannot build the offline shell' }
foreach ($file in 'LICENSE','NOTICE') {
  [IO.File]::Copy("$CodexRoot\$file", "$raw\codex-$file.txt", $false)
}
[IO.File]::Copy("$repo\LICENSE", "$raw\swai-LICENSE.txt", $false)
$libs = "$dest\entry\libs\arm64-v8a"
[IO.Directory]::CreateDirectory($libs) | Out-Null
& $strip --strip-all -o "$libs\libcodex_ohos.so" $binaryPath
if ($LASTEXITCODE) { throw 'Unable to prepare the embedded binary.' }
Get-FileHash -LiteralPath "$libs\libcodex_ohos.so"
foreach ($name in 'dsh_host.h','dsh_state.h','dsh_host.cpp') {
  [IO.File]::Copy("$repo\entry\src\main\cpp\$name", "$dest\entry\src\main\cpp\$name", $false)
}
[IO.File]::Copy($node, "$libs\libnode.so", $false)
[IO.File]::Copy($archive, "$raw\dsh-runtime.zip", $false)
& "$PSScriptRoot\Copy-UiHost.ps1" -Destination $dest
