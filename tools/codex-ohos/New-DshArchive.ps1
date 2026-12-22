# SPDX-License-Identifier: Apache-2.0
param([Parameter(Mandatory)][string]$Prepared)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root=(Resolve-Path "$Prepared\mobile").Path
$zip=[IO.Compression.ZipFile]::Open("$Prepared\swai-dsh.zip",[IO.Compression.ZipArchiveMode]::Create)
$patched=0
try {
  foreach($path in [IO.Directory]::EnumerateFiles($root,'*',[IO.SearchOption]::AllDirectories)) {
    $name=$path.Substring($root.Length+1).Replace('\','/')
    if ($name -eq 'node_modules/@deepseek-ai/dsh-web-app/lib/index.js') {
      # DSH opens its own local page directly in the embedded browser.
      $s=[IO.File]::ReadAllText($path)
      $i=$s.IndexOf('async function openBrowser(url, signal) {')
      $j=$s.IndexOf('/** Test hooks for the built dist',$i)
      if ($i -lt 0 -or $j -le $i) { throw 'Unexpected DSH browser adapter version' }
      $s=$s.Substring(0,$i)+@'
async function openBrowser(url, signal) {
  signal?.throwIfAborted();
  const { writeSync } = await import('node:fs');
  const fd = Number(process.env.SWAI_BROWSER_FD);
  if (!Number.isInteger(fd) || fd < 3 || !/^http:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\//.test(url)) {
    throw new Error('Local browser unavailable');
  }
  const entry = Buffer.from(url);
  if (entry.length > 2048 || writeSync(fd, entry) !== entry.length) throw new Error('Browser handoff failed');
  entry.fill(0);
}

'@+$s.Substring($j)
    } elseif ($name -eq 'node_modules/@deepseek-ai/dsh-web-app/cordis.patch.yml') {
      $s=[IO.File]::ReadAllText($path)
      if (!$s.Contains('printUrl: true')) { throw 'Unexpected DSH web config' }
      $s=$s.Replace('printUrl: true','printUrl: false')
    } else {
      [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$path,$name,[IO.Compression.CompressionLevel]::Fastest)
      continue
    }
    $writer=[IO.StreamWriter]::new($zip.CreateEntry($name).Open(),[Text.UTF8Encoding]::new($false))
    try { $writer.Write($s) } finally { $writer.Dispose() }
    $patched++
  }
} finally { $zip.Dispose() }
if ($patched -ne 2) { throw 'Missing DSH browser resources' }
Get-FileHash "$Prepared\swai-dsh.zip"
