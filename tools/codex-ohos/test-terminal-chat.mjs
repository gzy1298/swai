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
for (const bad of ['pwd\nunknown', 'ls /', 'cat ../test', 'cat .codex/auth.json', 'touch a\nmkdir b',
  'sleep 21', 'pwd\n'.repeat(13), 'write a', 'ls *', 'echo x\u202e', 'cat x | echo y', 'cat a;pwd', 'write a x\ninvalid']) {
  assert.ok(plan(bad).error,bad)
}
const loop = stripTypeScriptTypes(read('ToolLoop').replace(/^export /gm,''))
const Loop=Function(loop+';return ToolLoop')()
const methods = section('async dispatchStep','private async manageFolder') +
  section('approveTool','aboutToAppear') + section('releaseTransfer','private async checkNetwork') +
  section('readReport','aboutToDisappear')
const Page = Function('probe','fs','UiTransfer','certificateManager','setInterval','clearInterval','validateTool','setTimeout','clearTimeout',
  stripTypeScriptTypes(read('Usage').replace(/^export /gm,''))+'\n'+loop+'\n'+planner+'\n'+stripTypeScriptTypes('class Chat {\n'+methods+'\n}')+';return Chat')
const flush = () => new Promise(r=>setImmediate(r))
function start(reply, external=false, translate=false) {
  const t={calls:[],events:[],starts:0,releases:0,reads:0}
  const probe={
    report:()=>translate?'\n\nChecking files now':'',
    start:(dir,kind,ca,text)=>{ if(kind===9){t.translated=text;reply='Codex 回复\n正在检查文件'}if(kind===8){t.sent=JSON.parse(text);reply='Codex 回复\\n完成'}return ''}, poll:()=>reply, stop:()=>{},
    term(op,dir,script) {
      if(op==='poll') return t.chunk
      t.calls.push([op,script])
      return ''
    },
    auditFiles(dir,event,id) {t.events.push([event,id]);return ''}
  }
  class Lease {
    async start(){t.starts++;return ''}
    release(){t.releases++}
  }
  const Test=Page(probe,{access:async()=>true},Lease,
    {getCertificateStorePath:()=>'/system',CertType:{}},fn=>{t.poll=fn;return 1},()=>{},()=> '',()=>1,()=>{})
  t.p=Object.assign(new Test(),{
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
const parseBuddy=Function(stripTypeScriptTypes(read('Buddy').split('export async')[0].replace(/^import .*$/gm,'').replace('export ',''))+';return parseBuddy')()
const info='INFO protocol=13 uptime_ms=123 mode=idle requested=idle sound_volume=0 character=gpt-ojou extra=skip'
assert.equal(parseBuddy(info),'在线 · 模式 idle · 音量 0%')
for (const bad of ['protocol=13','character=gpt-ojou','sound_volume=0','mode=idle']) assert.equal(parseBuddy(info.replace(bad,'')),'')
const limits=Function(stripTypeScriptTypes(read('Usage').replace(/^export /gm,''))+';return limitsText')()
assert.equal(limits(''),'')
assert.equal(limits('{}'),'')
assert.match(limits('{"primary":{"used_percent":18.5,"window_minutes":300}}'),/5 小时 · 已用 18.5% · 剩余 81.5%/)
console.log('PASS public summary translation isolation, serial identity and quota windows')
const step=(name,args,id='call_1')=>'step:'+JSON.stringify({name,args:JSON.stringify(args),id})
const terminal=script=>step('terminal',{script})
const safe='pwd\nsleep 2\nls'
let t=start(terminal(safe))
await flush()
assert.equal(t.dialog,undefined)
assert.deepEqual(t.calls,[['start',safe]])
assert.equal(t.starts,1)
assert.deepEqual(t.events,[[0,15],[6,15]])
t.chunk='run:workspace\n'
t.poll()
assert.match(t.p.status,/workspace/)
t.chunk='0:'
t.poll()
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
const write='write note.txt hello\ncat note.txt'
t=start(terminal(write))
await flush()
assert.ok(t.dialog.message.includes(write))
assert.equal(t.calls.length,0)
t.dialog.primaryButton.action()
t.dialog.secondaryButton.action()
await flush()
assert.equal(t.calls.length,0)
t=start(terminal(write))
await flush()
t.dialog.secondaryButton.action()
await flush()
assert.deepEqual(t.calls,[['startWrite',write]])
assert.deepEqual(t.events.at(-1),[4,15])
for(const reply of ['Codex 回复\nterminal:{"script":"ls"}',terminal('touch a\nunknown'),terminal('cat ../file'),'step:{}']) {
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
for(const [action,external] of [['create',false],['read',true]]) {
  t=start(step('files',{action,path:'file.txt',content:''}),external)
  await flush()
  assert.ok(t.dialog)
  assert.equal(t.reads,0)
}
console.log('PASS chat routing, full-plan checks, approval, stream, cancellation, release, files and reply isolation')
assert.equal(plan('ls | grep txt | sort | head 2').error,'')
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
