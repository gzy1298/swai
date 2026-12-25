// SPDX-License-Identifier: Apache-2.0
'use strict';
const unpack = b64 => Uint8Array.from(atob(b64),c=>c.charCodeAt(0))
const url = URL.createObjectURL(new Blob([unpack(payload)],{type:'text/javascript'}))
const wasm = unpack(binary)
let current = null
function end(job,code,error='') {
  if (job.code!==-1) return
  job.code = code
  job.err += error
  clearTimeout(job.timer)
  job.worker.terminate()
}
function stopShell(id) {
  if (current && current.id===id) {
    end(current,130)
    current=null
  }
}
function startShell(id,script,files) {
  if (current) stopShell(current.id)
  const job=current={id,worker:new Worker(url),out:'',err:'',code:-1,created:[]}
  job.timer=setTimeout(()=>end(job,124,'脚本超时，已停止'),25000)
  job.worker.onerror=e=>{e.preventDefault();end(job,125,'工作线程异常 '+e.lineno)}
  job.worker.onmessage=({data})=>{
    if(current!==job || job.code!==-1) return
    if(typeof data.out==='string') job.out+=data.out
    if(typeof data.err==='string') job.err+=data.err
    if(Number.isInteger(data.code)) {
      if(data.code===0) job.created=data.created
      end(job,data.code)
    }
  }
  job.worker.postMessage({script,files,wasm})
  return true
}
function pollShell(id) {
  if (!current || current.id!==id) return JSON.stringify({code:125,out:'',err:'任务已失效'})
  const {code,out,err,created}=current
  current.out=current.err=''
  if (code!==-1) current=null
  return JSON.stringify({code,out,err,created})
}
