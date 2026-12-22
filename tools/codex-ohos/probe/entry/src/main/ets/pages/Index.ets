// SPDX-License-Identifier: Apache-2.0
import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import connection from '@ohos.net.connection';
import { BusinessError } from '@kit.BasicServicesKit';
import webview from '@ohos.web.webview'
import dshHost from 'libswaidsh.so'
import { prepareDsh } from './DshRuntime'
import probe from 'libswaiprobe.so';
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

interface UiRequest {
  action: string
  x: number
  y: number
  end_x: number
  end_y: number
  text: string
}

@Entry
@Component
struct Index {
  @State status: string = '已登录可直接发送。首次使用请展开登录与诊断。'
  @State message: string = '你好，请用中文简短介绍自己。'
  @State diagnostics: boolean = false
  @State action: number = -1
  @State coreReady: boolean = false
  @State tlsReady: boolean = false
  @State pageCheck: string = ''
  @State code: string = ''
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

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext()
    if (!ctx) return
    try {
      const saved = dataPreferences.getPreferencesSync(ctx, { name: 'ui_settings' }).getSync('keep', 'location')
      if (saved === 'off' || saved === 'dataTransfer') this.keepMode = String(saved)
    } catch { this.status = '无法读取保活设置，默认模拟定位' }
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
    this.pageScroll.scrollEdge(Edge.Top)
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

  private proposeUi(): void {
    this.pageScroll.scrollEdge(Edge.Top)
    if (uiHost.state() !== 'connected') {
      this.connected = false
      this.status = '请先连接本机无线调试'
      return
    }
    if (!/^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$/.test(this.target) ||
      this.target === 'com.gzy1298.swaicodexprobe' || this.target === 'com.shuwei.shellbridge') {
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
    this.pageScroll.scrollEdge(Edge.Top)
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
    if (byLabel) spec = '读取实时树，向 OpenAI 发送包名、按钮「' + r.text +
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
    const warning = capture ? '结果仅在本机显示，采集文件保留在 /data/local/tmp。' :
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
    this.status = '请确认本次 UI 操作'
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
      this.finish(value.startsWith('ok:') ? (this.nodeLabel ? '已按「' + this.nodeLabel + '」中心 (' + this.nodeCenter + ') 提交点击。' : '') + value.slice(3) : (value || '本地回传 · 无结果'))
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
        this.finish(display)
        return
      }
      this.action = 10
      this.status = '正在解码截图…'
      this.preview = display
      this.pageScroll.scrollEdge(Edge.Top)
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
  }

  private stopAll(): void {
    if (this.action >= 0) this.stop()
    UiTransfer.shutdown()
    probe.stop()
    clearInterval(this.browserTimer)
    this.getUIContext().getHostContext()?.getApplicationContext().killAllProcesses().catch(() => {
      this.detail = '请在系统任务列表中关闭 Swai'
    })
  }

  onBackPress(): boolean {
    if (!this.dsh) return false
    this.dsh = false
    return true
  }

  private releaseTransfer(): void {
    this.transfer?.release()
    this.transfer = undefined
  }

  private finish(message: string): void {
    this.releaseTransfer()
    clearTimeout(this.nodeTimer)
    this.nodeLabel = ''
    this.nodeCenter = ''
    this.requestedDigit = ''
    clearTimeout(this.parseTimer)
    this.parseTimer = -1
    if (this.action >= 5) this.pageScroll.scrollEdge(Edge.Top)
    clearInterval(this.timer)
    this.timer = -1
    this.code = ''
    if (this.action === 0) this.coreReady = message.startsWith('核心自检通过')
    if (this.action === 1) this.tlsReady = message.includes('TLS 已验证')
    if (this.action === 1 && this.dns.length > 0) message += '\n' + this.dns
    if (this.action === 1) this.pageCheck = message
    this.action = -1
    this.generation++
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
    const digit = this.uiPrompt.trim().match(/^(?:请)?点(?:击|一下)?\s*(?:数字)?\s*([0-9])[。！!]?$/)
    const text = kind === 5 ? '目标应用包名：' + bundle + '\n仅操作此应用。用户指令：' + this.uiPrompt.trim() :
      kind === 3 ? this.message.trim() : '请调用 files 列出本应用的 Download 目录。'
    if (!text || this.action >= 0) return
    this.getUIContext().showAlertDialog({
      title: '发送给 OpenAI？',
      message: kind === 5 ? text + '\n本次只发送包名和指令。文字点击的节点摘要另行审批。禁止输入凭据。' :
        kind === 3 ? text : text + '\n仅在模型调用 files 后读取文件名。结果留在手机。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '确认发送', action: () => {
        if (kind === 5) {
          this.requestedDigit = digit ? digit[1] : ''
          this.approvedBundle = bundle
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
    const error: string = probe.start(context.filesDir, kind, ca, text)
    if (error.length > 0) {
      this.finish(error)
      return
    }
    this.action = kind
    this.status = kind >= 3 ? '正在等待 Codex 回复…' : kind === 0 ? '正在加载 Codex…' : (kind === 1 ? '正在验证 HTTPS…' : '正在请求官方设备码…')
    this.timer = setInterval(() => {
      if (this.action === 2 && this.code.length === 0) {
        const prompt: string = probe.devicePrompt()
        if (prompt.length > 0) {
          this.code = prompt
          this.status = '请本人访问下方地址并输入设备码。请勿分享此码。'
        }
      }
      const result: string = probe.poll()
      if (this.action === 5 && result) uiHost.mark(result.startsWith('模型请求超时') ? 15 : 16)
      if (this.action === 5 && result.startsWith('ui:')) {
        this.approveUi(result.slice(3))
      } else if (this.action === 4 && result === 'files:list_download') {
        clearInterval(this.timer)
        this.timer = -1
        this.listDownloads()
      } else if (result.length > 0) {
        this.finish(result)
      }
    }, 200)
  }

  private stop(): void {
    if (this.action >= 6) {
      uiHost.mark(9)
      uiHost.stop()
    }
    probe.stop()
    this.finish('已请求停止')
  }

  aboutToDisappear(): void {
    clearInterval(this.browserTimer)
    if (this.action >= 0) this.stop()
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
        if (this.mounted) {
          Text('切换保留 DSH 会话。如需停止两个引擎，请点全部停止。').fontSize(13)
          Button('全部停止').backgroundColor('#A33232').onClick(() => this.stopAll())
        }
        Text('Codex 本地核心').fontSize(30).fontWeight(FontWeight.Bold).fontColor('#152B39')
        Text('单轮对话 · 官方订阅推理 · 文件名仅在本机显示')
          .fontSize(16).lineHeight(24).fontColor('#465E6B')
        if (this.status.startsWith('设备码 POST') && this.pageCheck.length > 0) {
          Text(this.pageCheck).fontSize(14).lineHeight(20).fontColor('#465E6B')
        }
        Text(this.status).fontSize(16).lineHeight(24).fontColor('#143B35').padding(16).width('100%')
          .backgroundColor('#E1F2EA').borderRadius(16)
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
        TextArea({ text: this.message, placeholder: '输入一句话' }).maxLength(1000)
          .height(90).fontSize(16).backgroundColor('#FFFFFF').enabled(this.action < 0)
          .onChange((value: string) => { this.message = value })
        Button('发送消息').width('100%').height(48).enabled(this.action < 0 && this.message.trim().length > 0)
          .backgroundColor('#176857').onClick(() => this.confirmTurn(3))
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
            Button('返回 Codex').onClick(() => { this.dsh = false }).backgroundColor('#176857')
            Blank()
            Text('DSH').fontWeight(FontWeight.Bold)
            Blank()
            Button('全部停止').onClick(() => this.stopAll()).backgroundColor('#A33232')
          }.width('100%').padding(10)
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
