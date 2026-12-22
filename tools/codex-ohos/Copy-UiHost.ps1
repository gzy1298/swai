# SPDX-License-Identifier: Apache-2.0
param([Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference='Stop'
$src=(Resolve-Path "$PSScriptRoot\..\..\entry\src\main\cpp").Path
$dst=Join-Path $Destination 'entry\src\main\cpp\swai-hdc'
if (Test-Path -LiteralPath $dst) { throw 'UI sources already staged. Use a fresh destination.' }
[IO.Directory]::CreateDirectory("$dst\vendor") | Out-Null
foreach ($file in 'CMakeLists.txt','device_session.cpp','device_session.h','discovery.cpp','discovery.h','dsh_state.h','crypto','compat','vendor\hdc') {
  Copy-Item -LiteralPath "$src\$file" -Destination "$dst\$file" -Recurse
}
[IO.File]::Copy((Join-Path $src '..\ets\agent\tools\UiLayoutParser.ets'), (Join-Path $Destination 'entry\src\main\ets\pages\UiLayoutParser.ets'), $false)
