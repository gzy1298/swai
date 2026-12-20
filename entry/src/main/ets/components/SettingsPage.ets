/*
 * SettingsPage: HarmonyOS NEXT Full-Screen Settings Page.
 * Uses grey-surface + white-card grouping, native SymbolGlyph icons,
 * system semantic colors, and native bindMenu/Toggle controls.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

import hilog from '@ohos.hilog';
import { LengthMetrics, SymbolGlyphModifier } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import {
  AgentConfigStore,
  APP_STORAGE_REMOTE_ENABLED_COUNT,
  APP_STORAGE_REMOTE_SUMMARY_TEXT
} from '../agent/AgentConfigStore';
import { BackgroundKeepAliveManager, KeepAliveMode } from '../service/BackgroundKeepAliveManager';
import {
  CapsuleDisplayMode,
  CapsuleSizeMode,
  ThinkingCapsuleManager
} from '../window/ThinkingCapsuleManager';
import {
  DebugPhaseUiCopy,
  getDebugPhaseSummary,
  HdcDebugPhase
} from '../common/HdcDebugState';

@Component
export struct SettingsPage {
  @Prop @Watch('onSettingsOpenChange') isOpen: boolean = false;
  @Prop shellConnected: boolean = false;
  @Prop dshReady: boolean = false;
  @Prop debugPhase: HdcDebugPhase = 'checking';
  @Prop debugPort: number = 0;
  @Prop @Watch('onCurrentActivePageChange') currentActivePage: string = 'dsh'; // 'console' | 'dsh' | 'browser'
  @State private activePage: string = 'dsh';
  @State private showKeepAliveMenu: boolean = false;
  @State private showCapsuleStyleMenu: boolean = false;
  @StorageProp(APP_STORAGE_REMOTE_ENABLED_COUNT) remoteEnabledCount: number = 0;
  @StorageProp(APP_STORAGE_REMOTE_SUMMARY_TEXT) remoteSummaryText: string = '未配置 · 可添加 SSH 主机或 Android ADB';
  @StorageProp('bgKeepAliveMode') bgKeepAliveMode: KeepAliveMode = 'location';
  @StorageProp('bgKeepAliveActive') bgKeepAliveActive: boolean = false;
  @StorageProp('bgKeepAliveStatusText') bgKeepAliveStatusText: string = '准备启动';
  @StorageProp('thinkingCapsuleEnabled') thinkingCapsuleEnabled: boolean = true;
  @StorageProp('thinkingCapsuleSurface') thinkingCapsuleSurface: string = '待命就绪';
  @StorageProp('thinkingCapsuleSize') thinkingCapsuleSize: CapsuleSizeMode = 'standard';
  @StorageProp('thinkingCapsuleDisplayMode') thinkingCapsuleDisplayMode: CapsuleDisplayMode = 'pip_and_live';
  @StorageProp('appUpdateShowBadge') appUpdateShowBadge: boolean = false;

  onClose?: () => void = undefined;
  onSelectPage?: (page: 'console' | 'dsh' | 'browser') => void = undefined;
  onOpenUrl?: (url: string) => void = undefined;
  onOpenDebugGuide?: () => void = undefined;
  onOpenRemoteSsh?: () => void = undefined;
  onOpenAbout?: () => void = undefined;

  private getEffectivePhase(): HdcDebugPhase {
    return this.shellConnected ? 'connected' : this.debugPhase;
  }

  private getDebugSummary(): DebugPhaseUiCopy {
    return getDebugPhaseSummary(this.getEffectivePhase(), this.debugPort);
  }

  private getStatusDotColor(): ResourceColor {
    const phase = this.getEffectivePhase();
    if (phase === 'connected') {
      return $r('sys.color.confirm');
    }
    if (phase === 'auth_rejected') {
      return $r('sys.color.warning');
    }
    if (phase === 'checking' || phase === 'awaiting_auth') {
      return $r('sys.color.icon_emphasize');
    }
    return $r('sys.color.alert');
  }

  private getStatusTextColor(): ResourceColor {
    const phase = this.getEffectivePhase();
    if (phase === 'connected') {
      return $r('sys.color.font_secondary');
    }
    if (phase === 'auth_rejected') {
      return $r('sys.color.warning');
    }
    if (phase === 'checking' || phase === 'awaiting_auth') {
      return $r('sys.color.icon_emphasize');
    }
    return $r('sys.color.alert');
  }

  private getKeepAliveModeLabel(mode: KeepAliveMode): string {
    switch (mode) {
      case 'location':
        return '模拟定位';
      case 'dataTransfer':
        return '模拟下载';
      case 'taskKeeping':
        return '任务保持';
      case 'off':
      default:
        return '关闭';
    }
  }

  private syncRemoteDeviceState(): void {
    const store = AgentConfigStore.getInstance();
    if (!store.isLoaded()) {
      try {
        const ctx = getContext(this) as common.Context;
        store.ensureLoaded(ctx).catch(() => {});
      } catch (_err) {}
    }
  }

  private isTabletOr2in1(): boolean {
    return deviceInfo.deviceType === 'tablet' || deviceInfo.deviceType === '2in1';
  }

  aboutToAppear() {
    this.activePage = this.currentActivePage;
    this.syncRemoteDeviceState();
  }

  onCurrentActivePageChange() {
    hilog.info(0x3F00, 'SettingsPage', 'currentActivePage changed to: %{public}s', this.currentActivePage);
    this.activePage = this.currentActivePage;
  }

  onSettingsOpenChange() {
    if (this.isOpen) {
      hilog.info(0x3F00, 'SettingsPage', 'settings opened, syncing activePage=%{public}s from currentActivePage=%{public}s', this.activePage, this.currentActivePage);
      this.activePage = this.currentActivePage;
      this.syncRemoteDeviceState();
    } else {
      this.showKeepAliveMenu = false;
      this.showCapsuleStyleMenu = false;
    }
  }

  @Builder
  KeepAliveModeMenu() {
    Menu() {
      MenuItem({ content: '后台保活模式' })
        .contentFont({ size: 13, weight: FontWeight.Medium })
        .contentFontColor($r('sys.color.font_secondary'))
        .enabled(false)

      MenuItem({
        content: '模拟定位',
        symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.compass_circle'))
          .fontColor([$r('sys.color.icon_primary')]),
        symbolEndIcon: this.bgKeepAliveMode === 'location'
          ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
          : undefined
      })
        .contentFont({ size: 15 })
        .contentFontColor(this.bgKeepAliveMode === 'location' ? $r('sys.color.icon_emphasize') : $r('sys.color.font_primary'))
        .onClick(() => {
          BackgroundKeepAliveManager.getInstance().setMode('location');
          this.showKeepAliveMenu = false;
        })

      MenuItem({
        content: '模拟下载',
        symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.circle_and_arrow_down'))
          .fontColor([$r('sys.color.icon_primary')]),
        symbolEndIcon: this.bgKeepAliveMode === 'dataTransfer'
          ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
          : undefined
      })
        .contentFont({ size: 15 })
        .contentFontColor(this.bgKeepAliveMode === 'dataTransfer' ? $r('sys.color.icon_emphasize') : $r('sys.color.font_primary'))
        .onClick(() => {
          BackgroundKeepAliveManager.getInstance().setMode('dataTransfer');
          this.showKeepAliveMenu = false;
        })

      if (this.isTabletOr2in1()) {
        MenuItem({
          content: '任务保持',
          symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.lock_filled_arrow_counterclockwise'))
            .fontColor([$r('sys.color.icon_primary')]),
          symbolEndIcon: this.bgKeepAliveMode === 'taskKeeping'
            ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
            : undefined
        })
          .contentFont({ size: 15 })
          .contentFontColor(this.bgKeepAliveMode === 'taskKeeping' ? $r('sys.color.icon_emphasize') : $r('sys.color.font_primary'))
          .onClick(() => {
            BackgroundKeepAliveManager.getInstance().setMode('taskKeeping');
            this.showKeepAliveMenu = false;
          })
      }

      MenuItem({
        content: '关闭',
        symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.nosign'))
          .fontColor([$r('sys.color.icon_secondary')]),
        symbolEndIcon: this.bgKeepAliveMode === 'off'
          ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
          : undefined
      })
        .contentFont({ size: 15 })
        .contentFontColor(this.bgKeepAliveMode === 'off' ? $r('sys.color.icon_emphasize') : $r('sys.color.font_secondary'))
        .onClick(() => {
          BackgroundKeepAliveManager.getInstance().setMode('off');
          this.showKeepAliveMenu = false;
        })
    }
    .menuItemDivider({
      color: $r('sys.color.comp_divider'),
      strokeWidth: LengthMetrics.vp(0.5),
      startMargin: LengthMetrics.vp(12),
      endMargin: LengthMetrics.vp(12)
    })
    .borderRadius(20)
  }

  private getCapsuleStyleSummary(): string {
    if (this.thinkingCapsuleDisplayMode === 'live_only') {
      return '仅顶部实况窗';
    }
    if (this.thinkingCapsuleSize === 'compact') {
      return '紧凑小窗';
    }
    if (this.thinkingCapsuleSize === 'large') {
      return '大窗模式';
    }
    return '标准尺寸';
  }

  @Builder
  CapsuleStyleMenu() {
    Menu() {
      MenuItem({ content: '画中画悬浮窗尺寸' })
        .contentFont({ size: 13, weight: FontWeight.Medium })
        .contentFontColor($r('sys.color.font_secondary'))
        .enabled(false)

      MenuItem({
        content: '紧凑小窗 (320×180)',
        symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.arrow_down_right_and_arrow_up_left'))
          .fontColor([$r('sys.color.icon_primary')]),
        symbolEndIcon: (this.thinkingCapsuleDisplayMode !== 'live_only' && this.thinkingCapsuleSize === 'compact')
          ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
          : undefined
      })
        .contentFont({ size: 15 })
        .contentFontColor((this.thinkingCapsuleDisplayMode !== 'live_only' && this.thinkingCapsuleSize === 'compact')
          ? $r('sys.color.icon_emphasize') : $r('sys.color.font_primary'))
        .onClick(() => {
          ThinkingCapsuleManager.getInstance().setDisplayMode('pip_and_live');
          ThinkingCapsuleManager.getInstance().setSizeMode('compact');
          this.showCapsuleStyleMenu = false;
        })

      MenuItem({
        content: '标准舒适 (360×196 · 推荐)',
        symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.circle_filled_and_circle'))
          .fontColor([$r('sys.color.icon_primary')]),
        symbolEndIcon: (this.thinkingCapsuleDisplayMode !== 'live_only' && this.thinkingCapsuleSize === 'standard')
          ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
          : undefined
      })
        .contentFont({ size: 15 })
        .contentFontColor((this.thinkingCapsuleDisplayMode !== 'live_only' && this.thinkingCapsuleSize === 'standard')
          ? $r('sys.color.icon_emphasize') : $r('sys.color.font_primary'))
        .onClick(() => {
          ThinkingCapsuleManager.getInstance().setDisplayMode('pip_and_live');
          ThinkingCapsuleManager.getInstance().setSizeMode('standard');
          this.showCapsuleStyleMenu = false;
        })

      MenuItem({
        content: '大窗模式 (400×220)',
        symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
          .fontColor([$r('sys.color.icon_primary')]),
        symbolEndIcon: (this.thinkingCapsuleDisplayMode !== 'live_only' && this.thinkingCapsuleSize === 'large')
          ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
          : undefined
      })
        .contentFont({ size: 15 })
        .contentFontColor((this.thinkingCapsuleDisplayMode !== 'live_only' && this.thinkingCapsuleSize === 'large')
          ? $r('sys.color.icon_emphasize') : $r('sys.color.font_primary'))
        .onClick(() => {
          ThinkingCapsuleManager.getInstance().setDisplayMode('pip_and_live');
          ThinkingCapsuleManager.getInstance().setSizeMode('large');
          this.showCapsuleStyleMenu = false;
        })

      MenuItem({ content: '无遮挡模式' })
        .contentFont({ size: 13, weight: FontWeight.Medium })
        .contentFontColor($r('sys.color.font_secondary'))
        .enabled(false)

      MenuItem({
        content: '仅顶部实况窗（零画面遮挡）',
        symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.bolt_filled_on_circle'))
          .fontColor([$r('sys.color.icon_primary')]),
        symbolEndIcon: this.thinkingCapsuleDisplayMode === 'live_only'
          ? new SymbolGlyphModifier($r('sys.symbol.checkmark')).fontColor([$r('sys.color.icon_emphasize')])
          : undefined
      })
        .contentFont({ size: 15 })
        .contentFontColor(this.thinkingCapsuleDisplayMode === 'live_only'
          ? $r('sys.color.icon_emphasize') : $r('sys.color.font_primary'))
        .onClick(() => {
          ThinkingCapsuleManager.getInstance().setDisplayMode('live_only');
          this.showCapsuleStyleMenu = false;
        })
    }
    .menuItemDivider({
      color: $r('sys.color.comp_divider'),
      strokeWidth: LengthMetrics.vp(0.5),
      startMargin: LengthMetrics.vp(12),
      endMargin: LengthMetrics.vp(12)
    })
    .borderRadius(20)
  }

  build() {
    if (this.isOpen) {
      Column() {
        // 1. Standard HarmonyOS Full-Screen Top Navigation Bar
        Stack({ alignContent: Alignment.Center }) {
          Row() {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.chevron_left'))
                .fontSize(20)
                .fontColor([$r('sys.color.icon_primary')])
            }
            .width(38)
            .height(38)
            .backgroundColor(Color.Transparent)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              if (this.onClose) {
                this.onClose();
              }
            })

            Blank()
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Text('设置')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
        }
        .width('100%')
        .height(48)
        .padding({ left: 10, right: 10 })

        // 2. Scrollable Grouped Settings Content (HarmonyOS grey-surface + white-card)
        List({ space: 12 }) {
          // App Identity & Status Summary Card
          ListItem() {
            Row({ space: 14 }) {
              Image($r('app.media.startIcon'))
                .width(46)
                .height(46)
                .borderRadius(12)

              Column({ space: 4 }) {
                Text('Swai')
                  .fontSize(17)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('sys.color.font_primary'))

                Row({ space: 6 }) {
                  Circle({ width: 6, height: 6 })
                    .fill(this.getStatusDotColor())
                  Text(this.getDebugSummary().headerText)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(18)
                .fontColor([$r('sys.color.icon_tertiary')])
            }
            .width('100%')
            .padding({ left: 16, right: 14, top: 14, bottom: 14 })
            .backgroundColor($r('sys.color.comp_background_list_card'))
            .borderRadius(20)
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              if (this.onOpenDebugGuide) {
                this.onOpenDebugGuide();
              }
            })
          }

          // Section Title: Workspace Tools
          ListItem() {
            Text('工作区')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
              .padding({ left: 12, top: 4 })
          }

          // Group: Workspace Navigation Card (Terminal + Browser)
          ListItem() {
            Column() {
              Row({ space: 12 }) {
                SymbolGlyph($r('sys.symbol.doc_plaintext'))
                  .fontSize(20)
                  .fontColor([$r('sys.color.icon_emphasize')])
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_OPACITY)

                Column({ space: 2 }) {
                  Text('Shell 终端')
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)

                  Text('本地调试命令与实时终端输出')
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                SymbolGlyph($r('sys.symbol.chevron_right'))
                  .fontSize(18)
                  .fontColor([$r('sys.color.icon_tertiary')])
              }
              .width('100%')
              .constraintSize({ minHeight: 56 })
              .padding({ left: 16, right: 14, top: 10, bottom: 10 })
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.activePage = 'console';
                if (this.onSelectPage) {
                  this.onSelectPage('console');
                }
              })

              Divider()
                .color($r('sys.color.comp_divider'))
                .strokeWidth(0.5)
                .margin({ left: 48, right: 16 })

              Row({ space: 12 }) {
                SymbolGlyph($r('sys.symbol.compass_circle'))
                  .fontSize(20)
                  .fontColor([$r('sys.color.icon_emphasize')])
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_OPACITY)

                Column({ space: 2 }) {
                  Text('内置浏览器')
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)

                  Text('快捷网页访问与智能体联动浏览')
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                SymbolGlyph($r('sys.symbol.chevron_right'))
                  .fontSize(18)
                  .fontColor([$r('sys.color.icon_tertiary')])
              }
              .width('100%')
              .constraintSize({ minHeight: 56 })
              .padding({ left: 16, right: 14, top: 10, bottom: 10 })
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.activePage = 'browser';
                if (this.onSelectPage) {
                  this.onSelectPage('browser');
                }
              })
            }
            .width('100%')
            .backgroundColor($r('sys.color.comp_background_list_card'))
            .borderRadius(20)
          }

          // Section Title: System & Runtime
          ListItem() {
            Text('运行与调试')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
              .padding({ left: 12, top: 4 })
          }

          // Group: Unified System Settings Card (Debug + Keep-Alive + Thinking Capsule + SSH)
          ListItem() {
            Column() {
              // Row 1: Developer Debugging
              Row({ space: 12 }) {
                SymbolGlyph($r('sys.symbol.wrench_and_screwdriver'))
                  .fontSize(20)
                  .fontColor([$r('sys.color.icon_emphasize')])
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_OPACITY)

                Column({ space: 2 }) {
                  Text('开发者调试')
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  Text(this.getDebugSummary().subtitle)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Row({ space: 5 }) {
                  Circle({ width: 6, height: 6 })
                    .fill(this.getStatusDotColor())
                  Text(this.getDebugSummary().badgeText)
                    .fontSize(12)
                    .fontColor(this.getStatusTextColor())
                  SymbolGlyph($r('sys.symbol.chevron_right'))
                    .fontSize(18)
                    .fontColor([$r('sys.color.icon_tertiary')])
                }
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .constraintSize({ minHeight: 58 })
              .padding({ left: 16, right: 14, top: 10, bottom: 10 })
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                if (this.onOpenDebugGuide) {
                  this.onOpenDebugGuide();
                }
              })

              Divider()
                .color($r('sys.color.comp_divider'))
                .strokeWidth(0.5)
                .margin({ left: 48, right: 16 })

              // Row 2: Background Keep-Alive (ClashBox MENU pattern)
              Row({ space: 12 }) {
                SymbolGlyph($r('sys.symbol.bolt_filled_on_circle'))
                  .fontSize(20)
                  .fontColor([$r('sys.color.icon_emphasize')])
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_OPACITY)

                Column({ space: 2 }) {
                  Text('后台保活')
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)

                  Text(this.bgKeepAliveStatusText)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Row({ space: 5 }) {
                  Text(this.getKeepAliveModeLabel(this.bgKeepAliveMode))
                    .fontSize(13)
                    .fontColor($r('sys.color.font_secondary'))
                  SymbolGlyph($r('sys.symbol.arrowtriangle_down_fill'))
                    .fontSize(11)
                    .fontColor([$r('sys.color.icon_tertiary')])
                }
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .constraintSize({ minHeight: 58 })
              .padding({ left: 16, right: 16, top: 10, bottom: 10 })
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .bindMenu(this.showKeepAliveMenu, this.KeepAliveModeMenu(), {
                placement: Placement.BottomRight,
                onDisappear: () => {
                  this.showKeepAliveMenu = false;
                }
              })
              .onClick(() => {
                this.showKeepAliveMenu = true;
              })

              Divider()
                .color($r('sys.color.comp_divider'))
                .strokeWidth(0.5)
                .margin({ left: 48, right: 16 })

              // Row 3: Thinking Capsule (ClashBox toggleRowList pattern)
              Row({ space: 12 }) {
                SymbolGlyph($r('sys.symbol.circle_filled_and_circle'))
                  .fontSize(20)
                  .fontColor([$r('sys.color.icon_emphasize')])
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_OPACITY)

                Column({ space: 2 }) {
                  Text('思考胶囊')
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)

                  Text(this.thinkingCapsuleSurface)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Toggle({ type: ToggleType.Switch, isOn: this.thinkingCapsuleEnabled })
                  .selectedColor($r('sys.color.icon_emphasize'))
                  .hitTestBehavior(HitTestMode.None)
              }
              .width('100%')
              .constraintSize({ minHeight: 58 })
              .padding({ left: 16, right: 16, top: 10, bottom: 10 })
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                ThinkingCapsuleManager.getInstance().setEnabled(!this.thinkingCapsuleEnabled);
              })

              if (this.thinkingCapsuleEnabled) {
                Divider()
                  .color($r('sys.color.comp_divider'))
                  .strokeWidth(0.5)
                  .margin({ left: 48, right: 16 })

                Row({ space: 12 }) {
                  SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
                    .fontSize(18)
                    .fontColor([$r('sys.color.icon_secondary')])

                  Column({ space: 2 }) {
                    Text('悬浮窗样式与尺寸')
                      .fontSize(14)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)

                    Text('轻点悬浮窗可一键暂停 · 拖至边缘自动收起')
                      .fontSize(11)
                      .fontColor($r('sys.color.font_secondary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)

                  Row({ space: 5 }) {
                    Text(this.getCapsuleStyleSummary())
                      .fontSize(13)
                      .fontColor($r('sys.color.font_secondary'))
                    SymbolGlyph($r('sys.symbol.arrowtriangle_down_fill'))
                      .fontSize(11)
                      .fontColor([$r('sys.color.icon_tertiary')])
                  }
                  .alignItems(VerticalAlign.Center)
                }
                .width('100%')
                .constraintSize({ minHeight: 54 })
                .padding({ left: 16, right: 16, top: 8, bottom: 8 })
                .alignItems(VerticalAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .bindMenu(this.showCapsuleStyleMenu, this.CapsuleStyleMenu(), {
                  placement: Placement.BottomRight,
                  onDisappear: () => {
                    this.showCapsuleStyleMenu = false;
                  }
                })
                .onClick(() => {
                  this.showCapsuleStyleMenu = true;
                })
              }

              Divider()
                .color($r('sys.color.comp_divider'))
                .strokeWidth(0.5)
                .margin({ left: 48, right: 16 })

              // Row 4: Remote Devices (SSH & Android ADB)
              Row({ space: 12 }) {
                SymbolGlyph($r('sys.symbol.doc_plaintext'))
                  .fontSize(20)
                  .fontColor([$r('sys.color.icon_emphasize')])
                  .renderingStrategy(SymbolRenderingStrategy.MULTIPLE_OPACITY)

                Column({ space: 2 }) {
                  Text('远程设备 · SSH / ADB')
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)

                  Text(this.remoteSummaryText)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Row({ space: 5 }) {
                  Circle({ width: 6, height: 6 })
                    .fill(this.remoteEnabledCount > 0 ? $r('sys.color.confirm') : $r('sys.color.icon_tertiary'))
                  Text(this.remoteEnabledCount > 0 ? `${this.remoteEnabledCount} 台已启用` : '未启用')
                    .fontSize(12)
                    .fontColor(this.remoteEnabledCount > 0 ? $r('sys.color.font_secondary') : $r('sys.color.font_tertiary'))
                  SymbolGlyph($r('sys.symbol.chevron_right'))
                    .fontSize(18)
                    .fontColor([$r('sys.color.icon_tertiary')])
                }
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .constraintSize({ minHeight: 58 })
              .padding({ left: 16, right: 14, top: 10, bottom: 10 })
              .alignItems(VerticalAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.syncRemoteDeviceState();
                if (this.onOpenRemoteSsh) {
                  this.onOpenRemoteSsh();
                }
              })
            }
            .width('100%')
            .backgroundColor($r('sys.color.comp_background_list_card'))
            .borderRadius(20)
          }

          // Group: About Swai Card
          ListItem() {
            Row({ space: 12 }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(20)
                .fontColor([$r('sys.color.icon_secondary')])

              Text('关于 Swai')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)

              Row({ space: 6 }) {
                if (this.appUpdateShowBadge) {
                  Circle({ width: 7, height: 7 })
                    .fill($r('sys.color.alert'))
                }
                SymbolGlyph($r('sys.symbol.chevron_right'))
                  .fontSize(18)
                  .fontColor([$r('sys.color.icon_tertiary')])
              }
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .height(56)
            .padding({ left: 16, right: 14 })
            .backgroundColor($r('sys.color.comp_background_list_card'))
            .borderRadius(20)
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              if (this.onOpenAbout) {
                this.onOpenAbout();
              }
            })
          }
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 28 })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('sys.color.background_secondary'))
      .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseInOut }))
    }
  }
}
