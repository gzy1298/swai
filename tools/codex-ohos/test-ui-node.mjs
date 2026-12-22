// SPDX-License-Identifier: Apache-2.0
// Run with Node 24+ from repository root. No phone or network.
import fs from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
import assert from 'node:assert/strict'
const page=fs.readFileSync('tools/codex-ohos/probe/entry/src/main/ets/pages/Index.ets','utf8')
const parser=fs.readFileSync('entry/src/main/ets/agent/tools/UiLayoutParser.ets','utf8')
const code=page.slice(page.indexOf('function locateUi'),page.indexOf('interface UiRequest'))
const mod=stripTypeScriptTypes(parser+'\nexport '+code)
const {locateUi}=await import('data:text/javascript;base64,'+Buffer.from(mod).toString('base64'))
const bundle='com.huawei.hmos.calculator'
const button={bounds:'[700,1500][900,1700]',text:'9',type:'Button',clickable:'true'}
const children=Array.from({length:116},()=>({attributes:{type:'Row',bounds:'[0,0][5,5]'}}))
children.push({attributes:button})
const tree=()=> 'tree:'+JSON.stringify({attributes:{bundleName:bundle,bounds:'[0,0][1280,2832]'},children})
const match=()=>locateUi(tree(),bundle,'9')
assert.equal(match(),'800,1600')
assert.match(locateUi(tree(),'wrong.app','9'),/包名/)
button.enabled='false'
assert.match(match(),/没有/)
button.enabled='true'
button.text='19'
assert.match(match(),/没有/)
button.text=''
children.at(-1).children=[{attributes:{bounds:'[750,1580][805,1610]',type:'Text',text:'9'}}]
assert.equal(match(),'800,1600')
children.push({attributes:{...button,text:'9',bounds:'[10,20][50,60]'}})
assert.match(match(),/多个/)
children.pop()
const methods=page.slice(page.indexOf('  private async matchTree'),page.indexOf('  private async showUiResult'))
const make=Function('taskpool','locateUi','uiHost','probe','certificateManager','setInterval','clearInterval',
  stripTypeScriptTypes('class Page {\n'+methods+'\n}')+';return Page')
let poll, input, reply, calls=[]
const Page=make({execute:(fn,...args)=>fn(...args)},locateUi,
  {mark:()=>{},schedule:(...args)=>{calls.push(args);return ''}},
  {start:(dir,kind,ca,text)=>{input=text;return ''},poll:()=>reply},
  {getCertificateStorePath:()=>'',CertType:{}},cb=>{poll=cb;return 1},()=>{})
const p=Object.assign(new Page(),{generation:1,nodeLabel:'9',approvedBundle:bundle,
  getUIContext:()=>({getHostContext:()=>({})}),finish:s=>{p.failure=s}})
await p.matchTree(tree(),1)
assert.ok(input.includes(bundle)&&input.includes('800,1600')&&!input.includes('Row'))
reply='ui:'+JSON.stringify({action:'click_text',text:'9'})
poll()
assert.equal(calls[0][0],'verify_tree')
await p.matchTree(tree(),1)
assert.deepEqual(calls[1],['node_click',bundle,'',800,1600,0,0,true])
button.bounds='[700,1500][920,1700]'
await p.matchTree(tree(),1)
assert.match(p.failure,/位置已变化/)
assert.equal(calls.length,2)
p.nodeCenter=''
await p.matchTree(tree(),1)
reply='ui:'+JSON.stringify({action:'click_text',text:'8'})
poll()
assert.match(p.failure,/不一致/)
assert.equal(calls.length,2)
console.log('PASS 118 nodes, nested label, disabled, duplicate, bundle, model feedback, recheck, moved button, mismatched label')
