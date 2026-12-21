// SPDX-License-Identifier: Apache-2.0
import probe from 'libswaiprobe.so';

@Entry
@Component
struct Index {
  @State status: string = '尚未运行'
  @State running: boolean = false
  private timer: number = -1

  private finish(message: string): void {
    clearInterval(this.timer)
    this.timer = -1
    this.running = false
    this.status = message
  }

  private start(): void {
    const context = this.getUIContext().getHostContext()
    if (!context || this.running) return
    const error: string = probe.start(context.filesDir)
    if (error.length > 0) {
      this.finish(error)
      return
    }
    this.running = true
    this.status = '等待 Codex 返回版本号…'
    this.timer = setInterval(() => {
      const result: string = probe.poll()
      if (result.length > 0) this.finish(result)
    }, 150)
  }

  aboutToDisappear(): void {
    if (this.running) {
      probe.stop()
      this.finish('已请求停止')
    }
  }

  build() {
    Column({ space: 18 }) {
      Text('SWAI   /   ARM64').fontSize(14).fontWeight(FontWeight.Bold).fontColor('#176857')
      Text('本地执行验证').fontSize(30).fontWeight(FontWeight.Bold).fontColor('#152B39')
      Text('运行内置的 codex --version。无需登录，不访问网络。')
        .fontSize(16).lineHeight(25).fontColor('#465E6B')
      Text(this.status).fontSize(17).fontColor('#143B35').padding(20).width('100%')
        .backgroundColor('#E1F2EA').borderRadius(16)
      Button('运行版本检查').width('100%').height(50).enabled(!this.running)
        .backgroundColor('#176857').onClick(() => this.start())
      Button('紧急停止').width('100%').height(50).enabled(this.running)
        .backgroundColor('#A33232').onClick(() => probe.stop())
    }.alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
      .width('100%').height('100%').padding(28).backgroundColor('#F5F7FA')
  }
}
