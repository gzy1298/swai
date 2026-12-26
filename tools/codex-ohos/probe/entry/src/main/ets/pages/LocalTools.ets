// SPDX-License-Identifier: Apache-2.0
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit'
import { fileShare, fileUri, picker } from '@kit.CoreFileKit'
import { calendarManager } from '@kit.CalendarKit'
import preferences from '@ohos.data.preferences'
import { BusinessError } from '@kit.BasicServicesKit'
import probe from 'libswaiprobe.so'
import uiHost from 'libswaiui.so'
import taskpool from '@ohos.taskpool'

export interface ToolArgs {
  action: string
  title: string
  start: string
  end: string
  path: string
  content: string
}

@Concurrent
function fileTask(root: string, path: string, action: string, content: string): string {
  return probe.file(root, path, action, content)
}

@Concurrent
function debugRead(root: string, path: string): string {
  return uiHost.readGranted(root, path)
}

function two(n: number): string { return n < 10 ? '0' + n : String(n) }

export function localMinute(date: Date): string {
  return date.getFullYear() + '-' + two(date.getMonth() + 1) + '-' + two(date.getDate()) +
    ' ' + two(date.getHours()) + ':' + two(date.getMinutes())
}

function parseDate(s: string): number {
  if (!/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/.test(s)) return NaN
  const d = new Date(Number(s.slice(0, 4)), Number(s.slice(5, 7)) - 1, Number(s.slice(8, 10)),
    Number(s.slice(11, 13)), Number(s.slice(14)))
  return localMinute(d) === s ? d.getTime() : NaN
}

export function validateTool(calendar: boolean, a: ToolArgs): string {
  if (calendar) {
    if (a.action !== 'query' && a.action !== 'create') return '仅允许查询或创建一条日程'
    const delta = parseDate(a.end) - parseDate(a.start)
    if (!Number.isFinite(delta) || delta <= 0 || delta > 745 * 3600000) return '日期无效或范围超过 31 天'
    if (a.action === 'create' && (!a.title.trim() || a.title.length > 120 || /[\x00-\x1f\u202a-\u202e\u2066-\u2069]/.test(a.title))) return '日程标题无效'
    return ''
  }
  if (!['list','read','create','overwrite','delete'].includes(a.action)) return '不支持的文件操作'
  if (a.action === 'delete' && /[\[\]{}]/.test(a.path)) return '禁止模式删除，请指定单个文件'
  if (!a.path && a.action !== 'list') return '请指定单个相对文件名'
  if (a.path && (a.path.length > 512 || /[\\*?\x00-\x1f\u202a-\u202e\u2066-\u2069]/.test(a.path) ||
    a.path.split('/').some((part: string) => !part || part.startsWith('.') || part.trim() !== part) ||
    /auth\.json|credential|token|id_rsa|id_ed25519|\.pem|\.p12|\.key|password|cookie|secret/i.test(a.path))) return '路径越界或文件名受限'
  if ((a.action !== 'create' && a.action !== 'overwrite' && a.content) || a.content.length > 1600 || /[\x00\u202a-\u202e\u2066-\u2069]/.test(a.content)) return '文件内容无效或过长'
  return ''
}

export async function calendarTask(ctx: common.UIAbilityContext, a: ToolArgs, alive: () => boolean): Promise<string> {
  const create = a.action === 'create'
  const perms: Permissions[] = ['ohos.permission.READ_CALENDAR']
  if (create) perms.push('ohos.permission.WRITE_CALENDAR')
  let step = '日历授权'
  try {
    const grant = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(ctx, perms)
    if (grant.authResults.length !== perms.length || grant.authResults.some((n: number) => n !== 0)) return '未获得日历权限'
    if (!alive()) return '已停止'
    step = '获取默认日历'
    const cal = await calendarManager.getCalendarManager(ctx).getCalendar()
    if (!alive()) return '已停止'
    const start = parseDate(a.start)
    const end = parseDate(a.end)
    if (create) {
      step = '创建日程'
      const event: calendarManager.Event = {
        type: calendarManager.EventType.NORMAL, title: a.title, startTime: start, endTime: end, isAllDay: false
      }
      const id = await cal.addEvent(event)
      return id > 0 ? 'ok:已创建 · ' + a.title + '\n' + a.start + ' — ' + a.end + '\n日程编号 ' + id : '日历未返回有效编号'
    }
    step = '查询日程'
    const rows = await cal.queryEventInstances(start, end)
    const items = rows.filter((e: calendarManager.Event) => (e.instanceStartTime ?? e.startTime) < end && (e.instanceEndTime ?? e.endTime) > start)
      .sort((x: calendarManager.Event, y: calendarManager.Event) => (x.instanceStartTime ?? x.startTime) - (y.instanceStartTime ?? y.startTime))
    return 'ok:默认日历 · 应用可见日程\n' + a.start + ' — ' + a.end + '\n共 ' + items.length + ' 条' +
      (items.length > 50 ? '，仅前 50 条' : '') + '\n' + items.slice(0, 50).map((e: calendarManager.Event) =>
        localMinute(new Date(e.instanceStartTime ?? e.startTime)) + ' — ' + localMinute(new Date(e.instanceEndTime ?? e.endTime)) + '  ' + (e.title || '无标题')).join('\n')
  } catch (err) {
    return step + '失败 · ' + (err as BusinessError).code
  }
}

export class Folder {
  private separate: boolean

  constructor(separate: boolean = false) {
    this.separate = separate
  }

  uri: string = ''
  persisted: boolean = false
  activated: boolean = false

  load(ctx: common.UIAbilityContext): void {
    const store = preferences.getPreferencesSync(ctx, { name: 'swai_folder' })
    this.uri = String(store.getSync('uri', ''))
    this.persisted = !!this.uri
  }

  root(ctx: common.UIAbilityContext, external: boolean): string {
    if (this.separate) return external ? '' : ctx.filesDir + '/dsh-workspace/workspace'
    if (!external) return ctx.filesDir + '/workspace'
    if (!this.uri.startsWith('file://docs/')) return ''
    const path = new fileUri.FileUri(this.uri).path
    if (!path.startsWith('/storage/') || /[\x00-\x1f]/.test(path) || path.split('/').includes('..')) return ''
    return path.replace(/\/$/, '')
  }

  private policies(): fileShare.PolicyInfo[] {
    return [{ uri: this.uri, operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE }]
  }

  async choose(ctx: common.UIAbilityContext, alive: () => boolean): Promise<string> {
    if (this.uri) return '请先解除当前目录授权'
    const opts = new picker.DocumentSelectOptions()
    opts.selectMode = picker.DocumentSelectMode.FOLDER
    opts.maxSelectNumber = 1
    const selected = await new picker.DocumentViewPicker(ctx).select(opts)
    if (!alive() || !selected || !selected[0]) return '未选择目录'
    this.uri = selected[0]
    let path = ''
    try { path = this.root(ctx, true) } catch { this.uri = '' }
    if (!path) {
      this.uri = ''
      return '仅支持系统文件管理器的本机文档目录'
    }
    try {
      const store = preferences.getPreferencesSync(ctx, { name: 'swai_folder' })
      await fileShare.persistPermission(this.policies())
      this.persisted = true
      store.putSync('uri', this.uri)
      await store.flush()
      return 'ok:已持久授权 · ' + this.root(ctx, true)
    } catch (err) {
      return 'ok:目录本次可用，' + (this.persisted ? '未保存授权记录' : '未能持久化') + ' · ' + (err as BusinessError).code
    }
  }

  async enable(): Promise<boolean> {
    if (!this.persisted) return !!this.uri
    const state = await fileShare.checkPersistentPermission(this.policies())
    if (!state[0]) return false
    if (!this.activated) {
      await fileShare.activatePermission(this.policies())
      this.activated = true
    }
    return true
  }

  async revoke(ctx: common.UIAbilityContext): Promise<string> {
    if (this.persisted) {
      const state = await fileShare.checkPersistentPermission(this.policies())
      if (state[0]) {
        if (this.activated) await fileShare.deactivatePermission(this.policies())
        this.activated = false
        await fileShare.revokePermission(this.policies())
      }
      const store = preferences.getPreferencesSync(ctx, { name: 'swai_folder' })
      store.putSync('uri', '')
      await store.flush()
    }
    this.persisted = false
    this.uri = ''
    return 'ok:已解除目录关联，文件未改动'
  }

  async run(ctx: common.UIAbilityContext, external: boolean, a: ToolArgs, debug: boolean, alive: () => boolean, rawRead: boolean = false): Promise<string> {
    const root = this.root(ctx, external)
    if (!root) return '请先选择目录'
    if (external && !await this.enable()) return '授权已失效，请解除关联并重新选择'
    if (!alive()) return '已停止'
    const res = await taskpool.execute(fileTask, root, a.path, a.action, a.content) as string
    if (rawRead && a.action === 'read' && res.startsWith('ok:')) return res
    if (res.startsWith('ok:')) return 'ok:' + (a.path || '当前目录') + '\n' + (res.slice(3) || '空文件')
    if (debug && external && this.persisted && a.action === 'read' &&
      /^err:文件系统错误 (1|13|95)$/.test(res) && await this.enable() && alive()) {
      if (probe.auditFiles(ctx.filesDir, 0, 16)) return '无法记录调试读取'
      const output = await taskpool.execute(debugRead, root, a.path) as string
      probe.auditFiles(ctx.filesDir, output.startsWith('ok:') ? 1 : 2, 16)
      return output.startsWith('ok:') ? 'ok:调试只读 · ' + a.path + '\n' + output.slice(3) : res.slice(4) + '\n' + output
    }
    return res.slice(4)
  }
}
