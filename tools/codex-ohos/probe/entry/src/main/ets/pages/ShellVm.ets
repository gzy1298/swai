// SPDX-License-Identifier: Apache-2.0
import webview from '@ohos.web.webview'
import taskpool from '@ohos.taskpool'
import util from '@ohos.util'
import probe from 'libswaiprobe.so'
import { sensitive } from './ToolLoop'

interface SnapshotItem {
  path: string
  dir: boolean
  content: string
}
export interface ShellFrame {
  code: number
  out: string
  err: string
}

interface GuestFrame extends ShellFrame {
  created: SnapshotItem[]
}

// No directory handles, URIs, environment or host paths leave native code.
// probe.file rejects links, non-regular files, hidden and credential names.
@Concurrent
function snapshot(root: string): SnapshotItem[] {
  const result: SnapshotItem[] = []
  const dirs: string[] = ['']
  let budget = 196608
  let visits = 0
  while (dirs.length > 0 && visits < 256) {
    const dir = dirs.shift() as string
    const listing: string = probe.file(root, dir, 'list', '')
    if (!listing.startsWith('ok:')) throw new Error('snapshot')
    for (const row of listing.slice(3).split('\n')) {
      if (++visits > 256) break
      const folder = row.endsWith('/')
      const name = folder ? row.slice(0,-1) : row
      if (!name || name.includes('/') || name.startsWith('.') || name === '…仅前100项' ||
        name === '目录为空或无可显示项') continue
      const path = (dir ? dir + '/' : '') + name
      if (path.length > 512 || path.split('/').length > 16) continue
      let content = ''
      if (folder) dirs.push(path)
      else {
        const read: string = probe.file(root, path, 'read', '')
        if (!read.startsWith('ok:')) continue
        content = read.slice(3)
        if (content.length > budget || /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\ufffd]/.test(content) ||
          sensitive(content)) continue
        budget -= content.length
      }
      result.push({ path: path, dir: folder, content: content })
    }
  }
  return result
}

// A guest can request only relative names. Validate the entire batch before
// creating anything, then let openat(O_EXCL|O_NOFOLLOW) resolve races.
@Concurrent
function persist(root: string, items: SnapshotItem[]): string {
  const encoder = new util.TextEncoder('utf-8')
  const names = new Set<string>()
  let budget = 65536
  for (const item of items) {
    if (!item || typeof item.path !== 'string' || !item.path || item.path.length > 512 ||
      typeof item.dir !== 'boolean' || typeof item.content !== 'string' || (item.dir && item.content !== '') ||
      names.has(item.path) || sensitive(item.path) || sensitive(item.content)) {
      return '新建请求无效或包含敏感内容，未保存'
    }
    const parts = item.path.split('/')
    if (parts.length > 16 || encoder.encodeInto(item.path).length > 1024 ||
      /[\\:*?\x00-\x1f\x7f\ufffd\u202a-\u202e\u2066-\u2069]/.test(item.path) ||
      /auth\.json|credential|token|id_rsa|id_ed25519|\.pem|\.p12|\.key|password|cookie|secret/i.test(item.path) ||
      parts.some((part: string) => !part || part.startsWith('.') || part.trim() !== part ||
        encoder.encodeInto(part).length > 255)) return '路径受限，未保存'
    const size = encoder.encodeInto(item.content).length
    if (size > 16384 || size > budget || /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(item.content)) {
      return '新增内容超限或含二进制数据，未保存'
    }
    budget -= size
    names.add(item.path)
  }
  let saved = 0
  for (const item of items) {
    if (taskpool.Task.isCanceled()) return '已停止，已新建 ' + saved + ' 项'
    const result: string = probe.file(root, item.path, item.dir ? 'mkdir' : 'create', item.content)
    if (!result.startsWith('ok:')) {
      return '已新建 ' + saved + ' 项，保存 ' + item.path + ' 失败。' + result.slice(4) + '。覆盖请用 files 逐项审批'
    }
    saved++
  }
  return ''
}

export class ShellVm {
  controller: webview.WebviewController = new webview.WebviewController()
  private static current: ShellVm | undefined = undefined
  private id: number = -1
  private root: string = ''
  private saving: taskpool.Task | undefined = undefined

  static shutdown(): void {
    ShellVm.current?.stop()
  }

  async start(ticket: number, script: string, root: string): Promise<void> {
    if (!root.startsWith('/') || !root.endsWith('/workspace') || root.includes('/../')) throw new Error('root')
    ShellVm.shutdown()
    this.id = ticket
    this.root = root
    ShellVm.current = this
    const files = await taskpool.execute(snapshot, root) as SnapshotItem[]
    if (this.id !== ticket) return
    // Data only. Never evaluate a script, filename or its output as JavaScript.
    const args = encodeURIComponent(JSON.stringify([script, JSON.stringify(files)]))
    const ack = await this.controller.runJavaScript('((a)=>startShell(' + ticket +
      ',a[0],JSON.parse(a[1])))(JSON.parse(decodeURIComponent("' + args + '")))')
    if (ack !== 'true') throw new Error('worker')
  }

  async poll(ticket: number): Promise<ShellFrame> {
    const raw = await this.controller.runJavaScript('pollShell(' + ticket + ')')
    const value = raw.startsWith('"') ? JSON.parse(raw) as string : raw
    const frame = JSON.parse(value) as GuestFrame
    if (this.id !== ticket || !Number.isInteger(frame.code) || frame.code < -1 || frame.code > 255 ||
      typeof frame.out !== 'string' || typeof frame.err !== 'string') throw new Error('frame')
    if (frame.code === 0) {
      if (!Array.isArray(frame.created) || frame.created.length > 16) throw new Error('manifest')
      if (frame.created.length > 0) {
        const task = new taskpool.Task(persist, this.root, frame.created)
        this.saving = task
        let error = ''
        try {
          error = await taskpool.execute(task) as string
        } finally {
          if (this.saving === task) this.saving = undefined
        }
        if (this.id !== ticket) throw new Error('stale')
        if (error) {
          frame.code = 126
          frame.err = error + '\n' + frame.err
        }
      }
    }
    return { code: frame.code, out: frame.out, err: frame.err }
  }

  stop(): void {
    const ticket = this.id
    this.id = -1
    this.root = ''
    if (this.saving) {
      try {
        taskpool.cancel(this.saving)
      } catch {}
      this.saving = undefined
    }
    if (ShellVm.current === this) ShellVm.current = undefined
    if (ticket >= 0) {
      try {
        this.controller.runJavaScript('stopShell(' + ticket + ')').catch(() => {})
      } catch {}
    }
  }
}
