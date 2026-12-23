// SPDX-License-Identifier: Apache-2.0
// No module loader, imports, fetch, remote pages or native JS bridge in the guest.
import { readFileSync, writeFileSync } from 'node:fs'
import { createHash } from 'node:crypto'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
const source = name => readFileSync(new URL(name,import.meta.url),'utf8')
// Reject tampered workspace dependencies before embedding any JS in the signed app.
const expected = new Map([
  ['src/fs.mjs','a21b32e0b45efe62702a55af335560c8f9837608bcab4c3e53d34d3502ed12e3'],
  ['src/shim.mjs','f5ee95cf71a99c9df43431e384e99458b092d78b91f9871d74f46af28255c20d'],
  ['dist/busybox.wasm','195b770af8fad458de09144abd3cc3e688a9a83907ca90f7938a253253dfb9b3'],
  ['LICENSE','c95f4e49ce231afb27e8c7d93066d312ff6c045ca983afd2de806c373e78f0f0'],
  ['build/COPYING','bbfc9843646d483c334664f651c208b9839626891d8f17604db2146962f43548']
])
function pinned(dir,path) {
  const bytes = readFileSync(resolve(dir,path))
  if (createHash('sha256').update(bytes).digest('hex')!==expected.get(path)) throw Error('Unexpected wasi-sh 0.11.0 file: '+path)
  return bytes
}

export function workerSource(dir) {
  const names = 'memoryFs, normalize, isDir, isChar, S_IFDIR, S_IFREG, S_IFCHR, DEFAULT_DIR_MODE, DEFAULT_FILE_MODE'
  const read = name => pinned(dir,'src/'+name+'.mjs').toString('utf8').replace(/^export /gm,'')
  return "'use strict';\nconst {"+names+"}=(()=>{\n"+read('fs')+"\nreturn {"+names+"};})();\n"+
    read('shim').replace(/^import .*from '.\/fs.mjs';\r?$/m,'')+'\n'+source('worker.js')
}

if (process.argv[1] && resolve(process.argv[1])===fileURLToPath(import.meta.url)) {
  const [, ,dir,destination] = process.argv
  const payload = Buffer.from(workerSource(dir)).toString('base64')
  const binary = pinned(dir,'dist/busybox.wasm').toString('base64')
  const license = pinned(dir,'LICENSE').toString('utf8')+'\n'+pinned(dir,'build/COPYING').toString('utf8')
  const html = '<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src \'none\'; script-src \'unsafe-inline\' \'wasm-unsafe-eval\' blob:; worker-src blob:; connect-src \'none\'"><script type="text/plain" id="licenses">\n'+license+'\n</script><script>\n'+
    'const payload="'+payload+'",binary="'+binary+'";\n'+source('host.js')+'\n</script>'
  writeFileSync(destination,html)
}
