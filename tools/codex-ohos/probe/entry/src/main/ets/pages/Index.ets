// SPDX-License-Identifier: Apache-2.0
import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import connection from '@ohos.net.connection';
import { BusinessError } from '@kit.BasicServicesKit';
import webview from '@ohos.web.webview'
import dshHost from 'libswaidsh.so'
import { prepareDsh } from './DshRuntime'
import probe from 'libswaiprobe.so';
import certificateManager from '@ohos.security.certManager';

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

  @State dsh: boolean = false
  @State mounted: boolean = false
  @State ready: boolean = false
  @State detail: string = '正在准备 DSH…'
  private controller: webview.WebviewController = new webview.WebviewController()
  private browserTimer: number = -1
  private localOrigin: string = ''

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
    const text = kind === 3 ? this.message.trim() : '请调用 files 列出本应用的 Download 目录。'
    if (!text || this.action >= 0) return
    this.getUIContext().showAlertDialog({
      title: '发送给 OpenAI？',
      message: kind === 3 ? text : text + '\n仅在模型调用 files 后读取文件名。结果留在手机。',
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
      if (this.action === 4 && result === 'files:list_download') {
        clearInterval(this.timer)
        this.timer = -1
        this.listDownloads()
      } else if (result.length > 0) {
        this.finish(result)
      }
    }, 200)
  }

  private stop(): void {
    probe.stop()
    this.finish('已请求停止')
  }

  aboutToDisappear(): void {
    clearInterval(this.browserTimer)
    if (this.action >= 0) this.stop()
  }

  @Builder
  codexView() {
    Scroll() {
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
        if (this.action >= 0) {
          Button('紧急停止').width('100%').height(48)
            .backgroundColor('#A33232').onClick(() => this.stop())
        }
        if (this.status.startsWith('设备码 POST') && this.pageCheck.length > 0) {
          Text(this.pageCheck).fontSize(14).lineHeight(20).fontColor('#465E6B')
        }
        Text(this.status).fontSize(16).lineHeight(24).fontColor('#143B35').padding(16).width('100%')
          .backgroundColor('#E1F2EA').borderRadius(16)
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
    Stack() {
      if (!this.dsh) {
        this.codexView()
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
