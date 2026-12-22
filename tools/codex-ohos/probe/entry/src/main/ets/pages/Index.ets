// SPDX-License-Identifier: Apache-2.0
import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import connection from '@ohos.net.connection';
import { BusinessError } from '@kit.BasicServicesKit';
import webview from '@ohos.web.webview'
import dshHost from 'libswaidsh.so'
import { prepareDsh } from './DshRuntime'
import probe from 'libswaiprobe.so';
import uiHost from 'libswaiui.so'
import { UiLayoutParser } from './UiLayoutParser'
import certificateManager from '@ohos.security.certManager';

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
    const until = Date.now() + 60000
    this.timer = setInterval(() => {
      const state: string = uiHost.state()
      if (state === 'connected') {
        this.connected = true
        this.finish('本机调试已授权 · 127.0.0.1:' + this.port)
      } else if (Date.now() > until) {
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

  private approveUi(payload: string): void {
    clearInterval(this.timer)
    this.timer = -1
    this.action = 7
    const ticket = ++this.generation
    const bundle = this.target
    let r: UiRequest
    try {
      r = JSON.parse(payload) as UiRequest
    } catch {
      this.finish('UI 参数解析失败')
      return
    }
    const xy = '(' + r.x + ', ' + r.y + ')'
    let spec = ''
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
    const decide = (allow: boolean): void => {
      if (ticket !== this.generation) return
      const error: string = uiHost.schedule(r.action, bundle, r.text, r.x, r.y, r.end_x, r.end_y, allow)
      if (error || !allow) {
        this.finish(error || '已取消')
        return
      }
      this.action = 8
      const deadline = Date.now() + 6000
      this.status = '请在 6 秒内切换到目标应用。返回 Swai 可停止。'
      this.timer = setInterval(() => {
        const value: string = uiHost.poll()
        if (value) {
          this.showUiResult(value)
        } else if (Date.now() > deadline + 45000) {
          uiHost.stop()
          this.finish('UI 执行超时，请核对目标界面')
        } else {
          const seconds = Math.ceil((deadline - Date.now()) / 1000)
          this.status = seconds > 0 ? '请切换到目标应用，剩余 ' + seconds + ' 秒' : '正在检查前台窗口并执行…'
        }
      }, 250)
    }
    this.status = 'Codex 请求执行一次 UI 操作'
    this.getUIContext().showAlertDialog({
      title: '批准本次操作？',
      message: bundle + '\n' + spec + '\n' + warning +
        '\n批准后请在 6 秒内切换到目标应用并保持全屏。禁止在登录、验证码或敏感页面操作。',
      autoCancel: false,
      primaryButton: { value: '拒绝', action: () => decide(false) },
      secondaryButton: { value: '仅此次', action: () => decide(true) }
    })
  }

  private showUiResult(value: string): void {
    if (value.startsWith('tree:')) {
      try {
        const tree = UiLayoutParser.extractTree(value.slice(5), true)
        this.finish('控件树 · ' + tree.totalVisited + ' 个节点\n' +
          UiLayoutParser.formatSummary(tree, tree.nodes, 45))
      } catch {
        this.finish('控件树解析失败')
      }
    } else if (value.startsWith('png:')) {
      const data = value.slice(4).trim()
      if (!data.startsWith('iVBORw0KGgo')) {
        this.finish('截图格式异常')
        return
      }
      this.preview = 'data:image/png;base64,' + data
      this.finish('已截取屏幕 · 仅本机预览')
    } else {
      this.finish(value.startsWith('ok:') ? value.slice(3) : value)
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

  private finish(message: string): void {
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
    const text = kind === 5 ? this.uiPrompt.trim() : kind === 3 ? this.message.trim() : '请调用 files 列出本应用的 Download 目录。'
    if (!text || this.action >= 0) return
    this.getUIContext().showAlertDialog({
      title: '发送给 OpenAI？',
      message: kind === 5 ? text + '\n只发送此指令。模型提出操作后需再次批准。禁止输入凭据。' :
        kind === 3 ? text : text + '\n仅在模型调用 files 后读取文件名。结果留在手机。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '确认发送', action: () => this.start(kind, text) }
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
    if (this.action >= 6) uiHost.stop()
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
        }
        if (this.preview.length > 0 || this.status.startsWith('控件树 ·')) {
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
          Text('目标包名（仅本机使用）').fontSize(14)
          TextInput({ text: this.target }).maxLength(128).enabled(this.action < 0)
            .onChange((v: string) => { this.target = v.trim() })
          Text('每次仅一步。可请求截图、控件树、点击、滑动或输入。坐标使用屏幕物理像素。').fontSize(14)
          TextArea({ text: this.uiPrompt }).height(80).maxLength(500).enabled(this.action < 0)
            .onChange((v: string) => { this.uiPrompt = v })
          Button('请 Codex 调用 UI').width('100%').backgroundColor('#143B55')
            .enabled(this.action < 0 && this.uiPrompt.trim().length > 0).onClick(() => this.proposeUi())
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
