// SPDX-License-Identifier: Apache-2.0
// Node 24+, SWAI_DSH_RUNTIME points to the unpacked DSH mobile runtime.
// Use actual DSH schemas, simulated datagrams and the actual mobile validation code.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes, createRequire } from 'node:module'
import { pathToFileURL } from 'node:url'
import { resolve } from 'node:path'
const runtime = process.env.SWAI_DSH_RUNTIME
if (!runtime) throw new Error('Specify SWAI_DSH_RUNTIME')
const fromRuntime = createRequire(resolve(runtime, 'package.json'))
const api = await import(pathToFileURL(fromRuntime.resolve('@deepseek-ai/dsh-tools')).href)
const read = path => readFileSync(new URL('probe/entry/src/main/' + path,import.meta.url),'utf8').replaceAll('\r','')
const ets = name => read('ets/pages/'+name+'.ets')
const bridgeCode = ets('DshBridge').replace(/^import .*$/gm,'')
const fileCode = ets('LocalTools')
const logic = [ets('ToolLoop'), fileCode.slice(fileCode.indexOf('function two'),fileCode.indexOf('export async function calendarTask')),bridgeCode].join('\n')
const packets = [], replies = []
const host = {replyTool: v=>{replies.push(v);return true},nextTool:()=>packets.shift()}
let tick
const Bridge = Function('dshHost','setInterval','clearInterval',
  stripTypeScriptTypes(logic.replace(/^export /gm,''))+'\nreturn DshBridge')(host,fn=>{tick=fn;return 1},()=>{})
const bridge = new Bridge()
const got = [], canceled = []
bridge.start(r=>{
  got.push(r)
  if (r.tool==='terminal' && r.args.includes('hold')) return
  if (r.tool==='terminal' && r.args.includes('block')) return bridge.reply(r.id,true,'password: REDACTED','',0)
  bridge.reply(r.id,true,'abc\n','',0)
},id=>canceled.push(id))
const plugin = read('resources/rawfile/swai-dsh-tools.mjs')
  .replace(/^import .*$/gm,'').replace(/^export /gm,'')
  .replace('Number(process.env.SWAI_DSH_TOOL_FD)','9')
const apply = Function('readSync','writeSync','randomUUID','defineTool',plugin+'\nreturn apply')(
  (fd,buf)=>{tick();return replies.length ? buf.write(replies.shift()) : 0},
  (fd,bytes)=>{packets.push(bytes.toString());return bytes.length},
  ()=>crypto.randomUUID(),api.defineTool)
const tools = new Map()
let hook
apply({
  tools:{register:t=>tools.set(t.name,t)},
  on:(event,fn)=>{assert.equal(event,'tools/execute');hook=fn},
  systemPrompt:{section:s=>assert.ok(s.text().includes('terminal'))}
})
assert.deepEqual([...tools.keys()],['terminal','files','calendar','ui'])
const call=async(name,args,signal)=>JSON.parse((await tools.get(name).execute(args,{signal})).text)
assert.equal((await call('terminal',{script:'pwd'})).stdout,'abc\n')
assert.equal((await call('files',{action:'list',path:'.'})).exit_code,0)
assert.equal((await call('calendar',{action:'query',start:'2026-12-12 12:34',end:'2026-12-12 13:34'})).exit_code,0)
assert.equal((await call('ui',{bundle_name:'com.example.app',action:'click_text',text:'9'})).exit_code,0)
assert.equal((await call('files',{action:'delete',path:'*.txt'})).exit_code,126)
assert.equal((await call('terminal',{script:'block'})).exit_code,126)
assert.equal((await call('ui',{bundle_name:'com.gzy1298.swaicodexprobe',action:'tree'})).exit_code,126)
assert.equal((await hook({name:'bash',arguments:{command:'echo abc'}})).value.stdout.text,'abc\n')
assert.equal((await hook({name:'read',arguments:{file_path:'a.txt'}})).value.lines[0].text,'abc')
await assert.rejects(hook({name:'edit',arguments:{}}))
const count=got.length
const old={...got[0],created:Date.now()-10000}
packets.push(JSON.stringify(old))
tick()
assert.equal(got.length,count)
assert.equal(JSON.parse(replies.shift()).exit_code,126)
const stop=new AbortController()
const task=call('terminal',{script:'hold'},stop.signal)
stop.abort()
await assert.rejects(task)
tick()
assert.equal(canceled.length,1)
bridge.stop()
console.log('PASS DSH definitions, four tool schemas, bash/read routing, restricted requests, stale messages, stop')
