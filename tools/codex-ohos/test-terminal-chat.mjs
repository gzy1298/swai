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
const methods = section('logTool','private async manageFolder') +
  section('approveTool','aboutToAppear') + section('releaseTransfer','private async checkNetwork') +
  section('start','aboutToDisappear')
const Page = Function('probe','fs','UiTransfer','certificateManager','setInterval','clearInterval','validateTool',
  planner+'\n'+stripTypeScriptTypes('class Chat {\n'+methods+'\n}')+';return Chat')
const flush = () => new Promise(r=>setImmediate(r))
function start(reply, external=false) {
  const t={calls:[],events:[],starts:0,releases:0,reads:0}
  const probe={
    start:()=>'', poll:()=>reply, stop:()=>{},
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
    {getCertificateStorePath:()=>'/system',CertType:{}},fn=>{t.poll=fn;return 1},()=>{},()=> '')
  t.p=Object.assign(new Test(),{
    action:-1,generation:0,pageScroll:{scrollEdge(){}},useFolder:external,
    folder:{root:()=>'/test',run:async()=>{t.reads++;return 'ok:file'}},
    getUIContext:()=>({getHostContext:()=>({filesDir:'/test'}),showAlertDialog:d=>{t.dialog=d}})
  })
  t.p.start(3,'请执行任务')
  t.poll()
  return t
}
globalThis.Edge={Top:1}
const terminal=script=>'terminal:'+JSON.stringify({script})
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
t.chunk='end:执行结束\n'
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
assert.equal(t.starts,0)
const write='write note.txt hello\ncat note.txt'
t=start(terminal(write))
assert.ok(t.dialog.message.includes(write))
assert.equal(t.starts,0)
t.dialog.primaryButton.action()
t.dialog.secondaryButton.action()
await flush()
assert.equal(t.calls.length,0)
t=start(terminal(write))
t.dialog.secondaryButton.action()
await flush()
assert.deepEqual(t.calls,[['startWrite',write]])
assert.deepEqual(t.events.at(-1),[4,15])
for(const reply of ['Codex 回复\nterminal:{"script":"ls"}',terminal('touch a\nunknown'),terminal('cat ../file'),'terminal:{}']) {
  t=start(reply)
  await flush()
  assert.equal(t.calls.length,0)
  assert.equal(t.p.action,-1)
}
t=start('files:{"action":"list","path":"","content":""}')
await flush()
assert.equal(t.reads,1)
assert.equal(t.dialog,undefined)
for(const [action,external] of [['create',false],['read',true]]) {
  t=start('files:'+JSON.stringify({action,path:'file.txt',content:''}),external)
  assert.ok(t.dialog)
  assert.equal(t.reads,0)
}
console.log('PASS chat routing, full-plan checks, approval, stream, cancellation, release, files and reply isolation')
