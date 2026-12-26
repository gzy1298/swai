// SPDX-License-Identifier: Apache-2.0
import dshHost from 'libswaidsh.so'
import { sensitive } from './ToolLoop'
import { ToolArgs, validateTool } from './LocalTools'

export interface DshRequest {
  id: string
  tool: string
  args: string
  bundle: string
  created: number
  deadline: number
}

interface DshReply {
  id: string
  ok: boolean
  stdout: string
  stderr: string
  exit_code: number
  truncated: boolean
}

interface Script {
  script: string
}

interface UiAction {
  action: string
  x: number
  y: number
  end_x: number
  end_y: number
  text: string
}

function privateData(value: string): boolean {
  return sensitive(value) || /file:\/\/|https?:\/\/127\.0\.0\.1:\d+\/.*[?#]|\/data\/storage\//i.test(value)
}

function point(v: number): boolean {
  return Number.isInteger(v) && v >= 0 && v < 16384
}

// All four tools go through the host's normal approval and execution paths.
// Validate before handing off, even if the plugin has already checked the input.
function valid(r: DshRequest): boolean {
  if (typeof r.args !== 'string' || typeof r.bundle !== 'string' || privateData(r.args)) return false
  if (r.tool === 'terminal') {
    const a = JSON.parse(r.args) as Script
    return typeof a.script === 'string' && !!a.script.trim() && !a.script.includes('\x00')
  }
  if (r.tool === 'files' || r.tool === 'calendar') {
    const a = JSON.parse(r.args) as ToolArgs
    return typeof a.action === 'string' && typeof a.title === 'string' && typeof a.start === 'string' &&
      typeof a.end === 'string' && typeof a.path === 'string' && typeof a.content === 'string' &&
      !validateTool(r.tool === 'calendar', a)
  }
  if (r.tool !== 'ui' || r.bundle.length > 160 || !/^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$/.test(r.bundle) ||
    r.bundle === 'com.gzy1298.swaicodexprobe' || r.bundle === 'com.shuwei.shellbridge') return false
  const u = JSON.parse(r.args) as UiAction
  return ['click_text','click','tree','screenshot','swipe','input','back','home'].includes(u.action) &&
    point(u.x) && point(u.y) && point(u.end_x) && point(u.end_y) && typeof u.text === 'string' &&
    u.text.length <= 512 && (u.action !== 'click_text' && u.action !== 'input' || !!u.text.trim())
}

// Private socketpair only. A request from a previous visit must never start
// when the user comes back to DSH, even if Node queued it while hidden.
export class DshBridge {
  private timer: number = -1
  private since: number = 0
  private current: DshRequest | undefined = undefined
  private cancel: ((id: string) => void) | undefined = undefined

  start(run: (request: DshRequest) => void, cancel: (id: string) => void): void {
    if (this.timer >= 0) return
    this.since = Date.now()
    this.cancel = cancel
    this.timer = setInterval(() => {
      if (this.current && Date.now() >= this.current.deadline) this.abort('DSH 工具超时')
      for (let i = 0; i < 4 && this.timer >= 0; i++) {
        const packet: string = dshHost.nextTool()
        if (!packet) break
        this.receive(packet, run)
      }
    }, 120)
  }

  private receive(packet: string, run: (request: DshRequest) => void): void {
    let id = ''
    try {
      const r = JSON.parse(packet) as DshRequest
      if (typeof r.id !== 'string' || !/^[0-9a-f-]{36}$/.test(r.id)) return
      id = r.id
      if (r.tool === 'cancel') {
        if (this.current?.id === r.id) this.abort('DSH 工具已取消')
        return
      }
      const now = Date.now()
      if (!Number.isSafeInteger(r.created) || !Number.isSafeInteger(r.deadline) ||
        r.created < this.since || r.created > now || r.deadline <= now || r.deadline > r.created + 420000) {
        this.reject(id, 'DSH 请求已过期，请在当前引擎重新发起')
      } else if (this.current) {
        if (this.current.id !== id) this.reject(id, '上一步尚未完成，请串行调用工具')
      } else if (!valid(r)) {
        this.reject(id, '工具参数无效或涉及受保护数据')
      } else {
        this.current = r
        run(r)
      }
    } catch {
      if (id && this.current?.id === id) this.abort('DSH 工具调用失败')
      else if (id) this.reject(id, 'DSH 工具参数无效')
    }
  }

  private reject(id: string, message: string): void {
    const response: DshReply = { id, ok: false, stdout: '', stderr: message, exit_code: 126, truncated: false }
    dshHost.replyTool(JSON.stringify(response))
  }

  private abort(message: string): void {
    const prior = this.current
    if (!prior) return
    this.current = undefined
    this.reject(prior.id, message)
    if (this.cancel) this.cancel(prior.id)
  }

  reply(id: string, ok: boolean, output: string, error: string, exitCode: number): void {
    if (this.current?.id !== id) return
    this.current = undefined
    if (privateData(output) || privateData(error)) {
      this.reject(id, '结果可能包含受保护数据，未回传')
      return
    }
    const response: DshReply = {
      id, ok, stdout: output, stderr: error, exit_code: exitCode,
      truncated: output.includes('[输出已截断]') || error.includes('[输出已截断]')
    }
    if (!dshHost.replyTool(JSON.stringify(response))) {
      // JSON escaping can take up to six bytes per UTF-16 code unit.
      response.stdout = output.slice(0, 5000)
      response.stderr = error.slice(0, 5000)
      response.truncated = true
      dshHost.replyTool(JSON.stringify(response))
    }
  }

  stop(): void {
    if (this.timer >= 0) clearInterval(this.timer)
    this.timer = -1
    this.abort('已离开 DSH，工具已停止')
    this.cancel = undefined
  }
}
