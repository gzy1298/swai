// SPDX-License-Identifier: Apache-2.0
import webview from '@ohos.web.webview'
import taskpool from '@ohos.taskpool'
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
        if (content.length > budget || sensitive(content)) continue
        budget -= content.length
      }
      result.push({ path: path, dir: folder, content: content })
    }
  }
  return result
}

export class ShellVm {
  controller: webview.WebviewController = new webview.WebviewController()
  private static current: ShellVm | undefined = undefined
  private id: number = -1

  static shutdown(): void {
    ShellVm.current?.stop()
  }

  async start(ticket: number, script: string, root: string): Promise<void> {
    this.id = ticket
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
    const frame = JSON.parse(value) as ShellFrame
    if (this.id !== ticket || !Number.isInteger(frame.code) || frame.code < -1 || frame.code > 255 ||
      typeof frame.out !== 'string' || typeof frame.err !== 'string') throw new Error('frame')
    return frame
  }

  stop(): void {
    const ticket = this.id
    this.id = -1
    if (ShellVm.current === this) ShellVm.current = undefined
    if (ticket >= 0) {
      try {
        this.controller.runJavaScript('stopShell(' + ticket + ')').catch(() => {})
      } catch {}
    }
  }
}
