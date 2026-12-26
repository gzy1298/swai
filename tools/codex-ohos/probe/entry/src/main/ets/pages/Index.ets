// SPDX-License-Identifier: Apache-2.0
import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import connection from '@ohos.net.connection';
import { BusinessError } from '@kit.BasicServicesKit';
import webview from '@ohos.web.webview'
import dshHost from 'libswaidsh.so'
import { DshBridge, DshRequest } from './DshBridge'
import { prepareDsh } from './DshRuntime'
import probe from 'libswaiprobe.so';
import { ToolLoop, sensitive } from './ToolLoop'
import { limitsText, usageText } from './Usage'
import { ShellVm } from './ShellVm'
import { commandPlan } from './CommandPlan'
import { Folder, ToolArgs, localMinute, validateTool, calendarTask } from './LocalTools'
import { UiTransfer } from './UiTransfer'
import uiHost from 'libswaiui.so'
import dataPreferences from '@ohos.data.preferences'
import { UiLayoutParser, UiNode, UiBounds } from './UiLayoutParser'
import taskpool from '@ohos.taskpool'
import certificateManager from '@ohos.security.certManager';

@Concurrent
function receiveUi(id: number): string {
  return uiHost.poll(id)
}

@Concurrent
function parseUi(value: string): string {
  if (value.startsWith('tree:')) {
    const tree = UiLayoutParser.extractTree(value.slice(5), true)
    if (!tree.totalVisited) return '解析 · 控件树没有节点'
    return '控件树 · ' + tree.totalVisited + ' 个节点\n' + UiLayoutParser.formatSummary(tree, tree.nodes, 45)
  }
  if (!value.startsWith('png:iVBORw0KGgo')) return '解析 · 截图 PNG 标头无效'
  return 'data:image/png;base64,' + value.slice(4)
}

// Match before display truncation. Keep unrelated content out of the model request.
@Concurrent
function locateUi(value: string, bundle: string, label: string): string {
  const tree = UiLayoutParser.extractTree(value.slice(5), true)
  if (!tree.totalVisited) return '解析 · 控件树没有节点'
  if (tree.activeBundle !== bundle) return '匹配 · 控件树包名不符'
  const points: string[] = []
  const digit = /^[0-9]$/.test(label)
  for (const n of tree.nodes) {
    if (!n.visible || !n.enabled || n.bundleName !== bundle) continue
    const b = n.bounds
    if (b.width <= 0 || b.height <= 0 || b.left < 0 || b.top < 0 ||
      b.right > tree.screenWidth || b.bottom > tree.screenHeight) continue
    if (n.text !== label && n.description !== label &&
      !(digit && (n.description === '数字' + label || n.description === '数字 ' + label))) continue
    if (/TextInput|TextArea|Password/i.test(n.type)) continue
    // A Text child may carry the label of an otherwise unlabeled button.
    const button = tree.nodes.find((p: UiNode) => p.bundleName === bundle &&
      p.hostWindowId === n.hostWindowId && p.visible && p.enabled && p.clickable &&
      p.bounds.left <= b.left && p.bounds.top <= b.top && p.bounds.right >= b.right &&
      p.bounds.bottom >= b.bottom && p.bounds.width * p.bounds.height <= tree.screenWidth * tree.screenHeight / 4 &&
      (p.text === label || p.description === label || (p.text === '' && p.description === '')))
    const hit = n.clickable || n.type === 'Button' ? n : button
    if (!hit || hit.bounds.width * hit.bounds.height > tree.screenWidth * tree.screenHeight / 4) continue
    const x = hit.bounds.cx
    const y = hit.bounds.cy
    if (tree.overlayExcludeBounds?.some((o: UiBounds) => x >= o.left && x < o.right && y >= o.top && y < o.bottom)) continue
    const point = x + ',' + y
    if (!points.includes(point)) points.push(point)
  }
  if (!points.length) return '匹配 · 没有找到可用的「' + label + '」，未点击'
  if (points.length !== 1) return '匹配 · 多个同名按钮，未点击'
  return points[0]
}

interface TerminalRequest {
  script: string
}

interface UiRequest {
  action: string
  x: number
  y: number
  end_x: number
  end_y: number
  text: string
}

interface PendingUi {
  bundle: string
  instruction: string
}

@Entry
@Component
struct Index {
  @State status: string = '已登录可直接发送。首次使用请展开登录与诊断。'
  @State message: string = ''
  @State diagnostics: boolean = false
  @State action: number = -1
  @State coreReady: boolean = false
  @State tlsReady: boolean = false
  @State pageCheck: string = ''
  @State code: string = ''
  private bridge: DshBridge = new DshBridge()
  private dshRequest: DshRequest | undefined = undefined
  private dshFolder: Folder = new Folder(true)
  private priorStatus: string = ''
  @State dshPreview: string = ''
  private shell: ShellVm = new ShellVm()
  private generation: number = 0
  private dns: string = ''
  private timer: number = -1
  private pageScroll: Scroller = new Scroller()

  @State dsh: boolean = false
  @State mounted: boolean = false
  @State ready: boolean = false
  @State detail: string = '正在准备 DSH…'
  private controller: webview.WebviewController = new webview.WebviewController()
  private browserTimer: number = -1
  private localOrigin: string = ''
  @State uiVisible: boolean = false
  @State uiQueue: PendingUi[] = []
  @State port: string = ''
  @State target: string = 'com.huawei.hmos.calculator'
  @State connected: boolean = false
  @State preview: string = ''
  @State uiPrompt: string = '请读取控件树。'
  @State uiLog: string = ''
  @State keepMode: string = 'location'
  private nodeLabel: string = ''
  private nodeCenter: string = ''
  private nodeTimer: number = -1
  private requestedDigit: string = ''

  @State toolsOpen: boolean = false
  @State toolPrompt: string = '查询今天的日程'
  @State folderName: string = ''
  @State useFolder: boolean = false
  @State debugRead: boolean = false
  @State command: string = 'pwd\nfor n in 1 2 3; do echo $((n*n)); done | sort -rn'
  private folder: Folder = new Folder()
  private toolId: number = 0
  private writing: boolean = false

  private loop: ToolLoop = new ToolLoop()
  @State quota: string = '订阅用量和剩余额度暂不可用'
  @State usage: string = '尚无请求用量'
  @State quotaOpen: boolean = false

  @State autoTranslate: boolean = true
  @State original: boolean = false
  @State translation: string = ''
  private displayInput: string = ''
  private answer: string = ''
  @State toolOutput: string = ''
  private loopTimer: number = -1

  private async dispatchStep(payload: string): Promise<void> {
    clearInterval(this.timer)
    this.timer = -1
    const ticket = this.generation
    try {
      const step = this.loop.accept(payload)
      if (!this.transfer) {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
        if (!ctx) throw new Error('context')
        const transfer = new UiTransfer(ctx, true)
        this.transfer = transfer
        this.status = '正在准备后台任务…'
        const failure = await transfer.start(this.keepMode)
        if (ticket !== this.generation) {
          transfer.release()
          return
        }
        if (failure) {
          this.finish(failure)
          return
        }
      }
      if (ticket !== this.generation) return
      if (step.name === 'terminal') this.acceptTerminal(step.args)
      else this.approveTool(step.name === 'calendar', step.args, true)
    } catch {
      if (ticket === this.generation) this.finish('请求无效、重复或含敏感字段，已停止')
    }
  }

  private continueStep(stdout: string, stderr: string, code: number): void {
    const step = this.loop.current
    const blocked = sensitive(stdout) || sensitive(stderr)
    if (!step || blocked) {
      this.finish('结果含敏感字段或调用已失效，未发送')
      return
    }
    this.toolOutput = (this.toolOutput + '第 ' + (this.loop.steps.length + 1) + ' 步 · ' + step.name +
      ' · 退出码 ' + code + '\n' + stdout + (stderr ? '\n错误 · ' + stderr : '') + '\n').slice(-160000)
    this.displayInput = (this.displayInput + '\n' + step.name + ' · 退出码 ' + code +
      '\n' + stdout.slice(0, Math.max(2400, 4900 - stderr.length)) +
      (stderr ? '\n错误 · ' + stderr : '')).slice(0,5000)
    const packet = this.loop.record(stdout, stderr, code)
    if (!packet) {
      this.finish('已到任务时限，未继续发送')
      return
    }
    this.writing = false
    clearInterval(this.timer)
    this.timer = -1
    this.action = -1
    this.start(8, packet)
  }

  private logTool(event: number): boolean {
    const ctx = this.getUIContext().getHostContext()
    return !!ctx && !probe.auditFiles(ctx.filesDir, event, this.toolId)
  }

  private completeTool(result: string, out: string = '', err: string = '', exit: number = -1): void {
    const ok = result.startsWith('ok:')
    const logged = this.logTool(ok ? 1 : 2)
    this.toolId = 0
    if (this.loop.current && logged) {
      if (exit >= 0) this.continueStep(out, err, exit)
      else this.continueStep(ok ? result.slice(3) : '', ok ? '' : result, ok ? 0 : 1)
      return
    }
    this.finish((ok ? result.slice(3) : result) + (logged ? '' : '\n结束日志写入失败'), ok && logged, out, err, logged ? exit : -1)
  }

  private async manageFolder(revoke: boolean): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
    if (!ctx || this.action >= 0) return
    this.action = 14
    const ticket = ++this.generation
    this.toolId = 14
    if (!this.logTool(0)) {
      this.finish('授权日志不可用')
      return
    }
    this.status = revoke ? '正在解除授权…' : '请选择一个专用工作目录…'
    try {
      const result = revoke ? await this.folder.revoke(ctx) :
        await this.folder.choose(ctx, () => this.generation === ticket)
      this.folderName = this.folder.root(ctx, true)
      this.useFolder = !!this.folderName
      this.debugRead = false
      if (ticket === this.generation) this.completeTool(result)
    } catch (err) {
      if (ticket === this.generation) this.completeTool('目录授权变更未完成 · ' + (err as BusinessError).code)
    }
  }

  private askTool(calendar: boolean): void {
    if (this.action >= 0 || !this.toolPrompt.trim()) return
    const scope = calendar ? '默认日历' : this.useFolder ? '用户授权目录' : '应用沙箱 workspace'
    const text = '手机本地时间 ' + localMinute(new Date()) + '。范围：' + scope + '。指令：' + this.toolPrompt.trim()
    this.getUIContext().showAlertDialog({
      title: '发送给 OpenAI？',
      message: text + '\n仅发送上文。结果留在手机，实际操作需另行确认。勿输入凭据。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '确认发送', action: () => this.start(calendar ? 6 : 7, text) }
    })
  }

  private approveTool(calendar: boolean, payload: string, automatic: boolean = false): void {
    clearInterval(this.timer)
    this.timer = -1
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
    if (!ctx) {
      this.finish('缺少应用上下文')
      return
    }
    const ticket = ++this.generation
    const selected = this.dshRequest ? this.dshFolder : this.folder
    const external = !calendar && !this.dshRequest && this.useFolder
    let a: ToolArgs
    try {
      a = JSON.parse(payload) as ToolArgs
      const invalid = validateTool(calendar, a)
      if (invalid) {
        this.finish(invalid)
        return
      }
    } catch {
      this.finish('本机工具请求解析失败')
      return
    }
    const replace = a.action === 'overwrite'
    const remove = a.action === 'delete'
    const intent = this.loop.current ? this.loop.goal : this.toolPrompt
    // Only Codex has a native user prompt. Never reuse that text to authorize DSH.
    // DSH requests require a fresh, single-path approval in this page.
    if (!this.dshRequest && ((remove && !/(删除|移除|移到回收|delete|remove)/i.test(intent)) ||
      (replace && !/(覆盖|替换|改写|重写|overwrite|replace)/i.test(intent)))) {
      this.finish('未明确要求删除或覆盖，未执行')
      return
    }
    if ((replace || remove) && this.loop.destructive) {
      this.finish('每个任务只能删除或覆盖一个文件')
      return
    }
    const create = a.action === 'create' || replace || remove
    const debug = external && this.debugRead && this.folder.persisted && a.action === 'read'
    this.toolId = calendar ? (create ? 10 : 9) : (remove ? 18 : replace ? 17 : create ? 13 : a.action === 'read' ? 12 : 11)
    if (!this.logTool(0)) {
      this.finish('日志不可用，未执行')
      return
    }
    const detail = (calendar ? '系统默认日历 · 应用可见日程 · 本地时间\n' + (create ? a.title + '\n' : '') + a.start + ' — ' + a.end :
      selected.root(ctx, external) + '/' + a.path + ((remove || replace) && !this.dshRequest ? '\n原始请求：' + intent : '') +
      (remove ? '\n仅移入同级隐藏备份目录，不永久清除。' : replace ? '\n原件移入同级备份，替换为以下内容\n' + a.content :
        create ? '\n仅新建，不覆盖。内容如下\n' + a.content : '')) +
      (this.dshRequest ? '\n结果将交给 DSH 及其模型处理。' : '') +
      (this.loop.current ? '\n本次任务会将结果发给 Codex，过长内容截断。' : '') +
      (debug ? '\n若直接读取失败，允许通过已连接的本机无线调试只读此文件。' : '')
    const name = calendar ? (create ? '创建一条日程' : '查询日程') :
      (remove ? '删除单个文件并备份' : replace ? '覆盖单个文件并备份' : create ? '新建一个文件' : a.action === 'list' ? '列目录' : '只读文本')
    this.status = '等待批准 · ' + name
    const unattended = automatic && !calendar && !external && !replace && !remove
    const run = async (): Promise<void> => {
      if (ticket !== this.generation || this.action === 13) return
      this.action = 13
      if (!this.logTool(unattended ? 6 : 4)) {
        this.finish('审批记录失败，未执行')
        return
      }
      if (remove || replace) this.loop.destructive = true
      this.writing = create
      this.status = '正在执行 · ' + name
      this.scrollTop()
      const alive = (): boolean => ticket === this.generation
      try {
        if (!calendar && !external && !await fs.access(selected.root(ctx, false))) {
          if (!alive()) return
          await fs.mkdir(selected.root(ctx, false))
        }
        if (!alive()) return
        const result = calendar ? await calendarTask(ctx, a, alive) :
          await selected.run(ctx, external, a, debug, alive, !!this.dshRequest)
        if (alive()) this.completeTool(result)
      } catch (err) {
        if (alive()) this.completeTool(name + '失败 · ' + (err as BusinessError).code)
      }
    }
    if (unattended) {
      run()
      return
    }
    this.getUIContext().showAlertDialog({
      title: (this.dshRequest ? 'DSH · ' : '') + name + '？', message: detail, autoCancel: false,
      primaryButton: { value: '拒绝', action: () => {
        if (ticket !== this.generation) return
        this.logTool(5)
        this.finish('已拒绝，未执行')
      } },
      secondaryButton: { value: remove ? '仅删除这一项' : replace ? '仅覆盖这一项' : create ? '仅此次写入' : '仅此次读取', action: () => { run() } }
    })
  }

  private acceptTerminal(payload: string): void {
    clearInterval(this.timer)
    this.timer = -1
    let script = ''
    try {
      const request = JSON.parse(payload) as TerminalRequest
      script = request.script
    } catch {
      this.finish('终端请求解析失败，未执行')
      return
    }
    this.confirmCommand(script, true)
  }

  private confirmCommand(raw: string, automatic: boolean): void {
    if (automatic ? this.action !== 3 : this.action >= 0) return
    this.toolId = 15
    if (!this.logTool(0)) {
      this.finish('终端日志不可用，未执行')
      return
    }
    this.action = 15
    const ticket = ++this.generation
    const plan = commandPlan(raw)
    if (plan.error) {
      this.completeTool(plan.error)
      return
    }
    const script = plan.script
    if (automatic) {
      this.runCommand(script, ticket, true)
      return
    }
    this.status = '等待本次终端审批'
    this.getUIContext().showAlertDialog({
      title: '在隔离 Shell 中运行？',
      message: (this.dshRequest ? 'DSH 独立工作区，输出会交给 DSH 及其模型。\n' : '') + '工作区可新建并保存文本。覆盖、删除和外部目录请用 files 逐项审批。\n' + script,
      autoCancel: false,
      primaryButton: { value: '拒绝', action: () => {
        if (ticket !== this.generation) return
        this.logTool(5)
        this.finish('已拒绝，整次未执行')
      } },
      secondaryButton: { value: '仅此次', action: () => { this.runCommand(script, ticket, false) } }
    })
  }

  private async runCommand(script: string, ticket: number, unattended: boolean): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
    if (this.generation !== ticket) return
    if (!ctx || !this.logTool(unattended ? 6 : 4)) {
      this.finish('终端审批记录失败')
      return
    }
    this.status = '正在准备工作区…'
    this.scrollTop()
    try {
      const root = this.dshRequest ? this.dshFolder.root(ctx, false) : ctx.filesDir + '/workspace'
      if (!await fs.access(root)) await fs.mkdir(root)
      if (ticket !== this.generation) return
      const transfer = this.transfer ?? new UiTransfer(ctx, true)
      const acquired = !!this.transfer
      this.transfer = transfer
      const failure = acquired ? '' : await transfer.start(this.keepMode)
      if (ticket !== this.generation) {
        transfer.release()
        return
      }
      if (failure) {
        this.completeTool(failure)
        return
      }
      const heading = '工作区终端 · BusyBox ash\n'
      this.status = heading + '正在运行…'
      const deadline = Date.now() + 30000
      let output = ''
      let error = ''
      let pending = true
      this.timer = setInterval(async () => {
        if (ticket !== this.generation || this.action !== 15) return
        if (Date.now() > deadline) {
          this.shell.stop()
          clearInterval(this.timer)
          this.completeTool(output + '终端超时，已停止', output, error + '终端总超时', 124)
          return
        }
        if (pending) return
        pending = true
        try {
          const frame = await this.shell.poll(ticket)
          if (ticket !== this.generation || this.action !== 15) return
          output += frame.out
          error += frame.err
          const display = heading + output + (error ? '\n错误 · ' + error : '')
          if (frame.code >= 0) {
            this.shell.stop()
            clearInterval(this.timer)
            this.completeTool((frame.code === 0 ? 'ok:' : '') + display + '\n退出码 ' + frame.code,
              output, error, frame.code)
          } else if (frame.out || frame.err) this.status = display
        } catch {
          if (ticket === this.generation && this.action === 15) {
            this.shell.stop()
            this.completeTool('Shell 回传失败，已停止')
          }
        } finally {
          pending = false
        }
      }, 120)
      await this.shell.start(ticket, script, root)
      pending = false
    } catch (err) {
      if (ticket === this.generation && this.action === 15) {
        this.shell.stop()
        this.completeTool('隔离 Shell 启动失败 · ' + (err as BusinessError).code)
      }
    }
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext()
    if (!ctx) return
    try {
      this.folder.load(ctx as common.UIAbilityContext)
      this.folderName = this.folder.root(ctx as common.UIAbilityContext, true)
      this.useFolder = false
      const saved = dataPreferences.getPreferencesSync(ctx, { name: 'ui_settings' }).getSync('keep', 'location')
      if (saved === 'off' || saved === 'dataTransfer') this.keepMode = String(saved)
    } catch { this.status = '未恢复目录或保活设置，请检查授权' }
  }

  private chooseMode(mode: string): void {
    this.keepMode = mode
    const ctx = this.getUIContext().getHostContext()
    if (!ctx) return
    try {
      const prefs = dataPreferences.getPreferencesSync(ctx, { name: 'ui_settings' })
      prefs.putSync('keep', mode)
      prefs.flush().catch(() => { this.status = '未能保存保活设置' })
    } catch { this.status = '保活设置仅本次生效' }
  }

  private transfer: UiTransfer | undefined = undefined
  private approvedBundle: string = ''
  private parseTimer: number = -1

  private connectUi(): void {
    const ctx = this.getUIContext().getHostContext()
    if (!ctx || this.action >= 0) return
    this.scrollTop()
    if (!/^[1-9][0-9]{0,4}$/.test(this.port) || Number(this.port) > 65535) {
      this.status = '请输入无线调试端口，不是配对码'
      return
    }
    this.preview = ''
    this.connected = false
    this.action = 6
    const error: string = uiHost.connect(ctx.filesDir, Number(this.port))
    if (error) {
      this.finish(error)
      return
    }
    this.status = '正在连接本机无线调试…'
    const until = Date.now() + 90000
    this.timer = setInterval(() => {
      const state: string = uiHost.state()
      if (state === 'connected') {
        this.connected = true
        this.finish('本机调试已授权 · 127.0.0.1:' + this.port)
      } else if (Date.now() > until) {
        uiHost.mark(7)
        uiHost.stop()
        this.finish('等待无线调试授权超时')
      } else if (state === 'auth') {
        this.status = '请本人在系统弹窗确认无线调试'
      } else if (state !== 'connecting') {
        this.finish(state || '无线调试连接已取消')
      }
    }, 300)
  }

  private deferUi(): void {
    const instruction = this.uiPrompt.trim()
    const bundle = this.target.trim()
    if (!this.validTarget(bundle) || !instruction || sensitive(instruction)) {
      this.status = '请核对目标包名并移除敏感信息'
    } else if (this.uiQueue.length >= 8) {
      this.status = '已有 8 条待办，请先处理或取消'
    } else if (this.uiQueue.some((u: PendingUi) => u.bundle === bundle && u.instruction === instruction)) {
      this.status = '此操作已在待办中'
    } else {
      this.uiQueue.push({bundle: bundle, instruction: instruction})
      this.status = '已暂存到本次会话。空闲时从待办发起，逐条批准并切到目标应用。'
    }
    this.scrollTop()
  }

  private validTarget(bundle: string): boolean {
    return /^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$/.test(bundle) && bundle.length <= 128 &&
      bundle !== 'com.gzy1298.swaicodexprobe' && bundle !== 'com.shuwei.shellbridge'
  }

  private proposeUi(): void {
    this.scrollTop()
    if (uiHost.state() !== 'connected') {
      this.connected = false
      this.status = '请先连接本机无线调试'
      return
    }
    if (!this.validTarget(this.target) || sensitive(this.uiPrompt)) {
      this.status = '请填写其他应用的包名'
      return
    }
    this.confirmTurn(5)
  }

  private navigationKey(key: string): void {
    if (this.action >= 0 || (key !== 'home' && key !== 'back')) return
    if (!this.connected || uiHost.state() !== 'connected') {
      this.status = '请先连接无线调试'
      return
    }
    if (!/^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$/.test(this.target)) {
      this.status = '请核对目标包名'
      return
    }
    this.approvedBundle = this.target
    this.scrollTop()
    const r: UiRequest = { action: key, x: 0, y: 0, end_x: 0, end_y: 0, text: '' }
    this.approveUi(JSON.stringify(r))
  }

  private approveUi(payload: string): void {
    clearInterval(this.timer)
    this.timer = -1
    this.action = 7
    const ticket = ++this.generation
    const bundle = this.approvedBundle
    let r: UiRequest
    try {
      r = JSON.parse(payload) as UiRequest
    } catch {
      this.finish('UI 参数解析失败')
      return
    }
    if (this.requestedDigit && (r.action !== 'click_text' || r.text !== this.requestedDigit)) {
      this.finish('模型未确认指定数字，未执行操作')
      return
    }
    const byLabel = r.action === 'click_text'
    const xy = '(' + r.x + ', ' + r.y + ')'
    let spec = ''
    if (byLabel) spec = this.dshRequest ? '两次核对「' + r.text + '」的唯一位置并点击。' : '读取实时树，向 OpenAI 发送包名、按钮「' + r.text +
      '」及唯一匹配的中心点，复核后点击一次。其他节点不发送。'
    if (r.action === 'back') spec = '在指定应用按一次返回键，未保存的内容可能丢失'
    if (r.action === 'home') spec = '在指定应用按一次主页键'
    if (r.action === 'tree') spec = '读取该应用的控件树'
    if (r.action === 'screenshot') spec = '截取整个屏幕，包括系统通知'
    if (r.action === 'click') spec = '点击 ' + xy
    if (r.action === 'swipe') spec = '滑动 ' + xy + ' → (' + r.end_x + ', ' + r.end_y + ')'
    if (r.action === 'input') spec = '在已聚焦的普通文本框输入「' + r.text + '」'
    if (!spec) {
      this.finish('未授权的 UI 请求')
      return
    }
    const capture = r.action === 'tree' || r.action === 'screenshot'
    const warning = this.dshRequest && r.action === 'tree' ? '控件树摘要会交给 DSH 及其模型，禁止读取敏感页面。' : capture ? '结果仅在本机显示，采集文件保留在 /data/local/tmp。' :
      '请核对坐标和内容，操作可能触发发送、删除或付款。'
    const decide = async (allow: boolean): Promise<void> => {
      if (ticket !== this.generation) return
      if (allow) {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
        if (!ctx) {
          this.finish('无法获取后台任务上下文')
          return
        }
        this.status = this.keepMode === 'off' ? '准备切换…' : '正在申请本次后台传输，请等待切换倒计时…'
        const transfer = new UiTransfer(ctx)
        this.transfer = transfer
        const failure = await transfer.start(this.keepMode)
        if (ticket !== this.generation) {
          transfer.release()
          return
        }
        if (failure) {
          this.finish(failure)
          return
        }
        if (uiHost.state() !== 'connected') {
          this.connected = false
          this.finish('无线调试已断开，请重新连接')
          return
        }
      }
      const error: string = uiHost.schedule(byLabel ? 'tree' : r.action, bundle, byLabel ? '' : r.text, r.x, r.y, r.end_x, r.end_y, allow)
      if (error || !allow) {
        this.finish(error || '已取消')
        return
      }
      this.action = 8
      if (byLabel) {
        this.nodeLabel = r.text
        this.nodeTimer = setTimeout(() => {
          if (ticket !== this.generation) return
          const phase: string = uiHost.progress()
          uiHost.mark(8)
          uiHost.stop()
          probe.stop()
          this.finish('文字点击总超时（330 秒） · ' + phase)
        }, 336000)
      }
      const deadline = Date.now() + 6000
      this.status = '请在 6 秒内切换到目标应用。返回 Swai 可停止。'
      this.timer = setInterval(() => {
        const stage: string = uiHost.progress()
        if (stage.startsWith('ready:')) {
          clearInterval(this.timer)
          this.timer = -1
          if (!byLabel) this.releaseTransfer()
          this.showUiResult(Number(stage.slice(6)), ticket)
        } else if (Date.now() > deadline + 330000) {
          uiHost.mark(8)
          uiHost.stop()
          this.finish(stage + ' · UI 总时限 330 秒已到，请查看 UI 诊断')
        } else {
          const seconds = Math.ceil((deadline - Date.now()) / 1000)
          this.status = seconds > 0 ? '请切换到目标应用，剩余 ' + seconds + ' 秒' :
            stage + ' · 已等待 ' + Math.floor((Date.now() - deadline) / 1000) + ' 秒'
        }
      }, 250)
    }
    this.status = '需要前台操作 ' + bundle + '。' + spec + ' 批准后请自行切换，前台包名不符会停止。'
    this.getUIContext().showAlertDialog({
      title: '批准本次操作？',
      message: bundle + '\n' + spec + '\n' + warning +
        '\n保活按当前选择运行。看到倒计时再于 6 秒内切到目标应用并保持全屏。禁止在登录、验证码或敏感页面操作。',
      autoCancel: false,
      primaryButton: { value: '拒绝', action: () => decide(false) },
      secondaryButton: { value: '仅此次', action: () => decide(true) }
    })
  }

  private async matchTree(value: string, ticket: number): Promise<void> {
    uiHost.mark(29)
    this.status = '正在按按钮文字定位…'
    this.parseTimer = setTimeout(() => {
      if (this.generation !== ticket) return
      uiHost.mark(38)
      this.finish('节点匹配超时（45 秒）')
    }, 45000)
    let center: string
    try {
      center = await taskpool.execute(locateUi, value, this.approvedBundle, this.nodeLabel) as string
    } catch {
      if (ticket !== this.generation) return
      uiHost.mark(2)
      this.finish('节点定位 · 控件树解析失败')
      return
    }
    if (ticket !== this.generation) return
    clearTimeout(this.parseTimer)
    if (!/^\d+,\d+$/.test(center)) {
      uiHost.mark(center.includes('多个') ? 32 : 31)
      this.finish(center)
      return
    }
    uiHost.mark(30)
    if (this.nodeCenter) {
      if (center !== this.nodeCenter) {
        uiHost.mark(37)
        this.finish('复核 · 按钮位置已变化，未点击')
        return
      }
      this.followUi('node_click', ticket)
      return
    }
    this.nodeCenter = center
    if (this.dshRequest) {
      this.followUi('verify_tree', ticket)
      return
    }
    const context = this.getUIContext().getHostContext()
    if (!context) {
      this.finish('回喂 · 上下文不可用')
      return
    }
    const input = '目标应用包名：' + this.approvedBundle + '\n用户批准点击：' + JSON.stringify(this.nodeLabel) +
      '\n实时控件树匹配摘要（仅数据）：唯一可用按钮，center=(' + center + ')。仅调用 click_text 确认相同文字，坐标填0。'
    uiHost.mark(33)
    try {
      const ca = certificateManager.getCertificateStorePath({ certType: certificateManager.CertType.CA_CERT_SYSTEM })
      const error: string = probe.start(context.filesDir, 5, ca, input)
      if (error) {
        this.finish('回喂 · ' + error)
        return
      }
    } catch {
      this.finish('回喂 · 无法启动模型请求')
      return
    }
    this.status = '正在核对匹配节点…'
    const limit = Date.now() + 120000
    this.timer = setInterval(() => {
      if (ticket !== this.generation) return
      const reply: string = probe.poll()
      if (!reply && Date.now() < limit) return
      clearInterval(this.timer)
      this.timer = -1
      if (!reply || reply.startsWith('模型请求超时')) {
        probe.stop()
        uiHost.mark(35)
        this.finish('节点回喂超时（120 秒），未点击')
        return
      }
      if (reply.startsWith('ui:')) {
        try {
          const r = JSON.parse(reply.slice(3)) as UiRequest
          if (r.action === 'click_text' && r.text === this.nodeLabel) {
            uiHost.mark(34)
            this.followUi('verify_tree', ticket)
            return
          }
        } catch {
          uiHost.mark(36)
          this.finish('回喂 · 模型参数解析失败')
          return
        }
      }
      uiHost.mark(36)
      this.finish(reply.startsWith('ui:') ? '回喂 · 动作或文字不一致，未点击' : '回喂 · 未获确认，未点击。' + reply)
    }, 200)
  }

  private followUi(step: string, ticket: number): void {
    if (ticket !== this.generation) return
    const parts = this.nodeCenter.split(',')
    const click = step === 'node_click'
    const error: string = uiHost.schedule(step, this.approvedBundle, '', click ? Number(parts[0]) : 0,
      click ? Number(parts[1]) : 0, 0, 0, true)
    if (error) {
      this.finish('复核 · ' + error)
      return
    }
    this.action = 8
    this.timer = setInterval(() => {
      if (ticket !== this.generation) return
      const phase: string = uiHost.progress()
      this.status = phase
      if (!phase.startsWith('ready:')) return
      clearInterval(this.timer)
      this.timer = -1
      if (click) this.releaseTransfer()
      this.showUiResult(Number(phase.slice(6)), ticket)
    }, 250)
  }

  private async showUiResult(id: number, ticket: number): Promise<void> {
    this.action = 9
    this.status = '本地回传 · 正在异步读取结果…'
    uiHost.mark(10)
    this.parseTimer = setTimeout(() => {
      if (this.generation !== ticket) return
      uiHost.mark(13)
      uiHost.stop()
      this.finish('本地回传 · 读取超时（30 秒）')
    }, 30000)
    let value: string
    try {
      value = await taskpool.execute(receiveUi, id) as string
    } catch {
      if (ticket !== this.generation) return
      uiHost.mark(12)
      this.finish('本地回传 · 读取任务失败')
      return
    }
    if (ticket !== this.generation) return
    clearTimeout(this.parseTimer)
    uiHost.mark(value ? 11 : 12)
    if (!value.startsWith('tree:') && !value.startsWith('png:')) {
      this.finish(value.startsWith('ok:') ? (this.nodeLabel ? '已按「' + this.nodeLabel + '」中心 (' + this.nodeCenter + ') 提交点击。' : '') + value.slice(3) : (value || '本地回传 · 无结果'), value.startsWith('ok:'))
      return
    }
    if (this.nodeLabel && value.startsWith('tree:')) {
      await this.matchTree(value, ticket)
      return
    }
    const tree = value.startsWith('tree:')
    const label = tree ? '控件树' : '截图'
    this.status = '正在异步解析' + label + '…'
    uiHost.mark(0)
    this.parseTimer = setTimeout(() => {
      if (this.generation !== ticket) return
      uiHost.mark(3)
      this.finish(label + '解析超时（45 秒）')
    }, 45000)
    try {
      const display = await taskpool.execute(parseUi, value) as string
      if (ticket !== this.generation) return
      clearTimeout(this.parseTimer)
      if (display.startsWith('解析 ·')) {
        uiHost.mark(2)
        this.finish(display)
        return
      }
      uiHost.mark(1)
      if (tree) {
        this.finish(display, true)
        return
      }
      if (this.dshRequest) {
        this.dshPreview = display
        this.finish('已截取屏幕，仅在 DSH 页本机预览', true)
        return
      }
      this.action = 10
      this.status = '正在解码截图…'
      this.preview = display
      this.scrollTop()
      this.parseTimer = setTimeout(() => {
        if (this.generation !== ticket) return
        this.preview = ''
        uiHost.mark(6)
        this.finish('展示 · 截图解码超时（30 秒）')
      }, 30000)
    } catch {
      if (ticket !== this.generation) return
      uiHost.mark(2)
      this.finish(label + '解析失败')
    }
  }

  // This path is reachable only from the embedded Node process, never from the WebViews.
  private handleDsh(r: DshRequest): void {
    const ctx = this.getUIContext().getHostContext()
    if (!ctx || probe.auditFiles(ctx.filesDir, 0, 20)) {
      this.bridge.reply(r.id, false, '', 'DSH 日志不可用', 1)
      return
    }
    if (!this.dsh || !this.ready || this.action >= 0 || this.dshRequest || sensitive(r.args)) {
      probe.auditFiles(ctx.filesDir, 5, 20)
      this.bridge.reply(r.id, false, '', '请在 DSH 页面单独发起不含敏感字段的请求', 1)
      return
    }
    this.dshRequest = r
    this.priorStatus = this.status
    try {
      if (r.tool === 'terminal') {
        const cmd = JSON.parse(r.args) as TerminalRequest
        this.confirmCommand(cmd.script, false)
        return
      }
      this.action = 18
      if (r.tool === 'files' || r.tool === 'calendar') {
        this.approveTool(r.tool === 'calendar', r.args)
        return
      }
      if (r.tool === 'ui') {
        if (!this.validTarget(r.bundle) || uiHost.state() !== 'connected') {
          this.finish('需要明确目标应用包名，并先在 Swai 跨应用面板连接本机无线调试')
          return
        }
        this.approvedBundle = r.bundle
        this.approveUi(r.args)
        return
      }
      this.finish('DSH 工具不可用')
    } catch {
      this.finish('DSH 工具参数或审批失败')
    }
  }

  private leaveDsh(): void {
    if (this.action >= 0) return
    this.bridge.stop()
    this.dshPreview = ''
    this.dsh = false
  }

  private async launch(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
    try {
      const runtime = await prepareDsh(ctx)
      const reason: string = dshHost.start(runtime, ctx.filesDir)
      if (reason) {
        this.detail = reason
        return
      }
      this.detail = '正在启动本机 Node 与 DSH…'
      const until = Date.now() + 120000
      this.browserTimer = setInterval(() => {
        const page: string = dshHost.open()
        if (!page && Date.now() < until) return
        clearInterval(this.browserTimer)
        this.browserTimer = -1
        if (!page.startsWith('http://127.0.0.1:')) {
          this.detail = page.startsWith('DSH ') ? page : '等待 DSH 启动超时'
          return
        }
        this.detail = '正在打开 DSH…'
        try {
          this.localOrigin = page.slice(0, page.indexOf('/', 'http://127.0.0.1:'.length) + 1)
          this.controller.loadUrl(page)
        } catch {
          this.detail = '无法打开 DSH 本地界面'
        }
      }, 250)
    } catch {
      this.detail = 'DSH 运行时准备失败'
    }
  }

  private switchDsh(): void {
    if (this.action >= 0) return
    this.dsh = true
    this.mounted = true
    this.bridge.start((r: DshRequest) => { this.handleDsh(r) }, (id: string) => {
      if (this.dshRequest?.id === id) this.stop()
    })
  }

  private stopAll(): void {
    if (this.action >= 0) this.stop()
    this.bridge.stop()
    UiTransfer.shutdown()
    probe.stop()
    clearInterval(this.browserTimer)
    this.getUIContext().getHostContext()?.getApplicationContext().killAllProcesses().catch(() => {
      this.detail = '请在系统任务列表中关闭 Swai'
    })
  }

  onBackPress(): boolean {
    if (!this.dsh) return false
    this.leaveDsh()
    return true
  }

  private releaseTransfer(): void {
    this.transfer?.release()
    this.transfer = undefined
  }

  private scrollTop(): void {
    if (!this.dsh) this.pageScroll.scrollEdge(Edge.Top)
  }

  private finish(message: string, ok: boolean = false, output: string = '', error: string = '', exit: number = -1): void {
    clearTimeout(this.loopTimer)
    this.loopTimer = -1
    this.loop = new ToolLoop()
    this.toolId = 0
    this.writing = false
    this.releaseTransfer()
    clearTimeout(this.nodeTimer)
    this.nodeLabel = ''
    this.nodeCenter = ''
    this.requestedDigit = ''
    clearTimeout(this.parseTimer)
    this.parseTimer = -1
    if (this.action === 3 || this.action >= 5) this.scrollTop()
    clearInterval(this.timer)
    this.timer = -1
    this.code = ''
    if (this.action === 0) this.coreReady = message.startsWith('核心自检通过')
    if (this.action === 1) this.tlsReady = message.includes('TLS 已验证')
    if (this.action === 1 && this.dns.length > 0) message += '\n' + this.dns
    if (this.action === 1) this.pageCheck = message
    this.action = -1
    this.generation++
    const request = this.dshRequest
    if (request) {
      this.dshRequest = undefined
      this.status = this.priorStatus
      this.priorStatus = ''
      const ctx = this.getUIContext().getHostContext()
      const logged = ctx && !probe.auditFiles(ctx.filesDir, ok ? 1 : 2, 20)
      if (!logged || sensitive(message) || sensitive(output) || sensitive(error)) {
        this.bridge.reply(request.id, false, '', '日志不可用或结果含敏感字段，未回传', 1)
      } else if (exit >= 0) {
        this.bridge.reply(request.id, ok, output, error, exit)
      } else {
        this.bridge.reply(request.id, ok, ok ? message : '', ok ? '' : message, ok ? 0 : 1)
      }
      return
    }
    this.status = message
  }

  private async checkNetwork(): Promise<void> {
    if (this.action >= 0 || !this.coreReady) return
    this.action = 1
    this.tlsReady = false
    this.pageCheck = ''
    this.dns = ''
    this.status = '正在检查系统域名解析…'
    const request = ++this.generation
    let diagnostic: string = ''
    try {
      const addresses = await connection.getAddressesByName('auth.openai.com')
      diagnostic = 'NetKit 地址数=' + addresses.length
    } catch (err) {
      diagnostic = 'NetKit 错误=' + (err as BusinessError).code
    }
    if (request !== this.generation) return
    this.dns = diagnostic
    this.action = -1
    this.start(1)
  }

  private confirmTurn(kind: number): void {
    const bundle = this.target
    const instruction = this.uiPrompt.trim()
    const digit = instruction.match(/^(?:请)?点(?:击|一下)?\s*(?:数字)?\s*([0-9])[。！!]?$/)
    const text = kind === 5 ? '目标应用包名：' + bundle + '\n仅操作此应用。用户指令：' + this.uiPrompt.trim() :
      kind === 3 ? '手机本地时间 ' + localMinute(new Date()) + '。files 当前为' +
        (this.useFolder ? '选择器授权目录' : '沙箱工作区') + '，terminal 仅限沙箱工作区。\n' + this.message.trim() : '请调用 files 列出本应用的 Download 目录。'
    if (!text || this.action >= 0) return
    this.getUIContext().showAlertDialog({
      title: '发送给 OpenAI？',
      message: kind === 5 ? text + '\n本次只发送包名和指令。文字点击的节点摘要另行审批。禁止输入凭据。' :
        kind === 3 ? text + '\n最多 8 步，向 OpenAI 回传工具结果，长输出截断。允许沙箱读取和新建。日历、覆盖、删除及外部目录逐次审批。请勿发送敏感信息。' + (this.autoTranslate ? '英文摘要和已回传的输出最多另用一次订阅翻译。' : '') : text + '\n仅在模型调用 files 后读取文件名。结果留在手机。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '确认发送', action: () => {
        if (kind === 5) {
          this.requestedDigit = digit ? digit[1] : ''
          this.approvedBundle = bundle
          if (this.uiQueue) {
            this.uiQueue = this.uiQueue.filter((u: PendingUi) => u.bundle !== bundle || u.instruction !== instruction)
          }
          this.uiLog = ''
          uiHost.mark(14)
        }
        this.start(kind, text)
      } }
    })
  }

  // Read-only subset of Swai PublicFileTool. No write probe or model-supplied path.
  private async listDownloads(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
    if (!ctx || probe.auditFiles(ctx.filesDir, 0) !== '') {
      this.finish('工具日志不可用，未读取文件')
      return
    }
    this.action = 5
    const ticket = ++this.generation
    this.status = 'Codex 已调用 files，正在读取应用下载目录…'
    let result = 'files 未获得目录或无法读取'
    let event = 2
    try {
      const options = new picker.DocumentSaveOptions()
      options.pickerMode = picker.DocumentPickerMode.DOWNLOAD
      const uris = await new picker.DocumentViewPicker(ctx).save(options)
      if (ticket !== this.generation || !uris || !uris[0]) return
      const path = new fileUri.FileUri(uris[0]).path
      if (!path) return
      const names = await fs.listFile(path, { listNum: 51, recursion: false })
      if (ticket !== this.generation) return
      event = 1
      result = 'Codex → files · 应用下载目录\n' +
        (names.length === 0 ? '目录为空' : names.slice(0, 50).join('\n')) +
        (names.length > 50 ? '\n仅显示前 50 项' : '')
    } catch {
      result = 'files 未获得目录或无法读取'
    } finally {
      const stopped = ticket !== this.generation
      const error: string = probe.auditFiles(ctx.filesDir, stopped ? 3 : event)
      if (!stopped) this.finish(error || result)
    }
  }

  private readReport(): void {
    const report: string = probe.report()
    const lines = report.split('\n')
    const limits = limitsText(lines[0])
    if (limits) this.quota = limits + '\n更新于 ' + new Date().toLocaleString()
    const usage = usageText(lines[1])
    if (this.action !== 19 || usage.includes('tokens')) this.usage = usage
    const summary = lines.slice(2).join('\n').trim()
    if (this.action === 3 && summary && !sensitive(summary)) {
      const text = '公开思考摘要 · ' + summary + '\n'
      this.toolOutput = (this.toolOutput + text).slice(-160000)
      this.displayInput = (this.displayInput + text).slice(0,5000)
    }
  }

  private start(kind: number, text: string = ''): void {
    this.preview = ''
    const context = this.getUIContext().getHostContext()
    if (!context || this.action >= 0) return
    let ca: string = ''
    if (kind !== 0) {
      try {
        ca = certificateManager.getCertificateStorePath({
          certType: certificateManager.CertType.CA_CERT_SYSTEM
        })
      } catch {
        this.status = '无法获取系统 CA 目录'
        return
      }
    }
    if (kind === 0) this.tlsReady = false
    if (kind !== 2) this.pageCheck = ''
    if (kind === 3) {
      if (sensitive(text)) {
        this.finish('检测到敏感字段，未发送')
        return
      }
      this.translation = ''
      this.answer = ''
      this.original = false
      this.displayInput = ''
      this.toolOutput = ''
      this.loop.begin(text)
      this.loopTimer = setTimeout(() => {
        this.stop()
        this.status = '任务达到 5 分钟，已请求停止'
      }, 300000)
    }
    const error: string = probe.start(context.filesDir, kind, ca, text)
    if (error.length > 0) {
      this.finish(error)
      return
    }
    this.action = kind === 9 ? 19 : kind === 8 ? 3 : kind === 6 ? 11 : kind === 7 ? 12 : kind
    if (kind === 3) this.scrollTop()
    this.status = kind >= 3 ? '正在等待 Codex 回复…' : kind === 0 ? '正在加载 Codex…' : (kind === 1 ? '正在验证 HTTPS…' : '正在请求官方设备码…')
    if (kind === 9) this.status = this.answer + '\n正在翻译显示内容…'
    this.timer = setInterval(() => {
      if (this.action === 2 && this.code.length === 0) {
        const prompt: string = probe.devicePrompt()
        if (prompt.length > 0) {
          this.code = prompt
          this.status = '请本人访问下方地址并输入设备码。请勿分享此码。'
        }
      }
      const result: string = probe.poll()
      if (result && kind >= 3) this.readReport()
      if (this.action === 5 && result) uiHost.mark(result.startsWith('模型请求超时') ? 15 : 16)
      if (this.action === 3 && result.startsWith('step:')) {
        this.dispatchStep(result.slice(5))
      } else if (this.action === 11 && result.startsWith('calendar:')) {
        this.approveTool(true, result.slice(9))
      } else if (this.action === 12 && result.startsWith('files:')) {
        this.approveTool(false, result.slice(6))
      } else if (this.action === 5 && result.startsWith('ui:')) {
        this.approveUi(result.slice(3))
      } else if (this.action === 4 && result === 'files:list_download') {
        clearInterval(this.timer)
        this.timer = -1
        this.listDownloads()
      } else if (result.length > 0) {
        if (kind === 9) {
          const translated = result.startsWith('Codex 回复\n') ? result.slice(9).trim() : ''
          if (translated && !sensitive(translated)) this.translation = translated
          this.finish(this.answer + (this.translation ? '' : '\n翻译不可用，已显示原文'))
          return
        }
        const translate = this.action === 3 && this.autoTranslate && result.startsWith('Codex 回复\n') &&
          /\b(?!terminal\b|files\b|calendar\b)[a-zA-Z]{3,}\b/i.test(this.displayInput) && !sensitive(this.displayInput)
        this.finish(result)
        if (translate) {
          this.answer = result
          this.start(9, this.displayInput)
          if (this.action < 0) this.status = result + '\n翻译未启动'
        }
      }
    }, 200)
  }

  private stop(): void {
    const partial = this.action === 15 && this.status.startsWith('工作区终端') ? this.status + '\n' : ''
    const warning = this.action === 15 ? '。已经保存的新文件会保留' :
      this.writing ? '。已提交的写入无法撤回，请核对结果' : ''
    if (this.toolId) this.logTool(3)
    if (this.action === 15) this.shell.stop()
    if ((this.action >= 6 && this.action <= 10) || (this.action === 13 && this.debugRead && this.toolId === 12)) {
      uiHost.mark(9)
      uiHost.stop()
    }
    probe.stop()
    this.finish(this.action === 19 ? this.answer + '\n翻译已停止' : partial + '已请求停止' + warning)
  }

  aboutToDisappear(): void {
    clearInterval(this.browserTimer)
    if (this.action >= 0) this.stop()
    this.bridge.stop()
  }

  @Builder
  codexView() {
    Scroll(this.pageScroll) {
      Column({ space: 14 }) {
        Row() {
          Text('SWAI  /  CODEX').fontSize(14).fontWeight(FontWeight.Bold).fontColor('#176857')
          Blank()
          Button('切换到 DSH').enabled(this.action < 0).height(38)
            .backgroundColor('#143B55').onClick(() => this.switchDsh())
        }.width('100%')
        Button(this.quotaOpen ? '收起额度' : 'Codex 额度与用量').width('100%')
          .onClick(() => { this.quotaOpen = !this.quotaOpen })
        if (this.quotaOpen) {
          Text(this.quota).width('100%').fontColor('#143B55')
          Text(this.usage).width('100%').fontSize(14)
        }
        if (this.mounted) {
          Text('切换保留 DSH 会话。如需停止两个引擎，请点全部停止。').fontSize(13)
          Button('全部停止').backgroundColor('#A33232').onClick(() => this.stopAll())
        }
        Text('Codex 本地核心').fontSize(30).fontWeight(FontWeight.Bold).fontColor('#152B39')
        Text('优先后台执行 · 终端、文件和日历')
          .fontSize(16).lineHeight(24).fontColor('#465E6B')
        if (this.status.startsWith('设备码 POST') && this.pageCheck.length > 0) {
          Text(this.pageCheck).fontSize(14).lineHeight(20).fontColor('#465E6B')
        }
        Text(this.status).fontSize(16).lineHeight(24).fontColor('#143B35').padding(16).width('100%')
          .backgroundColor('#E1F2EA').borderRadius(16)
        if (this.uiQueue.length > 0) {
          Text('等待空闲 · 需切到目标应用').fontSize(16).fontWeight(FontWeight.Bold)
          ForEach(this.uiQueue, (item: PendingUi) => {
            Text(item.bundle + '\n' + item.instruction).fontSize(14).width('100%')
            Row({ space: 10 }) {
              Button('现在核对').onClick(() => {
                this.target = item.bundle
                this.uiPrompt = item.instruction
                this.proposeUi()
              })
              Button('取消待办').onClick(() => {
                this.uiQueue = this.uiQueue.filter((u: PendingUi) =>
                  u.bundle !== item.bundle || u.instruction !== item.instruction)
              })
            }.enabled(this.action < 0)
          })
        }
        if (this.toolOutput) {
          if (this.translation) {
            Text('中文译文 · 仅翻译公开摘要和已回传片段，最多 5000 字').fontSize(13)
            Text(this.translation).fontSize(14).width('100%')
            Button(this.original ? '收起原文' : '展开原文').onClick(() => { this.original = !this.original })
          }
          if (this.original || !this.translation) {
            Text(this.toolOutput).fontSize(14).width('100%').fontColor('#294756')
          }
        }
        if (this.preview.length > 0) {
          Image(this.preview).width('100%').height(400).objectFit(ImageFit.Contain)
            .onComplete(() => {
              if (this.action === 10) {
                uiHost.mark(4)
                this.finish('已截取屏幕 · 仅本机预览')
              }
            })
            .onError(() => {
              if (this.action === 10) {
                this.preview = ''
                uiHost.mark(5)
                this.finish('展示 · 截图解码失败')
              }
            })
        }
        if (this.action < 0 && (this.preview.length > 0 || this.status.startsWith('控件树 ·'))) {
          Button('收起本机结果').onClick(() => {
            this.preview = ''
            this.status = '已收起，采集文件保留在手机上'
          })
        }
        if (this.code.length > 0) {
          Text(this.code).fontSize(18).fontWeight(FontWeight.Bold).lineHeight(28).fontColor('#152B39')
        }
        TextArea({ text: this.message, placeholder: '例如：列出工作区文件，按类型统计数量' }).maxLength(1000)
          .height(90).fontSize(16).backgroundColor('#FFFFFF').enabled(this.action < 0)
          .onChange((value: string) => { this.message = value })
        Text('终端 · 沙箱 workspace  /  文件 · ' + (this.useFolder ? '已授权目录' : '沙箱 workspace'))
          .fontSize(13).fontColor('#465E6B')
        Button(this.autoTranslate ? '英文自动翻译 · 已开启' : '英文自动翻译 · 已关闭')
          .enabled(this.action < 0).onClick(() => { this.autoTranslate = !this.autoTranslate })
        Button('发送消息').width('100%').height(48).enabled(this.action < 0 && this.message.trim().length > 0)
          .backgroundColor('#176857').onClick(() => this.confirmTurn(3))
        Button(this.toolsOpen ? '收起日历、文件和终端' : '日历 · 文件 · 工作区终端')
          .width('100%').height(48).backgroundColor('#143B55').enabled(this.action < 0)
          .onClick(() => { this.toolsOpen = !this.toolsOpen })
        if (this.toolsOpen) {
          Text('指令只发给所选工具，读取结果仅在手机显示。').fontSize(14)
          TextArea({ text: this.toolPrompt, placeholder: '查询今天的日程 / 列出当前目录' })
            .height(84).maxLength(900).enabled(this.action < 0)
            .onChange((v: string) => { this.toolPrompt = v })
          Row({ space: 8 }) {
            Button('调用日历').layoutWeight(1).onClick(() => this.askTool(true))
            Button('调用文件').layoutWeight(1).onClick(() => this.askTool(false))
          }.width('100%').enabled(this.action < 0)
          Text(this.useFolder ? '当前目录 · ' + this.folderName : '当前目录 · 应用沙箱 workspace').fontSize(14)
          Row({ space: 6 }) {
            if (this.folderName) {
              Button(this.useFolder ? '切回沙箱' : '使用授权目录').onClick(() => { this.useFolder = !this.useFolder })
              Button('解除目录授权').onClick(() => { this.manageFolder(true) })
            } else {
              Button('选择并持久授权目录').onClick(() => { this.manageFolder(false) })
            }
          }.enabled(this.action < 0)
          if (this.useFolder && this.folder.persisted) {
            Button(this.debugRead ? '调试只读兜底 · 已开启' : '调试只读兜底 · 关闭')
              .enabled(this.action < 0).onClick(() => { this.debugRead = !this.debugRead })
          }
          Text('本机终端 · 仅沙箱 workspace').fontSize(18).fontWeight(FontWeight.Bold)
          Text('BusyBox ash · 离线执行，限时 25 秒。工作区可新建目录和文本文件。覆盖、删除和访问授权目录请用 files 逐项审批。').fontSize(14)
          TextArea({ text: this.command }).height(110).maxLength(8192).enabled(this.action < 0)
            .onChange((v: string) => { this.command = v })
          Text('与 UI 共用任务保活 · ' + (this.keepMode === 'location' ? '模拟定位（需定位授权）' :
            this.keepMode === 'off' ? '关闭' : '模拟下载')).fontSize(14)
          Button('本机后台运行').backgroundColor('#176857').enabled(this.action < 0)
            .onClick(() => this.confirmCommand(this.command, false))
        }
        Button('请 Codex 列出应用下载目录').width('100%').height(48).enabled(this.action < 0)
          .backgroundColor('#143B55').onClick(() => this.confirmTurn(4))
        Button(this.uiVisible ? '收起 UI 工具' : 'UI 工具 · 本机无线调试').width('100%').height(46)
          .enabled(this.action < 0).backgroundColor('#176857').onClick(() => {
            this.uiVisible = !this.uiVisible
          })
        if (this.uiVisible) {
          Text('本机 127.0.0.1 · 只填无线调试端口').fontSize(14)
          Row({ space: 8 }) {
            TextInput({ text: this.port, placeholder: '端口' }).type(InputType.Number).maxLength(5)
              .layoutWeight(1).enabled(this.action < 0).onChange((v: string) => {
                this.port = v
                this.connected = false
              })
            Button(this.connected ? '已连接' : '连接').enabled(this.action < 0)
              .onClick(() => this.connectUi())
          }.width('100%')
          Text('目标包名（确认后与指令一起发送）').fontSize(14)
          TextInput({ text: this.target }).maxLength(128).enabled(this.action < 0)
            .onChange((v: string) => { this.target = v.trim() })
          Text('UI 保活 · 仅本次任务期间').fontWeight(FontWeight.Bold)
          Row({ space: 6 }) {
            Button('模拟定位').backgroundColor(this.keepMode === 'location' ? '#176857' : '#586776')
              .onClick(() => this.chooseMode('location'))
            Button('模拟下载').backgroundColor(this.keepMode === 'dataTransfer' ? '#176857' : '#586776')
              .onClick(() => this.chooseMode('dataTransfer'))
            Button('关闭').backgroundColor(this.keepMode === 'off' ? '#176857' : '#586776')
              .onClick(() => this.chooseMode('off'))
          }.enabled(this.action < 0)
          Text(this.keepMode === 'location' ? '模拟定位会申请真实定位权限并开启低功耗监听，不记录或发送位置。' :
            this.keepMode === 'off' ? '已关闭保活，切后台可能暂停。' : '模拟下载只更新保活通知，不下载文件。').fontSize(14)
          Button('后台运行设置说明').onClick(() => {
            this.getUIContext().showAlertDialog({
              title: 'Swai 后台运行',
              message: '设置中搜索「应用启动管理」，将 Swai 改为手动管理，允许后台活动。可按需允许自启动。搜索「电池优化」，选择所有应用，将 Swai 设为不允许优化。若系统没有这些选项，可直接测试。模拟定位需要位置权限。模拟下载无需定位。',
              confirm: { value: '知道了', action: () => {} }
            })
          })
          Text('每次仅一步。可请求截图、控件树、点击、滑动或输入。输入「点9」即可按文字定位。').fontSize(14)
          TextArea({ text: this.uiPrompt }).height(80).maxLength(500).enabled(this.action < 0)
            .onChange((v: string) => { this.uiPrompt = v })
          Button('留到空闲时处理').width('100%').enabled(this.action < 0)
            .onClick(() => this.deferUi())
          Button('请 Codex 调用 UI').width('100%').backgroundColor('#143B55')
            .enabled(this.action < 0 && this.uiPrompt.trim().length > 0).onClick(() => this.proposeUi())
          Row({ space: 8 }) {
            Button('本机返回键').onClick(() => this.navigationKey('back'))
            Button('本机主页键').onClick(() => this.navigationKey('home'))
          }.enabled(this.action < 0)
          Button('查看 UI 诊断').width('100%').onClick(() => {
            this.uiLog = uiHost.diagnostics() || '本次启动暂无 UI 记录'
          })
          if (this.uiLog.length > 0) {
            Text(this.uiLog).fontSize(13).width('100%').fontColor('#143B55')
          }
        }
        Button(this.diagnostics ? '收起登录与诊断' : '登录与诊断').width('100%').height(44)
          .enabled(this.action < 0).fontColor('#143B55').backgroundColor('#E6EDF2')
          .onClick(() => { this.diagnostics = !this.diagnostics })
        if (this.diagnostics) {
          Button('验证本地核心').width('100%').height(48).enabled(this.action < 0)
            .backgroundColor('#176857').onClick(() => this.start(0))
          Button('检查官方连接').width('100%').height(48).enabled(this.coreReady && this.action < 0)
            .backgroundColor('#176857').onClick(() => { this.checkNetwork() })
          Button('获取官方设备码').width('100%').height(48).enabled(this.tlsReady && this.action < 0)
            .backgroundColor('#143B55').onClick(() => this.start(2))
        }
      }.alignItems(HorizontalAlign.Start).width('100%').padding(26)
    }.width('100%').height('100%').backgroundColor('#F5F7FA')
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Web({ src: $rawfile('ash.html'), controller: this.shell.controller, incognitoMode: true })
        .width(1).height(1).opacity(0).hitTestBehavior(HitTestMode.None)
        .javaScriptAccess(true).domStorageAccess(false).fileAccess(false)
        .onlineImageAccess(false).blockNetwork(true)
      if (!this.dsh) {
        this.codexView()
        if (this.action >= 0) {
          Button('紧急停止').width('90%').height(48).margin({ bottom: 24 })
            .backgroundColor('#A33232').onClick(() => this.stop())
        }
      }
      if (this.mounted) {
        Column() {
          Row({ space: 8 }) {
            Button('返回 Codex').enabled(this.action < 0).onClick(() => { this.leaveDsh() }).backgroundColor('#176857')
            Blank()
            Text('DSH').fontWeight(FontWeight.Bold)
            Blank()
            Button('全部停止').onClick(() => this.stopAll()).backgroundColor('#A33232')
          }.width('100%').padding(10)
          if (this.dsh && this.action >= 0) {
            Text(this.status).maxLines(5).fontSize(14).padding(6)
            Button('紧急停止本次工具').backgroundColor('#A33232').onClick(() => { this.stop() })
          }
          if (this.dshPreview) {
            Image(this.dshPreview).width('100%').height(230).objectFit(ImageFit.Contain)
            Button('收起截图').onClick(() => { this.dshPreview = '' })
          }
          if (!this.ready) {
            Text(this.detail).fontSize(16).padding(12)
          }
          Web({ src: 'about:blank', controller: this.controller, incognitoMode: true })
            .width('100%').layoutWeight(1).javaScriptAccess(true).domStorageAccess(true)
            .fileAccess(false).onlineImageAccess(true)
            .onControllerAttached(() => { this.launch() })
            .onLoadIntercept((event) => {
              if (!event || !event.data.isMainFrame()) return false
              const target = event.data.getRequestUrl()
              return target !== 'about:blank' && (!this.localOrigin || !target.startsWith(this.localOrigin))
            })
            .onPageEnd((event) => {
              if (this.localOrigin.length > 0 && event && event.url.startsWith(this.localOrigin)) {
                this.ready = true
              }
            })
        }.width('100%').height('100%').backgroundColor('#F5F7FA')
          .visibility(this.dsh ? Visibility.Visible : Visibility.Hidden)
      }
    }.width('100%').height('100%')
  }
}
