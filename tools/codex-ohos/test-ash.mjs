// SPDX-License-Identifier: Apache-2.0
// e.g. WASI_SH_DIR=.../package node tools/codex-ohos/test-ash.mjs
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createHash } from 'node:crypto'
import { once } from 'node:events'
import { Worker } from 'node:worker_threads'
import { workerSource } from './ash/bundle.mjs'

const dir = process.env.WASI_SH_DIR
assert.ok(dir, 'Set WASI_SH_DIR to the verified wasi-sh 0.11.0 package')
const wasm = new Uint8Array(readFileSync(dir + '/dist/busybox.wasm'))
assert.equal(createHash('sha256').update(wasm).digest('hex'),
  '195b770af8fad458de09144abd3cc3e688a9a83907ca90f7938a253253dfb9b3')
const source = workerSource(dir)
const init = Function('self',source)
const files = [
  {path:'in/data.txt',content:'2\n5\n1\n',dir:false},
  {path:'in',content:'',dir:true},
  {path:'note',content:'你好\n',dir:false}
]

function run(script, snapshot=files, binary=wasm) {
  const messages = []
  const worker = {postMessage:msg=>messages.push(msg)}
  init(worker)
  worker.onmessage({data:{script,files:snapshot,wasm:binary}})
  const {code} = messages.pop()
  assert.ok(Number.isInteger(code),script)
  const out = messages.map(m=>m.out || '').join('')
  const err = messages.map(m=>m.err || '').join('')
  for (const text of [out,err]) assert.ok(Buffer.byteLength(text)<=8192)
  return {code,out,err,count:messages.length}
}

const failed = run('cat in/missing')
assert.equal(failed.code,1)
assert.match(failed.err,/No such file/i)
const fixed = run('sum() { awk \'{s+=$1} END {print s}\'; }\n' +
  'for i in $(cat in/data.txt); do echo $((i*2)); done > scratch\n' +
  'sort -n scratch | sum; cat note; echo checked >&2; pwd')
assert.equal(fixed.code,0)
assert.equal(fixed.out,'16\n你好\n/workspace\n')
assert.equal(fixed.err,'checked\n')
assert.notEqual(run('cat scratch').code,0)
assert.equal(run('echo ok >/dev/null; cat </dev/null; exit 7').code,7)
assert.equal(run('x=0\n'+'x=$((x+1))\n'.repeat(24)+'echo "$x"').out,'24\n')
assert.equal(run('unknown_cmd').code,127)
assert.doesNotMatch(run('env').out,/WASI_SH_DIR|USERPROFILE|APPDATA|NODE_OPTIONS/)
assert.notEqual(run('wget http://127.0.0.1:38081/').code,0)

for (const attack of [
  'ls /','cd ..','p=../private; cat "$p"','cat /workspace/in/../../private',
  'cat /data/storage/el2/base/files/private','cat /proc/self/environ','cat /dev/host',
  'echo data >/dev/hostreq','printf no >../new','echo X >note','echo X >>in/data.txt',
  'echo x >scratch; echo y >scratch','touch note','mkdir work; mv note work/moved','cp note in/data.txt',
  'rm note','rm note in/data.txt','rm in/*','touch fresh; rm fresh',
  'cat /private 2>/dev/null || echo ignored'
]) {
  const refused = run(attack)
  assert.equal(refused.code,126,attack + JSON.stringify(refused))
  assert.match(refused.err,/files/)
  assert.equal(refused.out,'')
}
assert.notEqual(run('ln -s note shadow').code,0)
assert.equal(run('ls',[{path:'../x',content:'',dir:false}]).code,126)
assert.equal(run('cat note').out,'你好\n')
const long = run('seq 10000; seq 10000 >&2')
assert.equal(long.code,0)
assert.match(long.out,/输出已截断/)
assert.match(long.err,/输出已截断/)
assert.ok(long.count < 128)
const invalidUtf8 = run("awk 'BEGIN {for(i=0;i<8100;i++)printf \"%c\",255}'")
assert.match(invalidUtf8.out,/输出已截断/)
assert.equal(run("awk 'BEGIN {for(i=0;i<8192;i++)printf \"x\"}'").out.length,8192)
assert.equal(run('seq 300000 > large').code,125)
assert.equal(run('seq 450000 | wc -l').code,125)
assert.equal(run('echo test',files,wasm.slice(0,50)).code,125)

// Verify genuine streaming before command completion and out-of-band termination.
// The only Node-specific code is the test harness outside the production worker.
const worker = new Worker(
  'const { parentPort }=require("node:worker_threads");' +
  'const self={postMessage:m=>parentPort.postMessage(m)};\n' + source +
  '\nparentPort.on("message",data=>self.onmessage({data}));',{eval:true})
try {
  const event = once(worker,'message',{signal:AbortSignal.timeout(5000)})
  worker.postMessage({script:'echo started; while :; do :; done',files,wasm})
  assert.deepEqual(await event,[{out:'started\n'}])
} finally {
  await worker.terminate()
}
console.log('PASS actual BusyBox ash: failure + corrected script, loops, redirects, streams, cancellation, snapshot isolation, WASI refusals, truncation and memory limits')
