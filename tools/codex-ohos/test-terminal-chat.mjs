// SPDX-License-Identifier: Apache-2.0
// Run in Node 24+. Exercise the production page methods with local fake system interfaces.
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
const read = name => readFileSync(new URL('probe/entry/src/main/ets/pages/'+name+'.ets',import.meta.url),'utf8')
const page = read('Index')
const section = (first,last) => {
  const a=page.indexOf('  private '+first+'(')
  const b=page.indexOf('  '+last,a)
  assert.ok(a>=0 && b>a)
  return page.slice(a,b)
}
const planner = stripTypeScriptTypes(read('CommandPlan').replace(/^export /gm,''))
const plan = Function(planner+';return commandPlan')()
for (const bad of ['',null,'\0','a'.repeat(8193)]) assert.ok(plan(bad).error)
const long = 'pwd\n'.repeat(24)+'for f in *; do echo "$f"; done'
assert.equal(plan(long).script,long)
const loop = stripTypeScriptTypes(read('ToolLoop').replace(/^export /gm,''))
const Loop=Function(loop+';return ToolLoop')()
const methods = section('async dispatchStep','private async manageFolder') +
  section('handleDsh','private async launch') + section('approveTool','aboutToAppear') + section('releaseTransfer','private async checkNetwork') +
  section('readReport','aboutToDisappear')
const Page = Function('probe','fs','UiTransfer','certificateManager','setInterval','clearInterval','validateTool','setTimeout','clearTimeout',
  stripTypeScriptTypes(read('Usage').replace(/^export /gm,''))+'\n'+loop+'\n'+planner+'\n'+stripTypeScriptTypes('class Chat {\n'+methods+'\n}')+';return Chat')
const flush = () => new Promise(r=>setImmediate(r))
function start(reply, external=false, translate=false, followup) {
  const t={calls:[],events:[],starts:0,releases:0,reads:0}
  const probe={
    report:()=>translate?'\n\nChecking files now':'',
    start:(dir,kind,ca,text)=>{ if(kind===9){t.translated=text;reply='Codex 回复\n正在检查文件'}if(kind===8){t.sent=JSON.parse(text);reply=followup ? followup(t.sent) : 'Codex 回复\n完成'}return ''}, poll:()=>reply, stop:()=>{},
    auditFiles(dir,event,id) {t.events.push([event,id]);return ''}
  }
  class Lease {
    async start(){t.starts++;return ''}
    release(){t.releases++}
  }
  const Test=Page(probe,{access:async()=>true},Lease,
    {getCertificateStorePath:()=>'/system',CertType:{}},fn=>{t.poll=fn;return 1},()=>{},()=> '',()=>1,()=>{})
  t.p=Object.assign(new Test(),{
    shell:{
      start:async(id,script)=>{t.calls.push(['start',script])},
      poll:async()=>t.chunk,stop:()=>t.calls.push(['stop'])
    },
    autoTranslate:translate,action:-1,generation:0,loop:new Loop(),toolOutput:'',pageScroll:{scrollEdge(){}},useFolder:external,
    folder:{root:()=>'/test',run:async()=>{t.reads++;return 'ok:file'}},
    getUIContext:()=>({getHostContext:()=>({filesDir:'/test'}),showAlertDialog:d=>{t.dialog=d}})
  })
  t.p.start(3,'请执行任务')
  t.poll()
  return t
}
globalThis.Edge={Top:1}
const translated=start('Codex 回复\n已完成',false,true)
assert.equal(translated.p.action,19)
translated.poll()
assert.equal(translated.p.translation,'正在检查文件')
assert.match(translated.p.toolOutput,/Checking files now/)
assert.equal(translated.p.status,'Codex 回复\n已完成')
assert.equal(translated.calls.length,0)
const limits=Function(stripTypeScriptTypes(read('Usage').replace(/^export /gm,''))+';return limitsText')()
assert.equal(limits(''),'')
assert.equal(limits('{}'),'')
assert.match(limits('{"primary":{"used_percent":18.5,"window_minutes":300}}'),/5 小时 · 已用 18.5% · 剩余 81.5%/)
console.log('PASS public summary translation isolation and quota windows')
const step=(name,args,id='call_1')=>'step:'+JSON.stringify({name,args:JSON.stringify(args),id})
const terminal=script=>step('terminal',{script})
const safe='pwd\nsleep 2\nls'
let t=start(terminal(safe))
await flush()
assert.equal(t.dialog,undefined)
assert.deepEqual(t.calls,[['start',safe]])
assert.equal(t.starts,1)
assert.deepEqual(t.events,[[0,15],[6,15]])
t.chunk={code:-1,out:'workspace\n',err:''}
await t.poll()
assert.match(t.p.status,/workspace/)
t.chunk={code:0,out:'',err:''}
await t.poll()
assert.equal(JSON.parse(t.sent.history[0].result).stdout,'workspace\n')
t.poll()
assert.equal(t.releases,1)
assert.equal(t.p.action,-1)
assert.deepEqual(t.events.at(-1),[1,15])
t=start(terminal('sleep 10'))
await flush()
t.p.stop()
assert.equal(t.calls.at(-1)[0],'stop')
assert.equal(t.releases,1)
assert.deepEqual(t.events.at(-1),[3,15])
t=start(terminal(safe))
t.p.stop()
await flush()
assert.equal(t.starts,1)
t=start(terminal('cat ../outside'))
await flush()
t.chunk={code:126,out:'',err:'blocked'}
await t.poll()
assert.equal(JSON.parse(t.sent.history[0].result).exit_code,126)
assert.equal(JSON.parse(t.sent.history[0].result).stderr,'blocked')
assert.equal(t.sent.final_only,true)
for (const reply of ['Codex 回复\nterminal:{"script":"ls"}',terminal('echo\0x'),'step:{}']) {
  t=start(reply)
  await flush()
  assert.equal(t.calls.length,0)
  if(t.sent) t.poll()
  assert.equal(t.p.action,-1)
}
t=start(step('files',{action:'list',path:'',content:''}))
await flush()
assert.equal(t.reads,1)
assert.equal(t.dialog,undefined)
t=start(step('files',{action:'create',path:'new.txt',content:'text'}))
await flush()
assert.equal(t.dialog,undefined)
assert.equal(t.reads,1)
t=start(step('calendar',{action:'query',title:'',start:'2026-01-02T00:00',end:'2026-01-03T00:00'}))
await flush()
assert.match(t.dialog.message,/日历/)
assert.match(t.dialog.message,/Codex/)
t.dialog.primaryButton.action()
assert.equal(t.sent,undefined)
for(const [action,external] of [['create',true],['read',true]]) {
  t=start(step('files',{action,path:'file.txt',content:''}),external)
  await flush()
  assert.ok(t.dialog)
  assert.equal(t.reads,0)
}
console.log('PASS chat routing, script transport, approval, stream, cancellation, release, files and reply isolation')
assert.equal(plan('ls | grep txt | sort | head 2').error,'')
const exact=new Loop()
exact.begin('test')
exact.accept(JSON.stringify({name:'terminal',id:'full',args:'{}'}))
const full=JSON.parse(JSON.parse(exact.record('x'.repeat(8192),'y'.repeat(8192),1)).history[0].result)
assert.equal(full.stdout.length,8192)
assert.equal(full.stderr.length,8192)
assert.equal(full.truncated,false)
const history=new Loop()
history.begin('test')
for(let i=0;i<2;i++){
  history.accept(JSON.stringify({name:'terminal',id:String(i),args:'{}'}))
  const packet=JSON.parse(history.record('', 'bad', 1))
  assert.equal(packet.final_only,i===1)
}
assert.throws(()=>history.accept('{}'))
const redacted=new Loop()
redacted.begin('test')
redacted.accept(JSON.stringify({name:'terminal',id:'redact',args:'{}'}))
assert.equal(redacted.record('password=example','',0),'')
console.log('PASS tool output replay, error budget, pipeline and sensitive output stop')

// Exercise switching with a real page controller. Keep separate folder and
// status objects. A stale request must not start when Codex is in front.
t=start('Codex 回复\n我的上一条回复',true)
const original=t.p.status
const returns=[]
let dshReads=0
t.p.dsh=true
t.p.ready=true
t.p.bridge={reply:(...args)=>returns.push(args),stop(){}}
t.p.dshFolder={root:()=>'/dsh/workspace',run:async()=>{dshReads++;return 'ok:独立目录'}}
const fileRequest={tool:'files',id:'a',args:JSON.stringify({action:'list',path:'',content:''})}
t.p.handleDsh(fileRequest)
assert.match(t.dialog.message,/\/dsh\/workspace/)
assert.match(t.dialog.message,/DSH/)
assert.doesNotMatch(t.dialog.message,/Codex/)
assert.equal(dshReads,0)
t.dialog.secondaryButton.action()
await flush()
assert.equal(dshReads,1)
assert.equal(t.reads,0)
assert.deepEqual(returns.at(-1),['a',true,'独立目录','',0])
assert.equal(t.p.status,original)
t.p.handleDsh({tool:'terminal',id:'b',args:JSON.stringify({script:'echo OK'})})
t.p.leaveDsh()
assert.equal(t.p.dsh,true)
assert.equal(t.calls.length,0)
t.dialog.secondaryButton.action()
await flush()
t.chunk={code:0,out:'OK\n',err:''}
await t.poll()
assert.deepEqual(returns.at(-1),['b',true,'OK\n','',0])
assert.equal(t.p.status,original)
assert.equal(t.sent,undefined)
t.p.leaveDsh()
t.p.handleDsh(fileRequest)
assert.equal(returns.at(-1)[1],false)
assert.equal(dshReads,1)
console.log('PASS DSH separate root, tool approval and stream, Codex state restored, hidden request rejected')

if(process.env.WASI_SH_DIR) {
  const {workerSource}=await import('./ash/bundle.mjs')
  const dir=process.env.WASI_SH_DIR
  const wasm=new Uint8Array(readFileSync(dir+'/dist/busybox.wasm'))
  const launch=Function('self',workerSource(dir))
  const snapshot=[]
  const checks=[]
  // The only stand-in here is the model and platform, never the shell or tool loop.
  t=start(terminal('swai_missing'),false,false,packet=>{
    const result=JSON.parse(packet.history.at(-1).result)
    checks.push(result)
    if(result.exit_code===127 && result.stderr.includes('swai_missing'))
      return step('terminal',{script:"for n in 1 2 3 4 5; do echo $((n*n)); done | awk '{s+=$1}END{print s}' > sum"},'call_2')
    if(packet.history.length===2 && result.exit_code===0)
      return step('terminal',{script:'cat sum'},'call_3')
    return 'Codex 回复\n计算结果为 '+result.stdout.trim()
  })
  for(let i=0;i<3;i++) {
    await flush()
    const [kind,script]=t.calls.at(-1)
    assert.equal(kind,'start')
    const messages=[]
    const worker={postMessage:msg=>messages.push(msg)}
    launch(worker)
    worker.onmessage({data:{script,files:snapshot,wasm}})
    for(const msg of messages) {
      if(msg.created) snapshot.push(...msg.created)
      t.chunk={code:msg.code??-1,out:msg.out??'',err:msg.err??''}
      await t.poll()
    }
    t.poll()
  }
  assert.deepEqual(checks.map(s=>s.exit_code),[127,0,0])
  assert.equal(checks[2].stdout,'55\n')
  assert.match(t.p.status,/结果为 55/)
  assert.equal(t.starts,1)
  assert.equal(t.releases,1)
  console.log('PASS real ash with simulated model, 127 -> 0 -> 0, redirected file read back 55, one lease released')
}
