/*
 * ThinkingCapsuleManager: 3-tier adaptive HarmonyOS Thinking Capsule for cross-app UI automation.
 *
 * Tier 1: @kit.LiveViewKit LiveView Island Capsule (with ProgressLayout).
 * Tier 2: @kit.ArkUI PiPWindow (VIDEO_LIVE + compact size + corner adsorption) + BuilderNode
 *         edge-to-edge Dynamic-Island glass capsule without requiring SYSTEM_FLOAT_WINDOW.
 * Tier 3: @kit.NotificationKit ongoing/completion notification fallback (tappable to return to Swai).
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import { common, Want, WantAgent, wantAgent } from '@kit.AbilityKit';
import { BuilderNode, FrameNode, NodeController, PiPWindow, typeNode, UIContext } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { liveViewManager } from '@kit.LiveViewKit';
import { notificationManager } from '@kit.NotificationKit';
import dataPreferences from '@ohos.data.preferences';
import fs from '@ohos.file.fs';
import hilog from '@ohos.hilog';
import { BridgeController } from '../common/BridgeController';
import { AiFloatOverlayManager } from './AiFloatOverlayManager';
import {
  AutomationPresenceTracker,
  classifyToolExternalAutomation,
  DEFAULT_OWN_BUNDLE
} from './AutomationPresenceTracker';

const KNOWN_APP_LABELS: Record<string, string> = {
  'com.tencent.wechat': '微信',
  'com.xingin.xhs_hos': '小红书',
  'com.ss.feishu': '飞书',
  'com.alipay.mobile.client': '支付宝',
  'com.huawei.hmos.notepad': '备忘录',
  'com.huawei.hmos.settings': '系统设置',
  'com.sankuai.hmeituan': '美团',
  'com.taobao.taobao4hmos': '淘宝',
  'com.luna.hm.music': '汽水音乐'
};

const DOMAIN: number = 0x3206;
const TAG: string = 'ThinkingCapsule';
const PREF_STORE: string = 'swshell_capsule';
const PREF_KEY_ENABLED: string = 'capsule_enabled';
const PREF_KEY_SIZE: string = 'capsule_size_mode';
const PREF_KEY_DISPLAY: string = 'capsule_display_mode';
const LIVE_VIEW_ID: number = 9051;
const NOTIFICATION_ID: number = 291;
const DONE_AUTO_DISMISS_SEC: number = 6;
const ERROR_AUTO_DISMISS_SEC: number = 8;
const SAFETY_IDLE_TIMEOUT_MS: number = 25000;
const DEFAULT_INTERACTIVE_HINT: string = '轻点可暂停/返回 · 拖至边缘收起';

export type CapsuleSizeMode = 'compact' | 'standard' | 'large';
export type CapsuleDisplayMode = 'pip_and_live' | 'live_only';

interface CapsuleDimensionSpec {
  width: number;
  height: number;
  defaultSizeType: number;
}

export interface CapsuleScreenRect {
  left: number;
  top: number;
  right: number;
  bottom: number;
}

export class CapsuleUiParams {
  badgeLabel: string = '执行中';
  headline: string = '准备执行任务';
  prevStep: string = '';
  subtext: string = DEFAULT_INTERACTIVE_HINT;
  appLabel: string = '';
  stepCount: number = 0;
  elapsedSec: number = 0;
  progressPct: number = 18;
  animTick: number = 0;
  status: string = 'running'; // 'thinking' | 'running' | 'deciding' | 'confirm' | 'done' | 'error'

  clone(): CapsuleUiParams {
    const copy = new CapsuleUiParams();
    copy.badgeLabel = this.badgeLabel;
    copy.headline = this.headline;
    copy.prevStep = this.prevStep;
    copy.subtext = this.subtext;
    copy.appLabel = this.appLabel;
    copy.stepCount = this.stepCount;
    copy.elapsedSec = this.elapsedSec;
    copy.progressPct = this.progressPct;
    copy.animTick = this.animTick;
    copy.status = this.status;
    return copy;
  }
}

function isActiveCapsuleStatus(status: string): boolean {
  return status === 'running' || status === 'thinking' || status === 'deciding' || status === 'confirm';
}

function capsuleBgColors(status: string): Array<[ResourceColor, number]> {
  if (status === 'done') {
    return [['#061D17', 0.0], ['#091311', 0.58], ['#0B261E', 1.0]];
  }
  if (status === 'error') {
    return [['#210A11', 0.0], ['#13090C', 0.58], ['#2A0E17', 1.0]];
  }
  if (status === 'confirm') {
    return [['#221606', 0.0], ['#151009', 0.58], ['#2B1B07', 1.0]];
  }
  if (status === 'thinking') {
    return [['#110E24', 0.0], ['#0D101E', 0.58], ['#171433', 1.0]];
  }
  if (status === 'deciding') {
    return [['#081829', 0.0], ['#0B1320', 0.58], ['#0C2338', 1.0]];
  }
  return [['#08141E', 0.0], ['#0B111C', 0.58], ['#0F1D2C', 1.0]];
}

function capsuleAccentColor(status: string): string {
  if (status === 'done') {
    return '#10B981';
  }
  if (status === 'error') {
    return '#F43F5E';
  }
  if (status === 'confirm') {
    return '#F59E0B';
  }
  if (status === 'thinking') {
    return '#818CF8';
  }
  if (status === 'deciding') {
    return '#38BDF8';
  }
  return '#22D3EE';
}

function capsulePillBg(status: string): string {
  if (status === 'done') {
    return '#2410B981';
  }
  if (status === 'error') {
    return '#24F43F5E';
  }
  if (status === 'confirm') {
    return '#29F59E0B';
  }
  if (status === 'thinking') {
    return '#26818CF8';
  }
  if (status === 'deciding') {
    return '#2638BDF8';
  }
  return '#2222D3EE';
}

function capsulePillColor(status: string): string {
  if (status === 'done') {
    return '#34D399';
  }
  if (status === 'error') {
    return '#FB7185';
  }
  if (status === 'confirm') {
    return '#FCD34D';
  }
  if (status === 'thinking') {
    return '#A5B4FC';
  }
  if (status === 'deciding') {
    return '#7DD3FC';
  }
  return '#67E8F9';
}

function capsuleSubtextColor(status: string): string {
  if (status === 'done') {
    return '#6EE7B7';
  }
  if (status === 'confirm') {
    return '#FDE68A';
  }
  if (status === 'error') {
    return '#FDA4AF';
  }
  return '#94A3B8';
}

function computeProgressWidth(params: CapsuleUiParams): string {
  if (params.status === 'done' || params.status === 'error' || params.status === 'confirm') {
    return '100%';
  }
  const base = Math.max(14, Math.min(92, params.progressPct));
  const shimmer = (params.animTick % 3) * 3;
  return `${Math.min(96, base + shimmer)}%`;
}

function formatMetaCounter(stepCount: number, elapsedSec: number): string {
  const stepText = stepCount > 0 ? `#${stepCount < 10 ? '0' : ''}${stepCount}` : '';
  const timeText = elapsedSec > 0 ? `${elapsedSec}s` : '';
  if (stepText.length > 0 && timeText.length > 0) {
    return `${stepText} · ${timeText}`;
  }
  if (stepText.length > 0) {
    return stepText;
  }
  if (timeText.length > 0) {
    return timeText;
  }
  return 'SWAI';
}

@Builder
function ThinkingCapsuleBuilder(params: CapsuleUiParams) {
  Stack({ alignContent: Alignment.TopStart }) {
    // Top-right soft ambient aura matching live semantic state
    Row()
      .width(180)
      .height(74)
      .borderRadius(74)
      .backgroundColor(capsulePillBg(params.status))
      .opacity(0.55)
      .position({ x: '56%', y: -32 })

    // Subtle top specular glass highlight edge
    Row()
      .width('100%')
      .height(1.5)
      .backgroundColor('#2EFFFFFF')

    Column({ space: 8 }) {
      // Top telemetry bar: breathing status indicator + semantic badge + app chip + counter
      Row({ space: 8 }) {
        if (params.status === 'done') {
          SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
            .fontSize(22)
            .fontColor([capsuleAccentColor(params.status)])
        } else if (params.status === 'error') {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle_fill'))
            .fontSize(22)
            .fontColor([capsuleAccentColor(params.status)])
        } else if (params.status === 'confirm') {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle_fill'))
            .fontSize(22)
            .fontColor([capsuleAccentColor(params.status)])
        } else if (params.status === 'deciding') {
          SymbolGlyph($r('sys.symbol.bolt_filled_on_circle'))
            .fontSize(22)
            .fontColor([capsuleAccentColor(params.status)])
        } else {
          Stack({ alignContent: Alignment.Center }) {
            Circle({ width: params.animTick % 2 === 0 ? 22 : 18, height: params.animTick % 2 === 0 ? 22 : 18 })
              .fill(capsulePillBg(params.status))
            Circle({ width: 10, height: 10 })
              .fill(capsuleAccentColor(params.status))
          }
          .width(22)
          .height(22)
        }

        Text(params.badgeLabel)
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(capsulePillColor(params.status))
          .padding({ left: 10, right: 10, top: 3, bottom: 3 })
          .backgroundColor(capsulePillBg(params.status))
          .borderRadius(9)
          .border({ width: 1, color: capsulePillBg(params.status) })

        if (params.appLabel.length > 0) {
          Text(params.appLabel)
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor('#CBD5E1')
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .backgroundColor('#12FFFFFF')
            .borderRadius(8)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }

        Blank().layoutWeight(1)

        Text(formatMetaCounter(params.stepCount, params.elapsedSec))
          .fontSize(16)
          .fontFamily('monospace')
          .fontWeight(FontWeight.Medium)
          .fontColor('#CBD5E1')
          .padding({ left: 9, right: 9, top: 3, bottom: 3 })
          .backgroundColor('#14FFFFFF')
          .borderRadius(8)
          .border({ width: 1, color: '#22FFFFFF' })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Center primary action + micro-trail of previous completed step
      Column({ space: 4 }) {
        Text(params.headline)
          .fontSize(25)
          .fontWeight(FontWeight.Bold)
          .fontColor('#F8FAFC')
          .lineHeight(32)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        if (params.prevStep.length > 0 && params.status !== 'done' && params.status !== 'error') {
          Text(`✓ ${params.prevStep}`)
            .fontSize(16)
            .fontColor('#94A3B8')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Start)

      // Bottom smooth progress bar + concise interactive hint
      Column({ space: 6 }) {
        Row() {
          Row()
            .width(computeProgressWidth(params))
            .height(5)
            .borderRadius(3)
            .backgroundColor(capsuleAccentColor(params.status))
        }
        .width('100%')
        .height(5)
        .borderRadius(3)
        .backgroundColor('#1CFFFFFF')

        Text(params.subtext)
          .fontSize(15)
          .fontColor(capsuleSubtextColor(params.status))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding({ left: 18, right: 18, top: 14, bottom: 13 })
    .justifyContent(FlexAlign.SpaceBetween)
    .alignItems(HorizontalAlign.Start)
  }
  .width('100%')
  .height('100%')
  .linearGradient({
    angle: 140,
    colors: capsuleBgColors(params.status)
  })
  .border({ width: 1, color: '#2BFFFFFF' })
  // Hide all custom capsule nodes from AAMS / `uitest dumpLayout` so status text never pollutes UI trees.
  .accessibilityLevel('no-hide-descendants')
}

class ThinkingCapsuleNodeController extends NodeController {
  private capsuleNode: BuilderNode<[CapsuleUiParams]> | null = null;
  private wrapBuilder: WrappedBuilder<[CapsuleUiParams]> = wrapBuilder(ThinkingCapsuleBuilder);
  private currentParams: CapsuleUiParams = new CapsuleUiParams();

  makeNode(uiContext: UIContext): FrameNode | null {
    if (this.capsuleNode === null) {
      this.capsuleNode = new BuilderNode<[CapsuleUiParams]>(uiContext);
      this.capsuleNode.build(this.wrapBuilder, this.currentParams.clone());
    }
    return this.capsuleNode.getFrameNode();
  }

  updateParams(next: CapsuleUiParams): void {
    this.currentParams = next.clone();
    if (this.capsuleNode !== null) {
      this.capsuleNode.update(this.currentParams.clone());
    }
  }
}

class CapsuleXComponentController extends XComponentController {
  onSurfaceCreated(surfaceId: string): void {
    hilog.debug(DOMAIN, TAG, 'Capsule XComponent surface created: %{public}s', surfaceId);
  }

  onSurfaceDestroyed(surfaceId: string): void {
    hilog.debug(DOMAIN, TAG, 'Capsule XComponent surface destroyed: %{public}s', surfaceId);
  }
}

export class ThinkingCapsuleManager {
  private static instance: ThinkingCapsuleManager = new ThinkingCapsuleManager();

  private context: common.UIAbilityContext | null = null;
  private uiContext: UIContext | null = null;
  private enabled: boolean = true;
  private sizeMode: CapsuleSizeMode = 'standard';
  private displayMode: CapsuleDisplayMode = 'pip_and_live';
  private abortRequested: boolean = false;
  private stopRequestHandler: (() => void) | null = null;
  private presenceTracker: AutomationPresenceTracker = new AutomationPresenceTracker();
  private turnActive: boolean = false;
  private activeToolDepth: number = 0;
  // True while the bridge reports a live LLM request (event 'thinking' ... 'thinking_end').
  private thinkingInFlight: boolean = false;

  private params: CapsuleUiParams = new CapsuleUiParams();
  private turnStartMs: number = 0;
  private lastActivityMs: number = 0;
  private tickerTimer: number = -1;
  private dismissTimer: number = -1;
  private dismissCountdownSec: number = 0;
  private safetyIdleTimer: number = -1;

  // Tier 1: LiveViewKit
  private liveViewSupported: boolean | null = null;
  private liveViewActive: boolean = false;
  private liveViewSequence: number = 0;
  private liveViewStopTimer: number = -1;

  // Tier 2: PiPWindow + BuilderNode
  private xComponentController: CapsuleXComponentController = new CapsuleXComponentController();
  private xComponentNode: typeNode.XComponent | null = null;
  // Primary: Dual TYPE_FLOAT overlay (fullscreen edge beam + top control capsule)
  private floatOverlay: AiFloatOverlayManager = AiFloatOverlayManager.getInstance();
  private paused: boolean = false;
  private recentSteps: string[] = [];
  private temporarilyHiddenMode: 'none' | 'capture' | 'passthrough' | 'pip' = 'none';

  // Fallback Tier 2: PiPWindow (used strictly when TYPE_FLOAT is unavailable)
  private nodeController: ThinkingCapsuleNodeController = new ThinkingCapsuleNodeController();
  private pipController: PiPWindow.PiPController | null = null;
  private pipCreating: boolean = false;
  private pipStarting: boolean = false;
  private pipActive: boolean = false;
  private pipWindowId: string = '';
  private observedOverlayRects: CapsuleScreenRect[] = [];
  private lastWrittenStateJson: string = '';
  private temporarilyHidden: boolean = false;

  // Tier 3: Ongoing / completion notification fallback
  private notificationActive: boolean = false;
  private lastNotifyMs: number = 0;

  static getInstance(): ThinkingCapsuleManager {
    return ThinkingCapsuleManager.instance;
  }

  async init(context: common.UIAbilityContext): Promise<void> {
    this.context = context;
    try {
      const store = await dataPreferences.getPreferences(context, { name: PREF_STORE });
      const saved = await store.get(PREF_KEY_ENABLED, true);
      this.enabled = saved !== false;
      const savedSize = await store.get(PREF_KEY_SIZE, 'standard');
      if (savedSize === 'compact' || savedSize === 'standard' || savedSize === 'large') {
        this.sizeMode = savedSize;
      }
      const savedDisplay = await store.get(PREF_KEY_DISPLAY, 'pip_and_live');
      if (savedDisplay === 'pip_and_live' || savedDisplay === 'live_only') {
        this.displayMode = savedDisplay;
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Failed to load capsule preference: %{public}s', JSON.stringify(err));
      this.enabled = true;
    }
    this.writePiPStateHint();
    this.syncAppStorage();
  }

  setStopRequestHandler(handler: (() => void) | null): void {
    this.stopRequestHandler = handler;
  }

  private resolveDimensionSpec(): CapsuleDimensionSpec {
    if (this.sizeMode === 'compact') {
      return { width: 320, height: 180, defaultSizeType: 1 };
    }
    if (this.sizeMode === 'large') {
      return { width: 400, height: 220, defaultSizeType: 2 };
    }
    return { width: 360, height: 196, defaultSizeType: 0 };
  }

  async setSizeMode(next: CapsuleSizeMode): Promise<void> {
    this.sizeMode = next;
    if (this.context) {
      try {
        const store = await dataPreferences.getPreferences(this.context, { name: PREF_STORE });
        await store.put(PREF_KEY_SIZE, next);
        await store.flush();
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Failed to save capsule size mode: %{public}s', JSON.stringify(err));
      }
    }
    const spec = this.resolveDimensionSpec();
    if (this.pipController) {
      if (this.pipActive || this.pipStarting) {
        try {
          this.pipController.updateContentSize(spec.width, spec.height);
        } catch (_err) {}
      } else {
        this.disposePipController();
        if (this.enabled && this.displayMode !== 'live_only' && this.uiContext) {
          await this.ensurePipController();
        }
      }
    }
    this.syncAppStorage();
  }

  async setDisplayMode(next: CapsuleDisplayMode): Promise<void> {
    this.displayMode = next;
    if (this.context) {
      try {
        const store = await dataPreferences.getPreferences(this.context, { name: PREF_STORE });
        await store.put(PREF_KEY_DISPLAY, next);
        await store.flush();
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Failed to save capsule display mode: %{public}s', JSON.stringify(err));
      }
    }
    if (next === 'live_only') {
      void this.floatOverlay.hide();
      this.setPipAutoStart(false);
      this.stopPiP();
      this.disposePipController();
    } else if (this.enabled && this.context && this.uiContext) {
      const floatOk = await this.floatOverlay.prewarm(this.context);
      if (!floatOk) {
        await this.ensurePipController();
      }
    }
    this.writePiPStateHint();
    this.syncAppStorage();
  }

  private disposePipController(): void {
    if (!this.pipController) {
      return;
    }
    try { this.pipController.off('stateChange'); } catch (_e) {}
    try { this.pipController.off('controlEvent'); } catch (_e) {}
    try { this.pipController.off('controlPanelActionEvent'); } catch (_e) {}
    try { this.pipController.off('pipWindowSizeChange'); } catch (_e) {}
    this.pipController = null;
    this.pipActive = false;
    this.pipStarting = false;
    this.pipWindowId = '';
  }

  private syncPipPlaybackControl(isPlaying: boolean): void {
    if (!this.pipController) {
      return;
    }
    try {
      this.pipController.updatePiPControlStatus(
        PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
        isPlaying ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE
      );
    } catch (_err) {
      // ignore if unsupported on ROM
    }
  }

  private handleUserStopFromPiP(): void {
    if (this.abortRequested) {
      return;
    }
    hilog.info(DOMAIN, TAG, 'User triggered emergency stop via floating overlay control');
    this.abortRequested = true;
    this.paused = false;
    this.writePiPStateHint();
    this.syncPipPlaybackControl(false);
    if (this.stopRequestHandler) {
      try {
        this.stopRequestHandler();
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'stopRequestHandler threw: %{public}s', String(err));
      }
    }
    this.onTurnError('已从悬浮窗中止任务');
  }

  private handleTogglePauseFromOverlay(): void {
    this.paused = !this.paused;
    hilog.info(DOMAIN, TAG, 'User toggled pause from float capsule: paused=%{public}s', String(this.paused));
    this.syncFloatOverlayState();
    this.syncAppStorage();
  }

  private bringSwaiToForeground(): void {
    if (!this.context) {
      return;
    }
    const bundleName = this.context.applicationInfo.name || 'com.shuwei.shellbridge';
    const want: Want = {
      bundleName: bundleName,
      abilityName: 'EntryAbility'
    };
    this.context.startAbility(want).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'bringSwaiToForeground startAbility failed: code=%{public}d msg=%{public}s; falling back to aa start',
        err?.code ?? -1, err?.message ?? String(err));
      const safeBundle = bundleName.replace(/'/g, "'\\''");
      const cmd = `aa start -b '${safeBundle}' -a EntryAbility -u 100`;
      BridgeController.getInstance().exec(cmd, '', 8).then((res) => {
        if (!res.ok) {
          hilog.warn(DOMAIN, TAG, 'bringSwaiToForeground aa start fallback failed: %{public}s',
            res.error.length > 0 ? res.error : `exit ${res.exitCode}`);
        }
      }).catch((execErr: Error) => {
        hilog.warn(DOMAIN, TAG, 'bringSwaiToForeground aa start fallback threw: %{public}s', String(execErr));
      });
    });
  }

  private getOwnBundleName(): string {
    if (this.context && this.context.applicationInfo && this.context.applicationInfo.name) {
      return this.context.applicationInfo.name;
    }
    return DEFAULT_OWN_BUNDLE;
  }

  private isOwnBundle(bundleOrApp: string): boolean {
    const clean = bundleOrApp.trim();
    if (clean.length === 0) {
      return false;
    }
    return clean === this.getOwnBundleName() || clean === DEFAULT_OWN_BUNDLE;
  }

  private syncFloatOverlayState(): void {
    const active = this.enabled && (this.presenceTracker.shouldShowFloating() || this.floatOverlay.isVisible());
    const effectiveStatus = this.paused ? 'paused' : this.params.status;
    this.floatOverlay.syncState({
      active: active,
      status: effectiveStatus,
      headline: this.paused ? '已暂停 · 点按继续' : this.params.headline,
      subtext: this.params.subtext,
      appLabel: this.params.appLabel,
      stepCount: this.params.stepCount,
      elapsedSec: this.params.elapsedSec,
      progressPct: this.params.progressPct,
      paused: this.paused,
      recentSteps: this.recentSteps
    });
  }

  async bindUIContext(context: common.UIAbilityContext, uiContext: UIContext): Promise<void> {
    this.context = context;
    this.uiContext = uiContext;
    this.floatOverlay.setCallbacks(
      () => this.handleUserStopFromPiP(),
      () => this.handleTogglePauseFromOverlay(),
      () => this.bringSwaiToForeground()
    );
    if (this.enabled && this.displayMode !== 'live_only') {
      const floatOk = await this.floatOverlay.prewarm(context);
      if (floatOk) {
        // Strict mutual exclusion: dispose PiP when dual TYPE_FLOAT is ready
        this.setPipAutoStart(false);
        this.stopPiP();
        this.disposePipController();
      } else {
        await this.ensurePipController();
      }
    }
    this.syncFloatOverlayState();
    this.syncAppStorage();
  }

  isEnabled(): boolean {
    return this.enabled;
  }

  isCapsuleVisible(): boolean {
    return this.floatOverlay.isVisible() || this.pipActive || this.pipStarting;
  }

  getPiPWindowId(): string {
    return (this.pipActive || this.pipStarting) ? this.pipWindowId : '';
  }

  private writePiPStateHint(): void {
    if (!this.context || !this.context.filesDir) {
      return;
    }
    const active = this.isCapsuleVisible();
    const boundsList: number[][] = [];
    if (active) {
      for (let i = 0; i < this.observedOverlayRects.length; i++) {
        const r = this.observedOverlayRects[i];
        boundsList.push([r.left, r.top, r.right, r.bottom]);
      }
    }
    const payload = JSON.stringify({
      active: active,
      windowId: active ? this.pipWindowId : '',
      excludeBounds: boundsList,
      abortRequested: this.abortRequested
    });
    if (payload === this.lastWrittenStateJson) {
      return;
    }
    this.lastWrittenStateJson = payload;
    const statePath = `${this.context.filesDir}/.swai_pip_state.json`;
    try {
      const f = fs.openSync(statePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, payload);
      } finally {
        fs.closeSync(f);
      }
    } catch (_err) {
      // non-fatal
    }
  }

  private refreshPiPWindowInfo(): void {
    if (!this.pipController) {
      return;
    }
    try {
      this.pipController.getPiPWindowInfo().then((info: PiPWindow.PiPWindowInfo) => {
        if (info && typeof info.windowId === 'number' && info.windowId > 0) {
          this.pipWindowId = String(info.windowId);
          hilog.info(DOMAIN, TAG, 'Captured PiP windowId=%{public}s size=%{public}dx%{public}d',
            this.pipWindowId, info.size?.width ?? 0, info.size?.height ?? 0);
          this.writePiPStateHint();
        }
      }).catch((_err: BusinessError) => {
        // Older API < 15 or transitional PiP state
      });
    } catch (_err) {
      // ignore
    }
  }

  updateObservedOverlayBounds(rects: CapsuleScreenRect[]): void {
    if (rects.length > 0) {
      const copies: CapsuleScreenRect[] = [];
      for (let i = 0; i < rects.length; i++) {
        const r = rects[i];
        copies.push({ left: r.left, top: r.top, right: r.right, bottom: r.bottom });
      }
      this.observedOverlayRects = copies;
    } else if (!this.pipActive && !this.pipStarting && !this.temporarilyHidden) {
      this.observedOverlayRects = [];
    }
    this.writePiPStateHint();
  }

  getExcludeBounds(): CapsuleScreenRect[] {
    if (!this.isCapsuleVisible()) {
      return [];
    }
    const copies: CapsuleScreenRect[] = [];
    const floatRect = this.floatOverlay.getCapsuleRectPx();
    if (floatRect !== null) {
      copies.push({
        left: floatRect.left,
        top: floatRect.top,
        right: floatRect.right,
        bottom: floatRect.bottom
      });
    }
    for (let i = 0; i < this.observedOverlayRects.length; i++) {
      const r = this.observedOverlayRects[i];
      copies.push({ left: r.left, top: r.top, right: r.right, bottom: r.bottom });
    }
    return copies;
  }

  pointHitsCapsule(x: number, y: number, pad: number = 18): boolean {
    return this.getHitCapsuleRect(x, y, pad) !== null;
  }

  getHitCapsuleRect(x: number, y: number, pad: number = 18): CapsuleScreenRect | null {
    const rects = this.getExcludeBounds();
    for (let i = 0; i < rects.length; i++) {
      const r = rects[i];
      if (x >= r.left - pad && x <= r.right + pad && y >= r.top - pad && y <= r.bottom + pad) {
        return { left: r.left, top: r.top, right: r.right, bottom: r.bottom };
      }
    }
    return null;
  }

  async temporaryHideForAction(reason: string): Promise<boolean> {
    // Primary path: Dual TYPE_FLOAT overlay works seamlessly in background
    if (this.floatOverlay.isVisible()) {
      const lower = reason.toLowerCase();
      const isCaptureOrOcr = lower.includes('capture') || lower.includes('ocr') ||
        lower.includes('screencap') || lower.includes('snapshot');
      this.temporarilyHidden = true;
      if (isCaptureOrOcr) {
        this.temporarilyHiddenMode = 'capture';
        hilog.debug(DOMAIN, TAG, 'Hiding dual TYPE_FLOAT overlay via opacity(0) for %{public}s', reason);
        await this.floatOverlay.setCaptureHidden(true);
      } else {
        this.temporarilyHiddenMode = 'passthrough';
        hilog.debug(DOMAIN, TAG, 'Setting float capsule pass-through for %{public}s', reason);
        await this.floatOverlay.setPassThrough(true);
      }
      return true;
    }

    // Fallback path: legacy PiPWindow
    if (!this.pipActive && !this.pipStarting) {
      return false;
    }
    // HarmonyOS NEXT forbids calling startPiP() while the app is in background;
    // stopping PiP in background would prevent it from ever restoring.
    if (this.presenceTracker.isInBackground()) {
      return false;
    }
    this.temporarilyHidden = true;
    this.temporarilyHiddenMode = 'pip';
    hilog.debug(DOMAIN, TAG, 'Temporarily hiding PiP capsule for %{public}s', reason);
    this.stopPiP();
    await new Promise<void>((resolve) => setTimeout(resolve, 220));
    return true;
  }

  restoreAfterTemporaryHide(): void {
    if (!this.temporarilyHidden) {
      return;
    }
    const mode = this.temporarilyHiddenMode;
    this.temporarilyHidden = false;
    this.temporarilyHiddenMode = 'none';
    if (mode === 'capture') {
      void this.floatOverlay.setCaptureHidden(false);
      return;
    }
    if (mode === 'passthrough') {
      void this.floatOverlay.setPassThrough(false);
      return;
    }
    if (this.enabled && this.presenceTracker.shouldShowFloating() && !this.floatOverlay.isAvailable()) {
      void this.ensurePiPStarted();
    }
  }

  async setEnabled(next: boolean): Promise<void> {
    this.enabled = next;
    if (this.context) {
      try {
        const store = await dataPreferences.getPreferences(this.context, { name: PREF_STORE });
        await store.put(PREF_KEY_ENABLED, next);
        await store.flush();
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Failed to save capsule preference: %{public}s', JSON.stringify(err));
      }
    }

    if (!next) {
      this.turnActive = false;
      this.presenceTracker.onTurnEnd();
      this.activeToolDepth = 0;
      this.clearAllTimers();
      await this.stopAllSurfaces();
    } else if (this.context && this.uiContext) {
      const floatOk = this.displayMode !== 'live_only' ? await this.floatOverlay.prewarm(this.context) : false;
      if (!floatOk) {
        await this.ensurePipController();
      }
    }
    this.syncAppStorage();
  }

  prepareForExternalApp(bundleOrApp: string): void {
    if (!this.enabled) {
      return;
    }
    if (this.isOwnBundle(bundleOrApp)) {
      this.onReturningToSelfApp();
      return;
    }
    this.clearDismissTimer();
    this.clearSafetyIdleTimer();
    this.clearLiveViewStopTimer();
    this.abortRequested = false;
    this.turnActive = true;

    const now = Date.now();
    this.presenceTracker.onExternalLaunchRequested(now);
    if (this.turnStartMs === 0 || !isActiveCapsuleStatus(this.params.status) || now - this.lastActivityMs > 45000) {
      this.turnStartMs = now;
      this.params.stepCount = 0;
      this.params.elapsedSec = 0;
      this.params.prevStep = '';
      this.params.progressPct = 16;
      this.recentSteps = [];
      this.paused = false;
    }
    this.lastActivityMs = now;

    const appLabel = this.resolveAppLabel(bundleOrApp);
    this.params.appLabel = appLabel;
    this.params.status = 'running';
    this.params.badgeLabel = '执行中';
    this.params.headline = appLabel.length > 0 ? `正在打开 ${appLabel}` : '正在切换目标应用';
    this.params.subtext = DEFAULT_INTERACTIVE_HINT;
    this.nodeController.updateParams(this.params);
    this.writePiPStateHint();
    this.syncPipPlaybackControl(true);

    this.setPipAutoStart(this.displayMode !== 'live_only' && !this.floatOverlay.isAvailable());
    this.syncFloatOverlayState();
    // Show floating overlay immediately ONLY if Swai is already in background (e.g. switching
    // from one external app to another). When Swai is still in foreground, onAppBackground()
    // will present the prewarmed overlay right as the external app covers Swai.
    if (this.presenceTracker.shouldShowFloating(now)) {
      this.startTicker();
      this.syncSurfaces(true);
    }
    this.syncAppStorage();
  }

  onExternalLaunchFailed(): void {
    this.presenceTracker.onExternalLaunchFailed();
    if (!this.presenceTracker.shouldShowFloating()) {
      this.setPipAutoStart(false);
      if (!this.presenceTracker.isInBackground()) {
        void this.stopAllSurfaces();
      }
    }
    this.syncAppStorage();
  }

  onReturningToSelfApp(): void {
    this.presenceTracker.onReturningToSelfApp();
    this.clearDismissTimer();
    this.clearLiveViewStopTimer();
    this.stopTicker();
    this.setPipAutoStart(false);
    void this.stopAllSurfaces();
  }

  private pushStepTrail(nextHeadline: string): void {
    const cleanNext = nextHeadline.trim();
    if (cleanNext.length > 0 && cleanNext !== '正在理解任务需求' && cleanNext !== '准备执行任务') {
      const clipped = cleanNext.length > 26 ? `${cleanNext.slice(0, 26)}…` : cleanNext;
      if (this.recentSteps.length === 0 || this.recentSteps[0] !== clipped) {
        this.recentSteps = [clipped].concat(this.recentSteps).slice(0, 4);
      }
    }
    const prev = this.params.headline.trim();
    if (prev.length > 0 && prev !== nextHeadline &&
      prev !== '正在理解任务需求' && prev !== '准备执行任务' &&
      !prev.startsWith('正在分析界面')) {
      this.params.prevStep = prev.length > 22 ? `${prev.slice(0, 22)}…` : prev;
    }
  }

  private bumpProgress(): void {
    // Asymptotic smooth progress (16% -> 92%) as steps advance
    const next = Math.round(16 + 76 * (1 - Math.exp(-0.22 * Math.max(1, this.params.stepCount))));
    this.params.progressPct = Math.max(this.params.progressPct, Math.min(92, next));
  }

  onCapsuleEvent(argsJson: string): void {
    let eventName = '';
    let summary = '';
    let errMsg = '';
    let stepText = '';
    let prevText = '';
    let appRaw = '';
    try {
      const parsed = JSON.parse(argsJson || '{}') as Record<string, Object>;
      if (typeof parsed['event'] === 'string') {
        eventName = parsed['event'] as string;
      }
      if (typeof parsed['summary'] === 'string') {
        summary = parsed['summary'] as string;
      }
      if (typeof parsed['error'] === 'string') {
        errMsg = parsed['error'] as string;
      }
      if (typeof parsed['step'] === 'string') {
        stepText = parsed['step'] as string;
      }
      if (typeof parsed['prev'] === 'string') {
        prevText = parsed['prev'] as string;
      }
      if (typeof parsed['app'] === 'string') {
        appRaw = parsed['app'] as string;
      }
    } catch (_err) {
      return;
    }

    if (eventName === 'turn_start') {
      this.onTurnStart();
    } else if (eventName === 'thinking') {
      this.onAgentThinking();
    } else if (eventName === 'thinking_end') {
      this.onAgentThinkingEnd();
    } else if (eventName === 'turn_done') {
      this.onTurnComplete(summary);
    } else if (eventName === 'turn_error') {
      this.onTurnError(errMsg);
    } else if (eventName === 'script_step') {
      this.onScriptStep(stepText || summary, prevText, appRaw);
    } else if (eventName === 'fast_judge') {
      this.onFastJudge(summary || stepText);
    } else if (eventName === 'confirm_required') {
      this.onConfirmRequired(summary || stepText);
    }
  }

  onScriptStep(stepText: string, prevText: string = '', appBundle: string = ''): void {
    if (!this.enabled) {
      return;
    }
    if (this.isOwnBundle(appBundle)) {
      this.onReturningToSelfApp();
      return;
    }
    const cleanStep = stepText.replace(/\s+/g, ' ').trim();
    if (cleanStep.length === 0) {
      return;
    }
    const now = Date.now();
    this.clearDismissTimer();
    this.clearSafetyIdleTimer();
    this.lastActivityMs = now;
    this.turnActive = true;
    this.presenceTracker.onExternalAction(now);
    if (appBundle.trim().length > 0) {
      const lbl = this.resolveAppLabel(appBundle);
      if (lbl.length > 0) {
        this.params.appLabel = lbl;
      }
    }
    if (prevText.trim().length > 0) {
      const p = prevText.trim();
      this.params.prevStep = p.length > 22 ? `${p.slice(0, 22)}…` : p;
    } else {
      this.pushStepTrail(cleanStep);
    }
    this.params.stepCount += 1;
    this.bumpProgress();
    this.params.status = 'running';
    this.params.badgeLabel = '脚本执行';
    this.params.headline = cleanStep;
    this.params.subtext = DEFAULT_INTERACTIVE_HINT;
    this.nodeController.updateParams(this.params);
    this.syncPipPlaybackControl(true);
    if (this.presenceTracker.shouldShowFloating(now)) {
      this.startTicker();
      this.syncSurfaces(false);
    }
    this.syncAppStorage();
  }

  onFastJudge(summary: string): void {
    if (!this.enabled) {
      return;
    }
    const clean = summary.replace(/\s+/g, ' ').trim();
    const now = Date.now();
    this.clearSafetyIdleTimer();
    this.lastActivityMs = now;
    this.presenceTracker.onExternalAction(now);
    this.params.status = 'deciding';
    this.params.badgeLabel = '快速判断';
    this.params.headline = clean.length > 0 ? clean : '正在快速判断当前页面状态';
    this.params.subtext = 'System One 毫秒级分支判定中';
    this.nodeController.updateParams(this.params);
    if (this.presenceTracker.shouldShowFloating(now)) {
      this.syncSurfaces(false);
    }
    this.syncAppStorage();
  }

  onConfirmRequired(summary: string): void {
    if (!this.enabled) {
      return;
    }
    const clean = summary.replace(/\s+/g, ' ').trim();
    const now = Date.now();
    this.clearDismissTimer();
    this.clearSafetyIdleTimer();
    this.lastActivityMs = now;
    this.params.status = 'confirm';
    this.params.badgeLabel = '待你确认';
    this.params.headline = clean.length > 0 ? clean : '涉及敏感操作，请确认后继续';
    this.params.subtext = '轻点悬浮窗返回 Swai 确认操作';
    this.params.progressPct = 100;
    this.nodeController.updateParams(this.params);
    this.syncPipPlaybackControl(false);
    if (this.presenceTracker.shouldShowFloating(now)) {
      this.syncSurfaces(true);
    }
    this.syncAppStorage();
  }

  onTurnStart(): void {
    if (!this.enabled) {
      return;
    }
    this.clearDismissTimer();
    this.clearSafetyIdleTimer();
    this.clearLiveViewStopTimer();
    this.abortRequested = false;
    this.presenceTracker.onTurnStart();

    const now = Date.now();
    this.turnActive = true;
    this.turnStartMs = now;
    this.lastActivityMs = now;
    this.params.status = 'thinking';
    this.params.badgeLabel = '思考中';
    this.params.stepCount = 0;
    this.params.elapsedSec = 0;
    this.params.progressPct = 14;
    this.params.prevStep = '';
    this.params.appLabel = '';
    this.params.headline = '正在理解任务需求';
    this.params.subtext = DEFAULT_INTERACTIVE_HINT;
    this.recentSteps = [];
    this.paused = false;
    this.nodeController.updateParams(this.params);
    this.setPipAutoStart(false);
    if (this.floatOverlay.isVisible() || this.pipActive || this.pipStarting || this.liveViewActive || this.notificationActive) {
      void this.stopAllSurfaces();
    } else {
      this.syncFloatOverlayState();
      this.writePiPStateHint();
    }
    this.syncPipPlaybackControl(false);
    this.syncAppStorage();
  }

  onAgentThinking(): void {
    if (!this.enabled) {
      return;
    }
    // A live model request is the authoritative "still working" signal: the idle-done
    // countdown must not run while it is in flight, even if no output is streaming.
    this.thinkingInFlight = true;
    this.clearSafetyIdleTimer();
    if (!this.turnActive || this.activeToolDepth > 0) {
      return;
    }
    const now = Date.now();
    this.lastActivityMs = now;
    this.params.status = 'thinking';
    this.params.badgeLabel = '思考中';
    this.params.headline = this.params.stepCount > 0 ? '正在分析界面并规划下一步' : '正在规划执行步骤';
    this.params.subtext = DEFAULT_INTERACTIVE_HINT;
    this.nodeController.updateParams(this.params);
    if (this.presenceTracker.shouldShowFloating(now)) {
      this.syncSurfaces(false);
    }
    this.syncAppStorage();
  }

  onAgentThinkingEnd(): void {
    this.thinkingInFlight = false;
    if (!this.enabled || !this.turnActive || this.activeToolDepth > 0) {
      return;
    }
    this.lastActivityMs = Date.now();
    this.scheduleSafetyIdleDone();
  }

  onToolStart(toolName: string, argsJson: string): void {
    if (!this.enabled) {
      return;
    }
    const now = Date.now();
    const signal = classifyToolExternalAutomation(toolName, argsJson, this.getOwnBundleName());
    // A running tool means the model stream that produced it has already ended.
    this.thinkingInFlight = false;
    this.clearDismissTimer();
    this.clearSafetyIdleTimer();
    this.clearLiveViewStopTimer();

    if (signal.kind === 'return_self') {
      if (this.turnActive) {
        this.activeToolDepth += 1;
        this.lastActivityMs = now;
      }
      this.onReturningToSelfApp();
      return;
    }

    let armedExternal = false;
    if (signal.kind === 'start_external') {
      this.presenceTracker.onExternalLaunchRequested(now);
      armedExternal = true;
    } else if (signal.kind === 'external_action') {
      armedExternal = this.presenceTracker.onExternalAction(now);
    }

    if (!this.turnActive) {
      // Only genuinely active external-app operations may implicitly start a capsule turn when
      // no explicit turn_start arrived; internal/foreground tool calls must not wake the overlay.
      if (!armedExternal) {
        return;
      }
      this.turnActive = true;
      this.abortRequested = false;
      this.turnStartMs = now;
      this.params.stepCount = 0;
      this.params.elapsedSec = 0;
      this.params.prevStep = '';
      this.params.progressPct = 16;
      this.recentSteps = [];
      this.paused = false;
      this.params.appLabel = '';
    } else if (this.turnStartMs === 0 || now - this.lastActivityMs > 45000) {
      this.turnStartMs = now;
      this.params.stepCount = 0;
      this.params.elapsedSec = 0;
      this.params.prevStep = '';
      this.params.progressPct = 16;
    }
    this.activeToolDepth += 1;
    this.lastActivityMs = now;

    if (signal.targetBundle.length > 0 && !this.isOwnBundle(signal.targetBundle)) {
      const lbl = this.resolveAppLabel(signal.targetBundle);
      if (lbl.length > 0) {
        this.params.appLabel = lbl;
      }
    }

    const stepDesc = this.formatToolStep(toolName, argsJson);
    this.pushStepTrail(stepDesc);
    this.params.stepCount += 1;
    this.bumpProgress();
    if (toolName === 'jev_decide') {
      this.params.status = 'deciding';
      this.params.badgeLabel = '快速判断';
    } else if (toolName === 'offline_code' || toolName === 'run_code') {
      this.params.status = 'running';
      this.params.badgeLabel = '脚本执行';
    } else {
      this.params.status = 'running';
      this.params.badgeLabel = '执行中';
    }
    this.params.headline = stepDesc;
    this.params.subtext = DEFAULT_INTERACTIVE_HINT;
    this.nodeController.updateParams(this.params);
    this.syncPipPlaybackControl(true);

    if (signal.kind === 'start_external' && !this.presenceTracker.isInBackground()) {
      this.setPipAutoStart(this.displayMode !== 'live_only' && !this.floatOverlay.isAvailable());
      this.syncFloatOverlayState();
    } else if (this.presenceTracker.shouldShowFloating(now)) {
      this.setPipAutoStart(this.displayMode !== 'live_only' && !this.floatOverlay.isAvailable());
      this.startTicker();
      this.syncSurfaces(false);
    }
    this.syncAppStorage();
  }

  onToolFinish(toolName: string, argsJson: string, isError: boolean): void {
    if (!this.enabled || !this.turnActive) {
      return;
    }
    if (this.activeToolDepth > 0) {
      this.activeToolDepth -= 1;
    }
    this.thinkingInFlight = false;
    const now = Date.now();
    this.lastActivityMs = now;
    if (isError) {
      const signal = classifyToolExternalAutomation(toolName, argsJson, this.getOwnBundleName());
      if (signal.kind === 'start_external' && !this.presenceTracker.isInBackground()) {
        this.onExternalLaunchFailed();
      } else if (this.turnActive) {
        const baseDesc = this.formatToolStep(toolName, argsJson);
        this.params.status = 'running';
        this.params.badgeLabel = '重试中';
        this.params.headline = `${baseDesc} · 调整中`;
        this.nodeController.updateParams(this.params);
        if (this.presenceTracker.shouldShowFloating(now)) {
          this.syncSurfaces(false);
        }
      }
    }
    this.scheduleSafetyIdleDone();
    this.syncAppStorage();
  }

  onTurnComplete(summary: string): void {
    if (!this.enabled) {
      this.turnActive = false;
      this.presenceTracker.onTurnEnd();
      this.activeToolDepth = 0;
      return;
    }
    const hadActiveExternalSurface = this.presenceTracker.shouldShowFloating() ||
      this.floatOverlay.isVisible() || this.pipActive || this.liveViewActive || this.notificationActive;
    const isInBackground = this.presenceTracker.isInBackground();

    this.clearSafetyIdleTimer();
    this.stopTicker();
    this.turnActive = false;
    this.presenceTracker.onTurnEnd();
    this.activeToolDepth = 0;
    this.thinkingInFlight = false;
    this.setPipAutoStart(false);

    if (this.turnStartMs > 0) {
      this.params.elapsedSec = Math.max(this.params.elapsedSec, Math.floor((Date.now() - this.turnStartMs) / 1000));
    }
    const cleanSummary = summary.trim();
    this.params.status = 'done';
    this.params.badgeLabel = '已完成';
    this.params.headline = cleanSummary.length > 0 ? `✓ ${cleanSummary}` : '✓ 任务已执行完成';
    this.paused = false;
    this.nodeController.updateParams(this.params);
    this.syncFloatOverlayState();

    if (!isInBackground || !hadActiveExternalSurface) {
      void this.stopAllSurfaces();
      this.syncAppStorage();
      return;
    }

    hilog.info(DOMAIN, TAG, 'ThinkingCapsule turn complete: %{public}s', this.params.headline);
    this.updateLiveViewSurface().then(() => {
      this.scheduleLiveViewStop(3000);
    });
    this.publishCompletionNotification(false, '');
    this.startAutoDismissCountdown(DONE_AUTO_DISMISS_SEC);
    this.syncAppStorage();
  }

  onTurnError(reason: string): void {
    if (!this.enabled) {
      this.turnActive = false;
      this.presenceTracker.onTurnEnd();
      this.activeToolDepth = 0;
      return;
    }
    const hadActiveExternalSurface = this.presenceTracker.shouldShowFloating() ||
      this.floatOverlay.isVisible() || this.pipActive || this.liveViewActive || this.notificationActive;
    const isInBackground = this.presenceTracker.isInBackground();

    this.clearSafetyIdleTimer();
    this.stopTicker();
    this.turnActive = false;
    this.presenceTracker.onTurnEnd();
    this.activeToolDepth = 0;
    this.thinkingInFlight = false;
    this.setPipAutoStart(false);

    const shortErr = reason.replace(/\s+/g, ' ').trim();
    const clipped = shortErr.length > 28 ? `${shortErr.slice(0, 28)}…` : shortErr;
    this.params.status = 'error';
    this.params.badgeLabel = '已中断';
    this.params.headline = clipped.length > 0 ? `执行中断: ${clipped}` : '任务执行已中断';
    this.paused = false;
    this.nodeController.updateParams(this.params);
    this.syncFloatOverlayState();

    if (!isInBackground || !hadActiveExternalSurface) {
      void this.stopAllSurfaces();
      this.syncAppStorage();
      return;
    }

    this.stopLiveViewSurface();
    this.publishCompletionNotification(true, clipped);
    this.startAutoDismissCountdown(ERROR_AUTO_DISMISS_SEC);
    this.syncAppStorage();
  }

  onAppForeground(): void {
    // Returning to Swai immediately exits external-app automation mode so subsequently
    // leaving Swai will NOT resurrect the floating overlay unless a new external operation starts.
    this.presenceTracker.onAppForeground();
    this.clearDismissTimer();
    this.clearLiveViewStopTimer();
    this.setPipAutoStart(false);
    this.paused = false;
    this.stopTicker();

    if (this.floatOverlay.isVisible()) {
      void this.floatOverlay.hide();
    }
    if (this.pipActive || this.pipStarting) {
      this.stopPiP();
    }
    this.stopLiveViewSurface();
    this.cancelNotificationFallback();
    this.syncFloatOverlayState();
    this.writePiPStateHint();
    this.syncAppStorage();
  }

  onAppBackground(): void {
    const now = Date.now();
    const shouldShow = this.presenceTracker.onAppBackground(now);
    if (!this.enabled) {
      return;
    }
    // Only show floating overlay / edge beam in background when cross-app UI automation is active.
    if (shouldShow) {
      if (!isActiveCapsuleStatus(this.params.status)) {
        this.params.status = 'running';
        this.params.badgeLabel = '执行中';
      }
      if (this.params.headline.length === 0) {
        this.params.headline = '后台继续执行任务';
      }
      this.params.subtext = this.params.status === 'confirm'
        ? '轻点悬浮窗返回 Swai 确认操作'
        : DEFAULT_INTERACTIVE_HINT;
      this.nodeController.updateParams(this.params);
      this.setPipAutoStart(this.displayMode !== 'live_only' && !this.floatOverlay.isAvailable());
      this.startTicker();
      this.syncSurfaces(true);
    }
    this.syncAppStorage();
  }

  async destroy(): Promise<void> {
    this.clearAllTimers();
    this.turnActive = false;
    this.presenceTracker.reset();
    this.activeToolDepth = 0;
    this.paused = false;
    await this.stopAllSurfaces();
    await this.floatOverlay.destroy();
    this.disposePipController();
    this.xComponentNode = null;
    this.uiContext = null;
    this.syncAppStorage();
  }

  private async ensurePipController(): Promise<void> {
    if (!this.enabled || this.displayMode === 'live_only' || !this.context || !this.uiContext) {
      return;
    }
    if (this.pipController !== null || this.pipCreating) {
      return;
    }
    let pipEnabled = false;
    try {
      pipEnabled = PiPWindow.isPiPEnabled();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'PiPWindow.isPiPEnabled failed: %{public}s', JSON.stringify(err));
      return;
    }
    if (!pipEnabled) {
      hilog.info(DOMAIN, TAG, 'PiPWindow is not enabled on this device');
      return;
    }

    this.pipCreating = true;
    try {
      if (this.xComponentNode === null) {
        this.xComponentNode = typeNode.createNode(this.uiContext, 'XComponent', {
          type: XComponentType.SURFACE,
          controller: this.xComponentController
        });
        try {
          this.xComponentNode.attribute.accessibilityLevel('no-hide-descendants');
        } catch (_accErr) {
          // ignore if unsupported on older ROM
        }
      }
      const spec = this.resolveDimensionSpec();
      const config: PiPWindow.PiPConfiguration = {
        context: this.context,
        componentController: this.xComponentController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_LIVE,
        contentWidth: spec.width,
        contentHeight: spec.height,
        defaultWindowSizeType: spec.defaultSizeType,
        cornerAdsorptionEnabled: true,
        controlGroups: [PiPWindow.VideoLiveControlGroup.VIDEO_PLAY_PAUSE],
        customUIController: this.nodeController
      };
      const controller = await PiPWindow.create(config, this.xComponentNode);
      this.pipController = controller;
      this.setPipAutoStart(this.presenceTracker.isExternalAppActive() && !this.floatOverlay.isAvailable());
      controller.on('stateChange', (state: PiPWindow.PiPState, reason: string) => {
        hilog.info(DOMAIN, TAG, 'PiP stateChange=%{public}d reason=%{public}s', state, reason);
        if (state === PiPWindow.PiPState.ABOUT_TO_START) {
          this.pipStarting = true;
          this.writePiPStateHint();
        } else if (state === PiPWindow.PiPState.STARTED) {
          this.pipStarting = false;
          this.pipActive = true;
          this.syncPipPlaybackControl(this.presenceTracker.isExternalAppActive());
          this.refreshPiPWindowInfo();
          this.writePiPStateHint();
        } else if (
          state === PiPWindow.PiPState.STOPPED ||
          state === PiPWindow.PiPState.ABOUT_TO_STOP ||
          state === PiPWindow.PiPState.ERROR
        ) {
          this.pipStarting = false;
          this.pipActive = false;
          this.pipWindowId = '';
          if (state === PiPWindow.PiPState.STOPPED && !this.temporarilyHidden) {
            this.observedOverlayRects = [];
            this.clearDismissTimer();
            this.stopTicker();
          }
          this.writePiPStateHint();
        }
        this.syncAppStorage();
      });
      try {
        controller.on('controlEvent', (control: PiPWindow.ControlEventParam) => {
          if (control && control.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
            if (control.status === PiPWindow.PiPControlStatus.PAUSE) {
              this.handleUserStopFromPiP();
            } else if (control.status === PiPWindow.PiPControlStatus.PLAY && !this.turnActive) {
              this.syncPipPlaybackControl(false);
            }
          }
        });
      } catch (_ctrlErr) {
        // Fallback for ROMs supporting only controlPanelActionEvent
      }
      try {
        controller.on('controlPanelActionEvent', (event: PiPWindow.PiPActionEventType, status?: number) => {
          if (event === 'playbackStateChanged' && status === 0) {
            this.handleUserStopFromPiP();
          }
        });
      } catch (_panelErr) {
        // ignore
      }
      try {
        controller.on('pipWindowSizeChange', (_size: PiPWindow.PiPWindowSize) => {
          this.refreshPiPWindowInfo();
        });
      } catch (_sizeErr) {
        // ignore
      }
      hilog.info(DOMAIN, TAG, 'PiP thinking capsule controller ready (size=%{public}s %{public}dx%{public}d)',
        this.sizeMode, spec.width, spec.height);
    } catch (err) {
      const bErr = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'Failed to create PiP capsule controller: code=%{public}d msg=%{public}s',
        bErr.code ?? -1, bErr.message ?? JSON.stringify(err));
    } finally {
      this.pipCreating = false;
      this.syncAppStorage();
    }
  }

  private setPipAutoStart(flag: boolean): void {
    if (!this.pipController) {
      return;
    }
    try {
      this.pipController.setAutoStartEnabled(flag && this.displayMode !== 'live_only');
    } catch (_err) {
      // ignore
    }
  }

  /**
   * Must be awaited while Swai is still in the foreground, right before an external app is
   * launched. The window manager only creates the PiP window while the main window is shown
   * ("ValidatePiPCreateParams: mainWindow is not shown"), i.e. once onBackground has fired it
   * is already too late.
   */
  async waitUntilCapsuleReadyForBackground(): Promise<void> {
    if (!this.enabled || this.displayMode === 'live_only' || !this.context || !this.uiContext ||
      this.presenceTracker.isInBackground()) {
      return;
    }
    // Primary: prewarm dual TYPE_FLOAT in foreground so it can show/hide freely in background
    const floatOk = this.floatOverlay.isAvailable() || await this.floatOverlay.prewarm(this.context);
    if (floatOk) {
      this.syncFloatOverlayState();
      return;
    }
    // Fallback only: PiPWindow when TYPE_FLOAT is unavailable
    if (this.pipActive) {
      return;
    }
    await this.ensurePipController();
    this.setPipAutoStart(true);
    // Bounded head start so a slow startPiP never blocks the automation for long.
    await Promise.race([this.ensurePiPStarted(), new Promise<void>((resolve) => setTimeout(resolve, 600))]);
  }

  private ensurePiPStarted(): Promise<void> {
    if (!this.enabled || this.displayMode === 'live_only' || !this.pipController || this.pipActive || this.pipStarting) {
      return Promise.resolve();
    }
    // WMS rejects PiP creation unless the main window is shown, which is never the case once
    // the app is in background: rely on auto-start / an already running PiP there instead.
    if (this.presenceTracker.isInBackground()) {
      return Promise.resolve();
    }
    this.pipStarting = true;
    return this.pipController.startPiP().then(() => {
      this.pipStarting = false;
      this.pipActive = true;
      hilog.info(DOMAIN, TAG, 'PiP thinking capsule started');
      this.syncPipPlaybackControl(true);
      this.refreshPiPWindowInfo();
      this.writePiPStateHint();
      this.syncAppStorage();
    }).catch((err: BusinessError) => {
      // Never mask a creation failure (1300013): pretending PiP is active would stop all
      // retries and hide the real state from the status label.
      this.pipStarting = false;
      this.pipActive = false;
      this.pipWindowId = '';
      this.writePiPStateHint();
      hilog.warn(DOMAIN, TAG, 'startPiP failed: code=%{public}d msg=%{public}s',
        err.code ?? -1, err.message ?? '');
      this.syncAppStorage();
    });
  }

  private stopPiP(): void {
    this.pipStarting = false;
    this.pipWindowId = '';
    if (!this.pipController) {
      this.pipActive = false;
      this.writePiPStateHint();
      return;
    }
    this.pipController.stopPiP().then(() => {
      this.pipActive = false;
      this.writePiPStateHint();
      this.syncAppStorage();
    }).catch((_err: BusinessError) => {
      this.pipActive = false;
      this.writePiPStateHint();
      this.syncAppStorage();
    });
  }

  private async syncSurfaces(forceImmediate: boolean): Promise<void> {
    if (!this.enabled || !this.context) {
      return;
    }
    this.syncFloatOverlayState();

    const shouldShow = this.presenceTracker.shouldShowFloating() &&
      isActiveCapsuleStatus(this.params.status);
    if (!shouldShow) {
      if (isActiveCapsuleStatus(this.params.status) && this.floatOverlay.isVisible()) {
        await this.floatOverlay.hide();
        this.syncFloatOverlayState();
        this.writePiPStateHint();
        this.syncAppStorage();
      }
      return;
    }

    const wantFloating = this.displayMode !== 'live_only';

    if (wantFloating && this.floatOverlay.isAvailable()) {
      // Primary: Pure Dual TYPE_FLOAT (never stack PiPWindow on top)
      if (this.pipActive || this.pipStarting) {
        this.setPipAutoStart(false);
        this.stopPiP();
      }
      await this.floatOverlay.show();
      this.writePiPStateHint();
      this.syncAppStorage();
      return;
    }

    // Fallback path: PiPWindow + LiveView + Notification (only when TYPE_FLOAT is unavailable or live_only)
    if (wantFloating) {
      await this.ensurePipController();
      void this.ensurePiPStarted();
    }

    const liveOk = await this.updateLiveViewSurface();
    if (!liveOk || !this.pipActive) {
      await this.publishNotificationFallback(forceImmediate);
    }
    this.syncAppStorage();
  }

  private async stopAllSurfaces(): Promise<void> {
    this.paused = false;
    this.temporarilyHidden = false;
    this.temporarilyHiddenMode = 'none';
    await this.floatOverlay.hide();
    this.syncFloatOverlayState();
    this.setPipAutoStart(false);
    this.stopPiP();
    await this.stopLiveViewSurface();
    await this.cancelNotificationFallback();
    this.writePiPStateHint();
    this.syncAppStorage();
  }

  private async updateLiveViewSurface(): Promise<boolean> {
    if (!this.context || this.liveViewSupported === false) {
      return false;
    }
    try {
      if (this.liveViewSupported === null) {
        this.liveViewSupported = await liveViewManager.isLiveViewEnabled();
        hilog.info(DOMAIN, TAG, 'LiveViewKit isLiveViewEnabled=%{public}s', String(this.liveViewSupported));
        if (!this.liveViewSupported) {
          return false;
        }
      }
      const view = await this.buildLiveViewPayload();
      if (!this.liveViewActive) {
        await liveViewManager.startLiveView(view);
        this.liveViewActive = true;
      } else {
        await liveViewManager.updateLiveView(view);
      }
      return true;
    } catch (err) {
      const bErr = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'LiveView surface unavailable, falling back: code=%{public}d msg=%{public}s',
        bErr.code ?? -1, bErr.message ?? '');
      this.liveViewSupported = false;
      this.liveViewActive = false;
      return false;
    }
  }

  private async stopLiveViewSurface(): Promise<void> {
    this.clearLiveViewStopTimer();
    if (!this.liveViewActive || !this.context) {
      this.liveViewActive = false;
      return;
    }
    try {
      const view = await this.buildLiveViewPayload();
      view.liveViewData.primary.keepTime = 1;
      await liveViewManager.stopLiveView(view);
    } catch (_err) {
      // ignore
    } finally {
      this.liveViewActive = false;
    }
  }

  private async buildLiveViewPayload(): Promise<liveViewManager.LiveView> {
    this.liveViewSequence += 1;
    const isDone = this.params.status === 'done';
    const isError = this.params.status === 'error';
    const titlePrefix = isDone ? 'Swai 任务已完成' : (isError ? 'Swai 任务已中断' : 'Swai 思考胶囊');
    const title = this.params.appLabel.length > 0 ? `${titlePrefix} · ${this.params.appLabel}` : titlePrefix;
    const shortCapsule = isDone
      ? '已完成'
      : (this.params.stepCount > 0 ? `步骤${this.params.stepCount}` : this.params.badgeLabel);
    const clickAction = await this.buildReturnWantAgent();
    const layoutData: liveViewManager.ProgressLayout = {
      layoutType: liveViewManager.LayoutType.LAYOUT_TYPE_PROGRESS,
      progress: isDone ? 100 : Math.min(95, Math.max(12, this.params.stepCount * 15)),
      color: isDone ? '#FF10B981' : (isError ? '#FFEF4444' : '#FF38BDF8'),
      backgroundColor: '#33FFFFFF',
      indicatorType: liveViewManager.IndicatorType.INDICATOR_TYPE_UNDISPLAYED,
      lineType: liveViewManager.LineType.LINE_TYPE_NORMAL_SOLID_LINE,
      // The service validates nodeIcons as an array even when no node icon is wanted.
      nodeIcons: []
    };
    const view: liveViewManager.LiveView = {
      id: LIVE_VIEW_ID,
      event: 'QUEUE',
      sequence: this.liveViewSequence,
      isMute: true,
      liveViewData: {
        primary: {
          title: title,
          content: [{ text: this.params.headline }],
          keepTime: isDone ? 4 : 10,
          clickAction: clickAction,
          layoutData: layoutData
        },
        capsule: {
          type: liveViewManager.CapsuleType.CAPSULE_TYPE_TEXT,
          status: 1,
          backgroundColor: isDone ? '#FF065F46' : (isError ? '#FF7F1D1D' : '#FF0F172A'),
          title: shortCapsule,
          content: this.params.headline
        }
      }
    };
    return view;
  }

  private async publishNotificationFallback(forceImmediate: boolean): Promise<void> {
    if (!this.context) {
      return;
    }
    const now = Date.now();
    if (!forceImmediate && this.notificationActive && now - this.lastNotifyMs < 700) {
      return;
    }
    this.lastNotifyMs = now;
    try {
      const returnAgent = await this.buildReturnWantAgent();
      const titlePrefix = this.params.stepCount > 0
        ? `Swai ${this.params.badgeLabel} (#${this.params.stepCount})`
        : `Swai ${this.params.badgeLabel}`;
      const title = this.params.appLabel.length > 0 ? `${titlePrefix} · ${this.params.appLabel}` : titlePrefix;

      const request: notificationManager.NotificationRequest = {
        id: NOTIFICATION_ID,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        isOngoing: true,
        isAlertOnce: true,
        tapDismissed: false,
        wantAgent: returnAgent,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: title,
            text: this.params.headline,
            additionalText: '点击返回 Swai'
          }
        }
      };
      await notificationManager.publish(request);
      this.notificationActive = true;
    } catch (err) {
      const bErr = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'publishNotificationFallback failed: code=%{public}d', bErr.code ?? -1);
    }
  }

  private async publishCompletionNotification(isError: boolean, errDetail: string): Promise<void> {
    if (!this.context) {
      return;
    }
    try {
      const returnAgent = await this.buildReturnWantAgent();
      const title = isError
        ? 'Swai 任务已中断'
        : (this.params.appLabel.length > 0 ? `Swai 已完成 · ${this.params.appLabel}` : 'Swai 任务已完成');
      const body = isError
        ? (errDetail.length > 0 ? errDetail : this.params.headline)
        : this.params.headline;
      const request: notificationManager.NotificationRequest = {
        id: NOTIFICATION_ID,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        isOngoing: false,
        isAlertOnce: false,
        tapDismissed: true,
        wantAgent: returnAgent,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: title,
            text: body,
            additionalText: '点击返回 Swai 查看结果'
          }
        }
      };
      await notificationManager.publish(request);
      this.notificationActive = true;
    } catch (_err) {
      // ignore
    }
  }

  private async cancelNotificationFallback(): Promise<void> {
    if (!this.notificationActive) {
      return;
    }
    this.notificationActive = false;
    try {
      await notificationManager.cancel(NOTIFICATION_ID);
    } catch (_err) {
      // ignore
    }
  }

  private async buildReturnWantAgent(): Promise<WantAgent> {
    const bundleName = this.context ? this.context.applicationInfo.name : 'com.shuwei.shellbridge';
    const wantInfo: wantAgent.WantAgentInfo = {
      wants: [
        {
          bundleName: bundleName,
          abilityName: 'EntryAbility'
        } as Want
      ],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: NOTIFICATION_ID,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    return await wantAgent.getWantAgent(wantInfo);
  }

  private startTicker(): void {
    if (this.tickerTimer !== -1) {
      return;
    }
    this.tickerTimer = setInterval(() => {
      if (!this.turnActive || !this.enabled) {
        this.stopTicker();
        return;
      }
      this.params.animTick = (this.params.animTick + 1) % 3;
      if (this.turnStartMs > 0) {
        this.params.elapsedSec = Math.max(0, Math.floor((Date.now() - this.turnStartMs) / 1000));
      }
      this.nodeController.updateParams(this.params);
      this.syncFloatOverlayState();
    }, 1000);
  }

  private stopTicker(): void {
    if (this.tickerTimer !== -1) {
      clearInterval(this.tickerTimer);
      this.tickerTimer = -1;
    }
  }

  private startAutoDismissCountdown(seconds: number): void {
    this.clearDismissTimer();
    this.dismissCountdownSec = Math.max(1, seconds);
    const updateCaption = (): void => {
      this.params.subtext = this.params.status === 'done'
        ? `点击返回 Swai · ${this.dismissCountdownSec}s 后自动收起`
        : `点击返回处理 · ${this.dismissCountdownSec}s 后自动收起`;
      this.nodeController.updateParams(this.params);
      this.syncFloatOverlayState();
    };
    updateCaption();

    this.dismissTimer = setInterval(() => {
      this.dismissCountdownSec -= 1;
      if (this.dismissCountdownSec <= 0) {
        this.clearDismissTimer();
        void this.floatOverlay.hide();
        this.syncFloatOverlayState();
        this.stopPiP();
        this.stopLiveViewSurface();
        this.syncAppStorage();
        return;
      }
      updateCaption();
    }, 1000);
  }

  private clearDismissTimer(): void {
    if (this.dismissTimer !== -1) {
      clearInterval(this.dismissTimer);
      this.dismissTimer = -1;
    }
  }

  private scheduleSafetyIdleDone(): void {
    this.clearSafetyIdleTimer();
    this.safetyIdleTimer = setTimeout(() => {
      this.safetyIdleTimer = -1;
      if (this.turnActive && this.activeToolDepth === 0 && !this.thinkingInFlight) {
        this.onTurnComplete('');
      }
    }, SAFETY_IDLE_TIMEOUT_MS);
  }

  private clearSafetyIdleTimer(): void {
    if (this.safetyIdleTimer !== -1) {
      clearTimeout(this.safetyIdleTimer);
      this.safetyIdleTimer = -1;
    }
  }

  private scheduleLiveViewStop(delayMs: number): void {
    this.clearLiveViewStopTimer();
    this.liveViewStopTimer = setTimeout(() => {
      this.liveViewStopTimer = -1;
      this.stopLiveViewSurface();
    }, delayMs);
  }

  private clearLiveViewStopTimer(): void {
    if (this.liveViewStopTimer !== -1) {
      clearTimeout(this.liveViewStopTimer);
      this.liveViewStopTimer = -1;
    }
  }

  private clearAllTimers(): void {
    this.stopTicker();
    this.clearDismissTimer();
    this.clearSafetyIdleTimer();
    this.clearLiveViewStopTimer();
  }

  private resolveAppLabel(bundleOrApp: string): string {
    const trimmed = bundleOrApp.trim();
    if (trimmed.length === 0) {
      return '';
    }
    const known = KNOWN_APP_LABELS[trimmed];
    if (known && known.length > 0) {
      return known;
    }
    if (trimmed.startsWith('com.')) {
      const parts = trimmed.split('.');
      return parts[parts.length - 1] || trimmed;
    }
    return trimmed;
  }

  private formatToolStep(toolName: string, argsJson: string): string {
    let args: Record<string, Object> = {};
    try {
      if (argsJson && argsJson.trim().length > 0) {
        args = JSON.parse(argsJson) as Record<string, Object>;
      }
    } catch (_err) {
      args = {};
    }

    if (toolName === 'ui') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string) : '';
      if (action === 'launch_app') {
        const rawTarget = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string) : '';
        const appLabel = this.resolveAppLabel(rawTarget);
        if (appLabel.length > 0) {
          this.params.appLabel = appLabel;
          return `正在打开 ${appLabel}`;
        }
        return '正在打开目标应用';
      }
      if (action === 'dump_tree') {
        return '正在识别当前界面元素';
      }
      if (action === 'find_and_click' || action === 'click_point') {
        const label = this.pickNodeLabel(args);
        if (label.length > 0) {
          return `正在点击「${label}」`;
        }
        return '正在点击目标控件';
      }
      if (action === 'ocr') {
        return '正在识别屏幕文字 (NPU)';
      }
      if (action === 'wait_for_ui') {
        const untilText = typeof args['until_text'] === 'string' ? (args['until_text'] as string).trim() : '';
        return untilText.length > 0 ? `正在等待「${untilText.slice(0, 12)}」出现` : '正在等待页面稳定...';
      }
      if (action === 'input_text') {
        // Strict privacy rule: never expose raw text argument in capsule or notification
        return '正在向输入框写入内容';
      }
      if (action === 'swipe') {
        return '正在滑动浏览页面';
      }
      if (action === 'back') {
        return '正在返回上一页';
      }
      if (action === 'home') {
        return '正在回到桌面';
      }
      if (action === 'list_apps') {
        return '正在检索已安装应用';
      }
      if (action === 'show_browser_overlay') {
        return '正在打开内置浏览器';
      }
      if (action === 'run_sequence') {
        return '正在执行连贯界面操作';
      }
      return action.length > 0 ? `正在执行界面操作: ${action}` : '正在执行界面操作';
    }

    if (toolName === 'offline_code' || toolName === 'run_code') {
      const code = typeof args['code'] === 'string' ? (args['code'] as string) : '';
      if (code.includes('swai_ui')) {
        return '正在运行智能 UI 自动化脚本';
      }
      return '正在执行本地脚本';
    }
    if (toolName === 'jev_decide') {
      return '正在进行快速视觉决策';
    }
    if (toolName === 'hmos_service') {
      const service = typeof args['service'] === 'string' ? (args['service'] as string) : '';
      if (service === 'calendar') {
        return '正在管理系统日历';
      }
      if (service === 'files') {
        return '正在处理系统文件';
      }
      if (service === 'torch') {
        return '正在控制手电筒';
      }
      if (service === 'device') {
        return '正在访问设备状态与工具';
      }
      if (service === 'location') {
        return '正在获取设备定位信息';
      }
      if (service === 'notify') {
        return '正在管理系统通知';
      }
      return '正在调用系统服务';
    }
    if (toolName.startsWith('browser_')) {
      return '正在操作内置浏览器';
    }
    if (toolName === 'bash') {
      return '正在执行本地系统指令';
    }
    if (toolName === 'remote_bash') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string).trim().toLowerCase() : 'exec';
      const server = typeof args['server'] === 'string' ? (args['server'] as string).trim() : '';
      if (action === 'list') {
        return '正在查询远程 SSH 服务器列表';
      }
      if (action === 'test') {
        return server.length > 0 ? `正在测试 SSH 连接 (${server})` : '正在检测远程 SSH 连通性';
      }
      return server.length > 0 ? `正在远程终端执行 (${server})` : '正在执行远程终端指令';
    }

    if (toolName === 'calendar') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string) : '';
      if (action === 'query_events' || action === 'list_calendars') {
        return '正在查询系统日历与日程';
      }
      if (action === 'add_event' || action === 'add_events' || action === 'edit_event_ui') {
        return '正在创建系统日程与提醒';
      }
      if (action === 'update_event' || action === 'update_calendar_config') {
        return '正在更新系统日程配置';
      }
      if (action === 'delete_event' || action === 'delete_calendar') {
        return '正在删除系统日历条目';
      }
      if (action === 'create_calendar') {
        return '正在创建日历账户';
      }
      return '正在管理系统日历';
    }
    if (toolName === 'files') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string) : '';
      if (action === 'save_to_gallery') {
        return '正在保存图片/视频至系统图库';
      }
      if (action === 'write_text' || action === 'write_binary' || action === 'export_file' || action === 'save_as') {
        return '正在导出文件至系统文件管理';
      }
      if (action === 'pick_files') {
        return '正在选择系统文件导入工作区';
      }
      if (action === 'delete_file') {
        return '正在清理公共目录文件';
      }
      return '正在访问系统公共文件目录';
    }
    if (toolName === 'torch') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string).trim().toLowerCase() : '';
      if (action === 'on' || action === 'open' || action === 'turn_on' || action === 'enable') {
        return '正在打开手电筒';
      }
      if (action === 'off' || action === 'close' || action === 'turn_off' || action === 'disable') {
        return '正在关闭手电筒';
      }
      if (action === 'toggle') {
        return '正在切换手电筒状态';
      }
      if (action === 'status' || action === 'get_status' || action === 'state') {
        return '正在查询手电筒状态';
      }
      return '正在控制手电筒';
    }
    if (toolName === 'device') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string).trim().toLowerCase() : '';
      if (action === 'clipboard_set' || action === 'copy' || action === 'set_clipboard') {
        return '正在写入系统剪贴板';
      }
      if (action === 'vibrate' || action === 'stop_vibrate') {
        return '正在控制设备震动反馈';
      }
      if (action === 'keep_screen_on' || action === 'window_brightness' || action === 'set_brightness') {
        return '正在调整应用窗口显示';
      }
      return '正在查询设备与网络状态';
    }
    if (toolName === 'location') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string).trim().toLowerCase() : '';
      if (action === 'reverse_geocode' || action === 'geocode') {
        return '正在解析地理编码地址';
      }
      return '正在获取设备当前位置';
    }
    if (toolName === 'notify') {
      const action = typeof args['action'] === 'string' ? (args['action'] as string).trim().toLowerCase() : '';
      if (action === 'send' || action === 'notify' || action === 'publish' || action === 'send_notification') {
        return '正在发送系统通知';
      }
      if (action === 'cancel' || action === 'cancel_all' || action === 'cancel_notification' || action === 'cancel_all_notifications') {
        return '正在清理系统通知';
      }
      return '正在查询系统通知';
    }
    if (toolName === 'capture_screen') {
      return '正在截取并识别屏幕画面';
    }
    if (toolName === 'ui_skill_save') {
      return '正在查阅/保存应用操作经验';
    }
    return `正在执行 ${toolName}`;
  }

  private pickNodeLabel(args: Record<string, Object>): string {
    const keys = ['text', 'contains_text', 'id', 'ref'];
    for (let i = 0; i < keys.length; i++) {
      const val = args[keys[i]];
      if (typeof val === 'string' && val.trim().length > 0) {
        const s = val.trim();
        return s.length > 16 ? s.slice(0, 16) + '…' : s;
      }
    }
    return '';
  }

  private computeSurfaceLabel(): string {
    if (!this.enabled) {
      return '已关闭';
    }
    const sizeTxt = this.sizeMode === 'compact' ? '紧凑' : (this.sizeMode === 'large' ? '大窗' : '标准');
    if (this.displayMode === 'live_only') {
      return this.liveViewActive ? '仅实况窗（活跃）' : '仅顶部实况窗（零遮挡）';
    }
    if (this.floatOverlay.isVisible()) {
      return this.paused ? '双悬浮窗 · 已暂停' : '双悬浮窗 · 光效 + 胶囊';
    }
    if (this.floatOverlay.isAvailable()) {
      return '双悬浮窗就绪（光效 + 胶囊）';
    }
    if (this.liveViewActive && this.pipActive) {
      return `实况 + 画中画 · ${sizeTxt}`;
    }
    if (this.pipActive) {
      return `画中画胶囊 · ${sizeTxt}`;
    }
    if (this.liveViewActive) {
      return `实况胶囊 · ${sizeTxt}`;
    }
    if (this.notificationActive) {
      return `进度通知 · ${sizeTxt}`;
    }
    if (this.pipController !== null) {
      return `画中画就绪 · ${sizeTxt}`;
    }
    return `通知兜底 · ${sizeTxt}`;
  }

  private syncAppStorage(): void {
    AppStorage.setOrCreate('thinkingCapsuleEnabled', this.enabled);
    AppStorage.setOrCreate('thinkingCapsuleSurface', this.computeSurfaceLabel());
    AppStorage.setOrCreate('thinkingCapsuleStep', this.params.headline);
    AppStorage.setOrCreate('thinkingCapsuleSize', this.sizeMode);
    AppStorage.setOrCreate('thinkingCapsuleDisplayMode', this.displayMode);
  }
}
