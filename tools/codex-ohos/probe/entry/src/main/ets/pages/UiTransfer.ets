// SPDX-License-Identifier: Apache-2.0
import { geoLocationManager } from '@kit.LocationKit'
import { abilityAccessCtrl, common, wantAgent } from '@kit.AbilityKit'
import { backgroundTaskManager } from '@kit.BackgroundTasksKit'
import { notificationManager } from '@kit.NotificationKit'
import { BusinessError } from '@kit.BasicServicesKit'
import probe from 'libswaiprobe.so'
import uiHost from 'libswaiui.so'

// One in-flight start/stop per ability. A late grant after cancellation must
// be returned before another request can use the ability-wide stop API.
export class UiTransfer {
  private static current: UiTransfer | undefined = undefined
  private context: common.UIAbilityContext
  private cancelled: boolean = false
  private active: boolean = false
  private stopping: boolean = false
  private retried: boolean = false
  private watchdog: number = -1

  private readonly terminal: boolean

  constructor(context: common.UIAbilityContext, terminal: boolean = false) {
    this.terminal = terminal
    this.context = context
  }

  static shutdown(): void {
    if (UiTransfer.current) {
      if (UiTransfer.current.terminal) probe.term('stop', '', '')
      else uiHost.stop()
      UiTransfer.current.release()
    }
  }

  private heartbeat: number = -1
  private listening: boolean = false
  private listener = (_value: geoLocationManager.Location): void => {}

  // Adapted from Swai BackgroundKeepAliveManager, scoped to one approved operation.
  private async pulse(id: number): Promise<void> {
    try {
      if (!await notificationManager.isSupportTemplate('downloadTemplate') || this.cancelled) return
      const template: notificationManager.NotificationTemplate = {
        name: 'downloadTemplate', data: {
          title: 'Swai 模拟下载保活', fileName: '本机任务进行中', progressValue: 98 + Math.floor(Date.now() / 10000) % 2
        }
      }
      const request: notificationManager.NotificationRequest = {
        id: id, notificationSlotType: notificationManager.SlotType.LIVE_VIEW, template: template,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: { typeCode: 8, title: 'Swai 模拟下载保活', text: '本机任务结束即释放' }
        }
      }
      await notificationManager.publish(request)
    } catch { uiHost.mark(26) }
  }

  async start(mode: string): Promise<string> {
    if (mode === 'off') {
      uiHost.mark(25)
      return ''
    }
    if (UiTransfer.current) return '上次后台传输尚未释放，请查看 UI 诊断'
    UiTransfer.current = this
    uiHost.mark(17)
    let phase = '通知授权'
    try {
      if (!await notificationManager.isNotificationEnabled() && !this.cancelled) {
        await notificationManager.requestEnableNotification(this.context)
      }
      if (this.cancelled) return '已取消'
      if (!await notificationManager.isNotificationEnabled()) {
        uiHost.mark(19)
        return '请在系统设置中允许 Swai 通知后重试'
      }
      if (this.cancelled) return '已取消'
      if (mode === 'location') {
        phase = '定位权限'
        const manager = abilityAccessCtrl.createAtManager()
        const grant = await manager.requestPermissionsFromUser(this.context,
          ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION'])
        if (this.cancelled) return '已取消'
        if (!grant.authResults.some((v: number) => v === 0)) {
          uiHost.mark(19)
          return '未授权定位，可切换模拟下载或关闭保活'
        }
        try {
          await manager.requestPermissionsFromUser(this.context, ['ohos.permission.LOCATION_IN_BACKGROUND'])
        } catch { uiHost.mark(27) }
        if (this.cancelled) return '已取消'
      }
      phase = '后台传输'
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: this.context.applicationInfo.name, abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 11,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      }
      const agent = await wantAgent.getWantAgent(info)
      if (this.cancelled) return '已取消'
      const lease = await backgroundTaskManager.startBackgroundRunning(this.context, [mode], agent)
      this.active = true
      uiHost.mark(18)
      if (this.cancelled) {
        this.release()
        return '已取消'
      }
      if (mode === 'location') {
        phase = '低功耗定位监听'
        const request: geoLocationManager.LocationRequest = {
          priority: geoLocationManager.LocationRequestPriority.LOW_POWER,
          timeInterval: 7200, distanceInterval: 10000, maxAccuracy: 1000
        }
        geoLocationManager.on('locationChange', request, this.listener)
        this.listening = true
        uiHost.mark(23)
      } else {
        uiHost.mark(24)
        this.pulse(lease.notificationId)
        this.heartbeat = setInterval(() => { this.pulse(lease.notificationId) }, 10000)
      }
      this.watchdog = setTimeout(() => {
        if (!this.active || this.stopping) return
        uiHost.mark(22)
        if (this.terminal) probe.term('stop', '', '')
        else uiHost.stop()
        this.release()
      }, 337000)
      return ''
    } catch (err) {
      uiHost.mark(19)
      if (this.active) this.release()
      return phase + '申请失败，系统错误码 ' + (err as BusinessError).code + '。未执行本机操作。'
    } finally {
      if (!this.active && UiTransfer.current === this) UiTransfer.current = undefined
    }
  }

  release(): void {
    this.cancelled = true
    if (!this.active || this.stopping) return
    this.stopping = true
    clearTimeout(this.watchdog)
    clearInterval(this.heartbeat)
    if (this.listening) {
      try {
        geoLocationManager.off('locationChange', this.listener)
        this.listening = false
      } catch { uiHost.mark(28) }
    }
    this.end()
  }

  private async end(): Promise<void> {
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.context)
      this.active = false
      UiTransfer.current = undefined
      uiHost.mark(20)
    } catch (err) {
      uiHost.mark(21)
      if (!this.retried) {
        this.retried = true
        setTimeout(() => this.release(), 1000)
      }
    } finally {
      this.stopping = false
    }
  }
}
