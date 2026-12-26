// SPDX-License-Identifier: Apache-2.0
// Local tests for the tool boundary, with no device, calendar or file access.
import fs from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
import assert from 'node:assert/strict'
const source = fs.readFileSync('tools/codex-ohos/probe/entry/src/main/ets/pages/LocalTools.ets','utf8')
  .replace(/^import .*$/gm,'').replaceAll('@Concurrent','').replace(/^export /gm,'')
const events = [], log = []
let valid = true, grant = true
const manager = {getCalendarManager: () => ({getCalendar:async()=>({
  addEvent:async e=>events.push(e), queryEventInstances:async()=>events
})}),EventType:{NORMAL:0}}
const access={createAtManager:()=>({requestPermissionsFromUser:async(ctx,p)=>({authResults:p.map(()=>grant?0:-1)})})}
const store={getSync:()=>store.uri,putSync:(k,v)=>{store.uri=v},flush:async()=>{}}
const mockShare={OperationMode:{READ_MODE:1,WRITE_MODE:2},
  persistPermission:async()=>log.push('persist'),activatePermission:async()=>log.push('activate'),
  revokePermission:async()=>log.push('revoke'),deactivatePermission:async()=>log.push('deactivate'),
  checkPersistentPermission:async()=>[valid]}
const {validateTool,calendarTask,Folder}=Function('calendarManager','abilityAccessCtrl','fileShare',
  'fileUri','preferences','picker','taskpool','probe','uiHost',
  stripTypeScriptTypes(source)+';return {validateTool,calendarTask,Folder}')(
    manager,access,mockShare,{FileUri:class {path='/storage/Users/currentUser/Documents/Test'}},
    {getPreferencesSync:()=>store},{DocumentSelectOptions:class{},DocumentSelectMode:{FOLDER:1},
      DocumentViewPicker:class {async select(){return ['file://docs/storage/Users/currentUser/Documents/Test']}}},
    {execute:async (fn,...args)=>fn(...args)},
    {file:()=>{log.push('direct');return 'ok:sample'},auditFiles:()=>''},
    {readGranted:()=>{throw Error('unexpected debug fallback')}})
const create = {action:'create',title:'Test',start:'2027-02-02 14:00',end:'2027-02-02 14:30'}
const live=()=>true
assert.equal(validateTool(true,create),'')
for(const bad of [{start:'2027-02-30 00:00'},{end:create.start},{title:''},{action:'delete'}])
  assert.ok(validateTool(true,{...create,...bad}))
await calendarTask({},create,()=>false)
grant=false
await calendarTask({},create,live)
assert.equal(events.length,0)
grant=true
assert.match(await calendarTask({},create,live),/^ok:/)
assert.equal(events.length,1)
assert.match(await calendarTask({},{...create,action:'query'},live),/Test/)
const read={action:'read',path:'test.txt',content:''}
assert.equal(validateTool(false,read),'')
for (const path of ['../x','dir/../file','/a','dir//x','auth.json','.codex/x','a\\b','*.log','token.txt'])
  assert.ok(validateTool(false,{...read,path}))
assert.ok(validateTool(false,{...read,action:'delete',path:'*.txt'}))
assert.equal(validateTool(false,{...read,action:'create',content:'中文'}),'')
for(const path of ['[ab].txt','{a,b}.txt','folder/','dir/../a'])
  assert.ok(validateTool(false,{...read,action:'delete',path}))
const isolated=new Folder(true)
assert.equal(isolated.root({filesDir:'/test'},false),'/test/dsh-workspace/workspace')
assert.equal(isolated.root({filesDir:'/test'},true),'')
const first=new Folder()
assert.equal(first.root({filesDir:'/test'},false),'/test/workspace')
await first.choose({},live)
const next=new Folder()
next.load({})
assert.match(await next.run({},true,read,true,live),/sample/)
valid=false
assert.doesNotMatch(await next.run({},true,read,true,live),/^ok:/)
valid=true
await next.revoke({})
assert.deepEqual(log,['persist','activate','direct','deactivate','revoke'])
console.log('PASS calendar date validation, permission denial, stop, create/query, file scope, persistence, restart, revoke')
