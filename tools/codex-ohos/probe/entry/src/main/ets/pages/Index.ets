// SPDX-License-Identifier: Apache-2.0
import connection from '@ohos.net.connection';
import { BusinessError } from '@kit.BasicServicesKit';
import probe from 'libswaiprobe.so';
import certificateManager from '@ohos.security.certManager';

@Entry
@Component
struct Index {
  @State status: string = '先验证本地核心，再检查官方登录站点。'
  @State action: number = -1
  @State coreReady: boolean = false
  @State tlsReady: boolean = false
  @State pageCheck: string = ''
  @State code: string = ''
  private generation: number = 0
  private dns: string = ''
  private timer: number = -1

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

  private start(kind: number): void {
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
    const error: string = probe.start(context.filesDir, kind, ca)
    if (error.length > 0) {
      this.finish(error)
      return
    }
    this.action = kind
    this.status = kind === 0 ? '正在加载 Codex…' : (kind === 1 ? '正在验证 HTTPS…' : '正在请求官方设备码…')
    this.timer = setInterval(() => {
      if (this.action === 2 && this.code.length === 0) {
        const prompt: string = probe.devicePrompt()
        if (prompt.length > 0) {
          this.code = prompt
          this.status = '请本人访问下方地址并输入设备码。请勿分享此码。'
        }
      }
      const result: string = probe.poll()
      if (result.length > 0) this.finish(result)
    }, 200)
  }

  private stop(): void {
    probe.stop()
    this.finish('已请求停止')
  }

  aboutToDisappear(): void {
    if (this.action >= 0) this.stop()
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Text('SWAI  /  ARM64').fontSize(14).fontWeight(FontWeight.Bold).fontColor('#176857')
        Text('Codex 本地核心').fontSize(30).fontWeight(FontWeight.Bold).fontColor('#152B39')
        Text('网页检查与设备码申请分开显示。请勿分享设备码。')
          .fontSize(16).lineHeight(24).fontColor('#465E6B')
        if (this.status.startsWith('设备码 POST') && this.pageCheck.length > 0) {
          Text(this.pageCheck).fontSize(14).lineHeight(20).fontColor('#465E6B')
        }
        Text(this.status).fontSize(16).lineHeight(24).fontColor('#143B35').padding(16).width('100%')
          .backgroundColor('#E1F2EA').borderRadius(16)
        if (this.code.length > 0) {
          Text(this.code).fontSize(18).fontWeight(FontWeight.Bold).lineHeight(28).fontColor('#152B39')
        }
        Button('验证本地核心').width('100%').height(48).enabled(this.action < 0)
          .backgroundColor('#176857').onClick(() => this.start(0))
        Button('检查官方连接').width('100%').height(48).enabled(this.coreReady && this.action < 0)
          .backgroundColor('#176857').onClick(() => { this.checkNetwork() })
        Button('获取官方设备码').width('100%').height(48).enabled(this.tlsReady && this.action < 0)
          .backgroundColor('#143B55').onClick(() => this.start(2))
        Button('紧急停止').width('100%').height(48).enabled(this.action >= 0)
          .backgroundColor('#A33232').onClick(() => this.stop())
      }.alignItems(HorizontalAlign.Start).width('100%').padding(26)
    }.width('100%').height('100%').backgroundColor('#F5F7FA')
  }
}
