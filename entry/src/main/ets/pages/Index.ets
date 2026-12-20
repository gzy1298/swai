/*
 * Swai Main UI:
 * - DeepSeek Harness (DSH) WebView as the primary AI Agent surface
 * - Shell Console (uid 2000) and in-app ArkWeb Browser views
 */
import common from '@ohos.app.ability.common';
import type Want from '@ohos.app.ability.Want';
import { abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import hilog from '@ohos.hilog';
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard';
import window from '@ohos.window';
import fs from '@ohos.file.fs';
import webview from '@ohos.web.webview';

import { BridgeController } from '../common/BridgeController';
import {
  getDebugPhaseSummary,
  HdcDebugPhase,
  HdcDebugSnapshot,
  isValidPortInput,
  parsePortInput
} from '../common/HdcDebugState';
import { GrantEntry, GrantStore } from '../service/GrantStore';
import {
  AgentConfigStore,
  AgentWorkspace,
  DshAgentManager,
  DshUiState
} from '../agent';
import { BrowserManager } from '../browser/BrowserManager';
import { ThinkingCapsuleManager } from '../window/ThinkingCapsuleManager';
import { BrowserPipState, PipGlowStatus, PipMode } from '../browser/BrowserPipState';
import { BrowserHomeView } from '../browser/BrowserHomeView';
import { BrowserFloatingPip } from '../browser/BrowserFloatingPip';
import { SettingsPage } from '../components/SettingsPage';
import { DeveloperDebugGuide } from '../components/DeveloperDebugGuide';
import { RemoteSshPage, RemoteSshPageController } from '../components/RemoteSshPage';
import { AboutPage } from '../components/AboutPage';
import { WechatFeedbackDialog } from '../components/WechatFeedbackDialog';
import { BackgroundKeepAliveManager } from '../service/BackgroundKeepAliveManager';
import { AppUpdateManager } from '../service/AppUpdateManager';

interface StaticMimeMeta {
  mime: string;
  encoding: string;
}

class SwaiWebBridge {
  private onUiMountedCallback?: () => void;
  private onOpenSettingsCallback?: () => void;
  private onOpenFeedbackCallback?: () => void;

  constructor(
    onUiMountedCallback?: () => void,
    onOpenSettingsCallback?: () => void,
    onOpenFeedbackCallback?: () => void
  ) {
    this.onUiMountedCallback = onUiMountedCallback;
    this.onOpenSettingsCallback = onOpenSettingsCallback;
    this.onOpenFeedbackCallback = onOpenFeedbackCallback;
  }

  notifyUiMounted(): void {
    if (this.onUiMountedCallback) {
      this.onUiMountedCallback();
    }
  }

  openSettings(): void {
    hilog.info(0x3F00, 'Index', 'SwaiWebBridge openSettings');
    if (this.onOpenSettingsCallback) {
      this.onOpenSettingsCallback();
    }
  }

  openFeedback(): void {
    hilog.info(0x3F00, 'Index', 'SwaiWebBridge openFeedback');
    if (this.onOpenFeedbackCallback) {
      this.onOpenFeedbackCallback();
    }
  }

  openUrl(url: string): void {
    if (!url || url.length === 0 || url === 'about:blank') {
      return;
    }
    hilog.info(0x3F00, 'Index', 'SwaiWebBridge openUrl: %{public}s', url);
    BrowserManager.getInstance().navigateToUrl(url);
    BrowserPipState.getInstance().setGlow(PipGlowStatus.NORMAL);
    BrowserPipState.getInstance().showExpanded();
  }

  copyToClipboard(text: string): void {
    if (!text || text.length === 0) {
      return;
    }
    hilog.info(0x3F00, 'Index', 'SwaiWebBridge copyToClipboard: len=%{public}d', text.length);
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const systemPasteboard = pasteboard.getSystemPasteboard();
      systemPasteboard.setData(pasteData).then(() => {
        promptAction.showToast({ message: '已复制到剪贴板', duration: 1500 });
      }).catch((_e: Error) => {
        promptAction.showToast({ message: '复制失败', duration: 1500 });
      });
    } catch (err) {
      promptAction.showToast({ message: '复制失败', duration: 1500 });
    }
  }
}

@Entry
@Component
struct Index {
  private swaiWebBridge: SwaiWebBridge = new SwaiWebBridge(() => {
    this.markDshUiReady('js_mount');
  }, () => {
    this.isSettingsOpen = true;
  }, () => {
    this.isFeedbackDialogOpen = true;
  });
  // Shell Console States
  @State private host: string = '127.0.0.1';
  @State private port: string = '';
  @State private connected: boolean = false;
  @State private debugPhase: HdcDebugPhase = 'checking';
  @State private debugPort: number = 0;
  @State private debugLastPort: number = 0;
  @State private debugLastError: string = '';
  @State private uidVerified: boolean = false;
  @State private uidInfo: string = '';
  @State private isDebugGuideOpen: boolean = false;
  @State private isRemoteSshOpen: boolean = false;
  private remoteSshController: RemoteSshPageController = new RemoteSshPageController();
  @State private isAboutOpen: boolean = false;
  @State private isFeedbackDialogOpen: boolean = false;
  @StorageProp('appUpdateShowBadge') @Watch('syncSettingsUpdateBadge') appUpdateShowBadge: boolean = false;
  @StorageProp('appForegroundTick') @Watch('onAppForegroundTick') appForegroundTick: number = 0;
  @StorageLink('swaiFileViewerPath') fileViewerPath: string = '';
  @StorageLink('swaiFileViewerSeq') @Watch('onFileViewerTrigger') fileViewerSeq: number = 0;
  @State private isFileViewerOpen: boolean = false;
  @State private fileViewerContent: string = '';
  @State private fileViewerDirty: boolean = false;
  private waitingForSettingsReturn: boolean = false;
  private lastAutoRecheckMs: number = 0;
  private removeDebugStateListener?: () => void = undefined;
  private lastConnectedNotified: boolean = false;
  @State private busy: boolean = false;
  @State private message: string = '';
  @State private command: string = 'id';
  @State private output: string = '';
  @State private publicKey: string = '';
  @State private grants: GrantEntry[] = [];

  // Scrollers for Console Tab
  private pageScroller: Scroller = new Scroller();
  private consoleScroller: Scroller = new Scroller();
  private consoleHScroller: Scroller = new Scroller();
  @State private terminalFullscreen: boolean = false;
  @State private activeMainTab: 'console' | 'dsh' | 'browser' = 'dsh';
  @State private isSettingsOpen: boolean = false;
  private returnToSettingsOnSubpageBack: boolean = false;

  // DSH Main Webview & Browser Overlay States
  private dshWebviewController: webview.WebviewController = new webview.WebviewController();
  @State private dshUrl: string = '';
  @State private isDshReady: boolean = false;
  @State private isDshLoading: boolean = true;
  @State private dshLoadingStatusText: string = 'DeepSeek Harness 正在启动...';
  @State private dshLoadingDetailText: string = 'Node.js 运行时与手机宿主环境正在初始化...';
  @State private instantDraftText: string = '';
  private isAutoLoadingDsh: boolean = false;
  private dshWebAttached: boolean = false;
  private pendingDshUrl: string = '';
  private lastLoadedDshUrl: string = '';
  private dshRenderNeedsRecover: boolean = false;
  private dshHealthProbeInFlight: boolean = false;
  private dshRecoverAttempts: number = 0;
  private lastDshRecoverMs: number = 0;
  private deferredInitStarted: boolean = false;
  private deferredInitTimer: number = -1;
  private removeDshStateListener?: () => void = undefined;
  private appStartMs: number = AppStorage.get<number>('appStartEpochMs') ?? Date.now();
  private removeOverlayListener?: () => void = undefined;
  @State private dshEnginePort: number = 0;

  // Multi-Window Adaptation States
  @State private isFloatingMode: boolean = false;
  @State private isSplitScreenMode: boolean = false;
  private mainWindow: window.Window | undefined = undefined;

  private context: common.UIAbilityContext | undefined = undefined;

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.appStartMs = AppStorage.get<number>('appStartEpochMs') ?? this.appStartMs;
    try {
      webview.WebCookieManager.putAcceptCookieEnabled(true);
      webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
    } catch (_cookieErr) {}
    this.removeOverlayListener = BrowserManager.getInstance().onShowOverlay(() => {
      // Mika-styled Picture-in-Picture floating window (never shrink an already-expanded drawer)
      if (BrowserPipState.getInstance().mode === PipMode.HIDDEN) {
        BrowserPipState.getInstance().showMini();
        BrowserPipState.getInstance().setGlow(PipGlowStatus.RUNNING);
      }
    });
    const onBridgeSnapshot = (snap: HdcDebugSnapshot): void => {
      this.applyDebugSnapshot(snap);
    };
    BridgeController.getInstance().addStateListener(onBridgeSnapshot);
    this.removeDebugStateListener = () => {
      BridgeController.getInstance().removeStateListener(onBridgeSnapshot);
    };
    ThinkingCapsuleManager.getInstance().setStopRequestHandler(() => {
      this.handleCapsuleStopRequest();
    });

    const onDshState = (state: DshUiState): void => {
      this.dshEnginePort = state.port;
      if (state.port > 0) {
        BrowserManager.getInstance().setProtectedDshPort(state.port);
      }
      if (state.phase === 'running' && state.port > 0) {
        const authUrl = DshAgentManager.getInstance().getAuthenticatedUrl();
        if (authUrl && authUrl.length > 0) {
          this.loadDshIntoWebview(authUrl);
          return;
        }
        this.startDshAutoLoader();
      } else if (state.phase === 'error' && !this.isDshReady) {
        this.dshLoadingStatusText = 'DSH 启动遇到错误';
        this.dshLoadingDetailText = state.lastError || '请点击重试加载';
      }
    };
    DshAgentManager.getInstance().addUiStateListener(onDshState);
    this.removeDshStateListener = () => {
      DshAgentManager.getInstance().removeUiStateListener(onDshState);
    };

    this.initWindowListener();
    this.startDshAutoLoader();

    // Defer developer debugging (HDC), agent stores, and keep-alive off the cold-start critical path
    // so DSH server startup & first-screen WebView render finish without CPU/IO contention.
    this.deferredInitTimer = setTimeout(() => {
      this.deferredInitTimer = -1;
      this.runDeferredInit();
    }, 10000);
  }

  private runDeferredInit(): void {
    if (this.deferredInitStarted) {
      return;
    }
    this.deferredInitStarted = true;
    if (this.deferredInitTimer !== -1) {
      clearTimeout(this.deferredInitTimer);
      this.deferredInitTimer = -1;
    }
    hilog.info(0x3F00, 'Index', '[Startup] Starting deferred parallel init at %{public}d ms', Date.now() - this.appStartMs);
    this.applyDebugSnapshot(BridgeController.getInstance().getDebugSnapshot());
    this.loadGrants();
    this.tryAutoConnect();
    this.loadRemoteConfig();
    BackgroundKeepAliveManager.getInstance().ensureStarted();
    setTimeout(() => {
      AppUpdateManager.getInstance().checkForUpdates(false).catch(() => {});
    }, 1500);
  }

  private loadDshUrl(url: string): void {
    if (!url || url.length === 0) {
      return;
    }
    if (!this.dshWebAttached) {
      this.pendingDshUrl = url;
      return;
    }
    try {
      this.dshWebviewController.loadUrl(url);
    } catch (_e) {
      this.pendingDshUrl = url;
    }
  }

  private isAllowedDshUrl(url: string): boolean {
    if (!url || this.dshEnginePort <= 0) {
      return false;
    }
    const localIp = `http://127.0.0.1:${this.dshEnginePort}`;
    const localHost = `http://localhost:${this.dshEnginePort}`;
    return url === localIp || url.startsWith(`${localIp}/`) || url.startsWith(`${localIp}?`) ||
      url === localHost || url.startsWith(`${localHost}/`) || url.startsWith(`${localHost}?`);
  }

  private handleDshWebPermissionRequest(event?: OnPermissionRequestEvent): void {
    if (!event || !event.request) {
      return;
    }
    const req = event.request;
    let origin = '';
    let resources: string[] = [];
    try {
      origin = req.getOrigin() || '';
      resources = req.getAccessibleResource() || [];
    } catch (_e) {
      req.deny();
      return;
    }
    const isLoopbackOrigin = this.isAllowedDshUrl(origin)
      || origin.startsWith('http://127.0.0.1:')
      || origin.startsWith('http://localhost:');
    if (!isLoopbackOrigin) {
      hilog.warn(0x3F00, 'Index', '[DshPerm] Denied WebView permission for untrusted origin: %{public}s', origin);
      req.deny();
      return;
    }
    const needsMic = resources.indexOf(ProtectedResourceType.AUDIO_CAPTURE) >= 0
      || resources.indexOf('TYPE_AUDIO_CAPTURE') >= 0;
    if (!needsMic) {
      req.grant(resources);
      return;
    }
    const ctx = this.context;
    if (!ctx) {
      req.deny();
      return;
    }
    const micPerms: Permissions[] = ['ohos.permission.MICROPHONE'];
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      atManager.requestPermissionsFromUser(ctx, micPerms).then((res) => {
        const granted = res && Array.isArray(res.authResults) && res.authResults.length > 0 && res.authResults[0] === 0;
        if (granted) {
          hilog.info(0x3F00, 'Index', '[DshPerm] Granted MICROPHONE for DSH WebView origin=%{public}s', origin);
          req.grant(resources);
        } else {
          hilog.warn(0x3F00, 'Index', '[DshPerm] User denied MICROPHONE for DSH WebView origin=%{public}s', origin);
          req.deny();
        }
      }).catch((err: Object) => {
        hilog.error(0x3F00, 'Index', '[DshPerm] requestPermissionsFromUser failed: %{public}s', `${err}`);
        req.deny();
      });
    } catch (err) {
      hilog.error(0x3F00, 'Index', '[DshPerm] Failed to createAtManager: %{public}s', `${err}`);
      req.deny();
    }
  }

  private recoverDshWebviewIfHijacked(reason: string): boolean {
    if (!this.dshWebAttached || !this.dshUrl || this.dshUrl.length === 0 || this.dshEnginePort <= 0) {
      return false;
    }
    try {
      const currentUrl = this.dshWebviewController.getUrl() || '';
      if (!this.isAllowedDshUrl(currentUrl)) {
        hilog.warn(0x3F00, 'Index', '[DshGuard] Detected hijacked DSH WebView (reason=%{public}s, url=%{public}s), restoring %{public}s',
          reason, currentUrl, this.dshUrl);
        this.loadDshUrl(this.dshUrl);
        return true;
      }
    } catch (e) {
      hilog.warn(0x3F00, 'Index', '[DshGuard] getUrl failed during %{public}s check: %{public}s', reason, JSON.stringify(e));
    }
    return false;
  }

  private handleDshRenderExited(exitReason: number): void {
    const inBg = AppStorage.get<boolean>('appInBackground') === true;
    hilog.warn(0x3F00, 'Index', '[DshHealth] ArkWeb render process exited (reason=%{public}d, inBackground=%{public}s, activeTab=%{public}s)',
      exitReason, inBg ? 'true' : 'false', this.activeMainTab);
    this.dshRenderNeedsRecover = true;
    this.isDshReady = false;
    this.lastLoadedDshUrl = '';
    this.dshLoadingStatusText = '正在恢复界面...';
    this.dshLoadingDetailText = '后台渲染进程已被系统回收，正在自动重新加载';
    if (!inBg && this.activeMainTab === 'dsh') {
      this.recoverDshWebview(`render_exited_${exitReason}`);
    }
  }

  private recoverDshWebview(reason: string): void {
    const now = Date.now();
    if (now - this.lastDshRecoverMs > 30000) {
      this.dshRecoverAttempts = 0;
    }
    if (this.dshRecoverAttempts >= 3) {
      hilog.error(0x3F00, 'Index', '[DshHealth] Aborting auto-recover after %{public}d attempts (reason=%{public}s)',
        this.dshRecoverAttempts, reason);
      this.dshRenderNeedsRecover = false;
      this.isDshReady = false;
      this.dshLoadingStatusText = '界面渲染异常';
      this.dshLoadingDetailText = '渲染进程多次恢复失败，请点击右上角「重试」';
      return;
    }

    this.dshRecoverAttempts++;
    this.lastDshRecoverMs = now;
    this.dshRenderNeedsRecover = false;
    this.isDshReady = false;
    this.lastLoadedDshUrl = '';
    this.dshLoadingStatusText = '正在恢复界面...';
    this.dshLoadingDetailText = '正在重新连接 DeepSeek Harness 服务';

    const freshUrl = DshAgentManager.getInstance().getAuthenticatedUrl();
    const targetUrl = freshUrl && freshUrl.length > 0 ? freshUrl : this.dshUrl;
    hilog.info(0x3F00, 'Index', '[DshHealth] Recovering DSH WebView (reason=%{public}s, attempt=%{public}d, url=%{public}s)',
      reason, this.dshRecoverAttempts, targetUrl);
    if (targetUrl && targetUrl.length > 0 && !targetUrl.includes('about:blank')) {
      this.dshUrl = targetUrl;
      this.loadDshUrl(targetUrl);
    } else {
      this.startDshAutoLoader();
    }
  }

  private restartDshEngineIfNeeded(reason: string): void {
    const ctx = this.context;
    if (!ctx) {
      return;
    }
    hilog.warn(0x3F00, 'Index', '[DshHealth] DSH engine not running on %{public}s, restarting engine...', reason);
    this.dshRenderNeedsRecover = false;
    this.isDshReady = false;
    this.lastLoadedDshUrl = '';
    this.dshUrl = '';
    this.dshLoadingStatusText = '正在唤醒 DSH 引擎...';
    this.dshLoadingDetailText = '后台服务已退出，正在自动重启并恢复界面';
    const filesDir = ctx.filesDir;
    AgentWorkspace.getInstance().ensureDshRuntime().then((runtimeDir: string) => {
      if (runtimeDir && runtimeDir.length > 0) {
        DshAgentManager.getInstance().startEngine(runtimeDir, filesDir + '/workspace');
        this.startDshAutoLoader();
      }
    }).catch((err: Object) => {
      hilog.error(0x3F00, 'Index', '[DshHealth] Failed to restart DSH engine: %{public}s', `${err}`);
    });
  }

  private async probeDshWebviewDom(): Promise<string> {
    const probeScript = `(function(){try{if(document.readyState==='loading')return 'loading';var r=document.getElementById('root')||document.getElementById('app')||document.body;if(!r)return 'empty';var c=r.childElementCount||0;var t=(document.body&&document.body.innerText)?document.body.innerText.trim().length:0;var rect=r.getBoundingClientRect?r.getBoundingClientRect():null;if(c===0&&t===0)return 'empty';if(rect&&rect.height===0&&t===0)return 'empty';return 'ok';}catch(e){return 'err';}})()`;
    let timeoutId: number = -1;
    const timeoutPromise = new Promise<string>((resolve) => {
      timeoutId = setTimeout(() => {
        timeoutId = -1;
        resolve('timeout');
      }, 2000);
    });
    const evalPromise = new Promise<string>((resolve) => {
      try {
        this.dshWebviewController.runJavaScript(probeScript).then((res: string) => {
          const cleaned = (res || '').replace(/"/g, '').trim();
          resolve(cleaned.length > 0 ? cleaned : 'empty');
        }).catch((_e: Error) => {
          resolve('js_error');
        });
      } catch (_e) {
        resolve('js_throw');
      }
    });
    const result = await Promise.race([evalPromise, timeoutPromise]);
    if (timeoutId !== -1) {
      clearTimeout(timeoutId);
    }
    return result;
  }

  private async ensureDshWebviewHealthy(reason: string): Promise<void> {
    if (this.activeMainTab !== 'dsh' || !this.dshWebAttached) {
      return;
    }

    // 1. Check whether the embedded DSH Node engine is still alive
    try {
      const snap = DshAgentManager.getInstance().getSnapshot();
      if (snap.phase === 'error' || snap.phase === 'exited') {
        this.restartDshEngineIfNeeded(`${reason}_engine_${snap.phase}`);
        return;
      }
      if (snap.phase === 'running' && snap.port > 0) {
        this.dshEnginePort = snap.port;
        const freshUrl = DshAgentManager.getInstance().getAuthenticatedUrl();
        if (freshUrl && freshUrl.length > 0 && this.dshUrl.length > 0 && freshUrl !== this.dshUrl) {
          hilog.info(0x3F00, 'Index', '[DshHealth] Engine URL changed (%{public}s -> %{public}s), reloading', this.dshUrl, freshUrl);
          this.recoverDshWebview(`${reason}_url_changed`);
          return;
        }
      }
    } catch (_snapErr) {
      // ignore snapshot errors
    }

    // 2. If render process exited while in background, recover immediately
    if (this.dshRenderNeedsRecover) {
      this.recoverDshWebview(`${reason}_render_exited`);
      return;
    }

    if (!this.dshUrl || this.dshUrl.length === 0 || this.dshEnginePort <= 0) {
      return;
    }

    // 3. Check if WebView URL was hijacked or navigated away
    if (this.recoverDshWebviewIfHijacked(reason)) {
      return;
    }

    // 4. Only run active JS/DOM health probe once initial load has completed
    if (!this.isDshReady || this.dshHealthProbeInFlight) {
      return;
    }
    this.dshHealthProbeInFlight = true;
    try {
      const probeResult = await this.probeDshWebviewDom();
      if (probeResult === 'ok' || probeResult === 'loading') {
        this.dshRecoverAttempts = 0;
        return;
      }
      hilog.warn(0x3F00, 'Index', '[DshHealth] DSH WebView appears blank/unresponsive on %{public}s (probe=%{public}s), recovering...',
        reason, probeResult);
      this.recoverDshWebview(`${reason}_probe_${probeResult}`);
    } finally {
      this.dshHealthProbeInFlight = false;
    }
  }

  private loadDshIntoWebview(authUrl: string): void {
    if (this.lastLoadedDshUrl === authUrl && (this.isDshReady || this.dshUrl === authUrl)) {
      return;
    }
    this.lastLoadedDshUrl = authUrl;
    const elapsedMs = Date.now() - this.appStartMs;
    hilog.info(0x3F00, 'Index', '[Startup] DSH HTTP server ready in %{public}d ms, loading into Webview: %{public}s', elapsedMs, authUrl);
    this.dshUrl = authUrl;
    this.dshLoadingStatusText = '正在加载界面...';
    this.dshLoadingDetailText = '正在渲染 Swai 交互界面，马上就好';
    this.isAutoLoadingDsh = false;
    this.loadDshUrl(authUrl);
  }

  private markDshUiReady(source: string): void {
    this.isDshLoading = false;
    if (!this.dshUrl || this.dshUrl.length === 0 || this.dshUrl.includes('about:blank')) {
      return;
    }
    this.dshRenderNeedsRecover = false;
    this.dshRecoverAttempts = 0;
    if (!this.isDshReady) {
      this.isDshReady = true;
      hilog.info(0x3F00, 'Index', '[Startup] DSH main UI ready in %{public}d ms (via %{public}s)',
        Date.now() - this.appStartMs, source);
      const draft = this.instantDraftText.trim();
      if (draft.length > 0) {
        this.instantDraftText = '';
        try {
          this.dshWebviewController.runJavaScript(
            `(function(){if(window.__swaiFillDraft&&window.__swaiFillDraft(${JSON.stringify(draft)}))return 'ok';return 'miss';})()`
          ).then((res: string) => {
            if (!res || !res.includes('ok')) {
              this.swaiWebBridge.copyToClipboard(draft);
            }
          }).catch((_e: Error) => {
            this.swaiWebBridge.copyToClipboard(draft);
          });
        } catch (_e) {
          this.swaiWebBridge.copyToClipboard(draft);
        }
      }
      this.runDeferredInit();
    }
    this.injectDshHeaderSettingsButton();
  }

  private injectDshHeaderSettingsButton(): void {
    if (!this.dshWebAttached) {
      return;
    }
    const script = `
      (function() {
        var SHOW_BADGE_INIT = ${this.appUpdateShowBadge ? 'true' : 'false'};
        if (window.__swaiHeaderSettingsMounted) {
          if (typeof window.__swaiSetUpdateBadge === 'function') {
            window.__swaiSetUpdateBadge(SHOW_BADGE_INIT);
          }
          if (typeof window.__swaiEnsureSettingsBtn === 'function') {
            window.__swaiEnsureSettingsBtn();
          }
          return;
        }
        window.__swaiHeaderSettingsMounted = true;
        window.__swaiHasUpdateBadge = SHOW_BADGE_INIT;

        var BTN_ATTR = 'data-swai-settings-btn';
        var DOT_ATTR = 'data-swai-update-dot';
        var GEAR_SVG = '<svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" style="display:block;pointer-events:none;"><circle cx="12" cy="12" r="3"></circle><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 0 1 0 2.83 2 2 0 0 1-2.83 0l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 0 1-2 2 2 2 0 0 1-2-2v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 0 1-2.83 0 2 2 0 0 1 0-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 0 1-2-2 2 2 0 0 1 2-2h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 0 1 0-2.83 2 2 0 0 1 2.83 0l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 0 1 2-2 2 2 0 0 1 2 2v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 0 1 2.83 0 2 2 0 0 1 0 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 0 1 2 2 2 2 0 0 1-2 2h-.09a1.65 1.65 0 0 0-1.51 1z"></path></svg>';
        var DOT_HTML = '<span ' + DOT_ATTR + '="1" style="position:absolute;top:4px;right:4px;width:7px;height:7px;border-radius:9999px;background:#FF3B30;box-shadow:0 0 0 1.5px var(--dsw-alias-bg-base,#ffffff);pointer-events:none;display:' + (SHOW_BADGE_INIT ? 'block' : 'none') + ';"></span>';

        function applyBadgeToBtn(btn, show) {
          if (!btn) return;
          var dot = btn.querySelector('[' + DOT_ATTR + '="1"]');
          if (dot) {
            dot.style.display = show ? 'block' : 'none';
          }
          btn.setAttribute('aria-label', show ? 'Swai 设置（有新版本可用）' : 'Swai 设置');
          btn.title = show ? 'Swai 设置（有新版本可用）' : 'Swai 设置';
        }

        window.__swaiSetUpdateBadge = function(show) {
          window.__swaiHasUpdateBadge = !!show;
          var btns = document.querySelectorAll('[' + BTN_ATTR + '="1"]');
          for (var k = 0; k < btns.length; k++) {
            applyBadgeToBtn(btns[k], window.__swaiHasUpdateBadge);
          }
        };

        function createSettingsBtn(refBtn) {
          var btn = document.createElement('button');
          btn.type = 'button';
          btn.setAttribute(BTN_ATTR, '1');
          btn.setAttribute('aria-label', 'Swai 设置');
          btn.title = 'Swai 设置';
          if (refBtn && refBtn.className) {
            btn.className = refBtn.className;
          } else {
            btn.style.width = '32px';
            btn.style.height = '32px';
            btn.style.border = 'none';
            btn.style.background = 'transparent';
            btn.style.borderRadius = '8px';
            btn.style.color = 'var(--dsw-alias-label-secondary, currentColor)';
            btn.style.cursor = 'pointer';
          }
          btn.style.display = 'inline-flex';
          btn.style.alignItems = 'center';
          btn.style.justifyContent = 'center';
          btn.style.flexShrink = '0';
          btn.style.position = 'relative';
          btn.innerHTML = GEAR_SVG + DOT_HTML;
          applyBadgeToBtn(btn, !!window.__swaiHasUpdateBadge);
          btn.addEventListener('click', function(e) {
            e.preventDefault();
            e.stopPropagation();
            if (window.swaiBridge && typeof window.swaiBridge.openSettings === 'function') {
              window.swaiBridge.openSettings();
            }
          });
          return btn;
        }

        function ensureSettingsBtn() {
          var corners = document.querySelectorAll('[data-conversation-header-corner]');
          var corner = null;
          for (var i = 0; i < corners.length; i++) {
            var c = corners[i];
            if (!c.closest('[inert]')) {
              corner = c;
              break;
            }
          }
          if (!corner && corners.length > 0) {
            corner = corners[0];
          }
          if (!corner) {
            return;
          }

          // Remove any stale duplicates outside this corner
          var allExisting = document.querySelectorAll('[' + BTN_ATTR + '="1"]');
          var existing = null;
          for (var j = 0; j < allExisting.length; j++) {
            if (!existing && allExisting[j].parentElement === corner) {
              existing = allExisting[j];
            } else if (allExisting[j] !== existing && allExisting[j].parentElement) {
              allExisting[j].parentElement.removeChild(allExisting[j]);
            }
          }

          // Find sibling native icon button inside the corner (or left header) to inherit exact DSH button classes
          var refBtn = corner.querySelector('button:not([' + BTN_ATTR + '="1"])');
          if (!refBtn && corner.parentElement) {
            refBtn = corner.parentElement.querySelector('button:not([' + BTN_ATTR + '="1"])');
          }

          if (!existing) {
            existing = createSettingsBtn(refBtn);
          } else if (refBtn && refBtn.className && existing.className !== refBtn.className) {
            existing.className = refBtn.className;
          }

          existing.style.marginLeft = '0px';
          existing.style.marginRight = refBtn && refBtn.parentElement === corner ? '4px' : '0px';

          // Always keep Swai Settings button as the first child of [data-conversation-header-corner],
          // immediately to the left of the right-panel toggle button
          if (existing.parentElement !== corner || corner.firstElementChild !== existing) {
            corner.insertBefore(existing, corner.firstChild);
          }
          applyBadgeToBtn(existing, !!window.__swaiHasUpdateBadge);
        }

        window.__swaiEnsureSettingsBtn = ensureSettingsBtn;
        var rafScheduled = false;
        function scheduleEnsure() {
          if (rafScheduled) return;
          rafScheduled = true;
          requestAnimationFrame(function() {
            rafScheduled = false;
            try { ensureSettingsBtn(); } catch (_e) {}
          });
        }

        ensureSettingsBtn();
        setTimeout(ensureSettingsBtn, 300);
        setTimeout(ensureSettingsBtn, 1000);

        if (typeof MutationObserver !== 'undefined' && document.body) {
          var obs = new MutationObserver(scheduleEnsure);
          obs.observe(document.body, { childList: true, subtree: true });
        }
        window.addEventListener('resize', scheduleEnsure);
      })();
    `;
    try {
      this.dshWebviewController.runJavaScript(script);
    } catch (_e) {
      // ignore
    }
  }

  private resolveStaticMime(filePath: string): StaticMimeMeta {
    const lower = filePath.toLowerCase();
    if (lower.endsWith('.js') || lower.endsWith('.mjs')) {
      return { mime: 'text/javascript', encoding: 'utf-8' };
    }
    if (lower.endsWith('.css')) {
      return { mime: 'text/css', encoding: 'utf-8' };
    }
    if (lower.endsWith('.woff2')) {
      return { mime: 'font/woff2', encoding: '' };
    }
    if (lower.endsWith('.woff')) {
      return { mime: 'font/woff', encoding: '' };
    }
    if (lower.endsWith('.svg')) {
      return { mime: 'image/svg+xml', encoding: 'utf-8' };
    }
    if (lower.endsWith('.png')) {
      return { mime: 'image/png', encoding: '' };
    }
    if (lower.endsWith('.json') || lower.endsWith('.webmanifest')) {
      return { mime: 'application/json', encoding: 'utf-8' };
    }
    return { mime: 'application/octet-stream', encoding: '' };
  }

  private interceptDshStaticAsset(event?: OnInterceptRequestEvent): WebResourceResponse | null {
    if (!event || !event.request || this.dshEnginePort <= 0) {
      return null;
    }
    try {
      if (event.request.getRequestMethod() !== 'GET') {
        return null;
      }
      const reqUrl = event.request.getRequestUrl();
      const originPrefix = `http://127.0.0.1:${this.dshEnginePort}/`;
      if (!reqUrl.startsWith(originPrefix)) {
        return null;
      }
      const qIdx = reqUrl.indexOf('?', originPrefix.length);
      const pathname = qIdx >= 0
        ? reqUrl.substring(originPrefix.length - 1, qIdx)
        : reqUrl.substring(originPrefix.length - 1);
      const isRootAsset = pathname === '/favicon.svg'
        || pathname === '/favicon-dark.svg'
        || pathname === '/apple-touch-icon.png'
        || pathname === '/icon-192.png'
        || pathname === '/icon-maskable-512.png'
        || pathname === '/manifest.webmanifest';
      if (!pathname.startsWith('/assets/') && !isRootAsset) {
        return null;
      }
      if (pathname.includes('..') || pathname.includes('\\')) {
        return null;
      }
      const localPath = `${AgentWorkspace.getInstance().getDshRuntimeDir()}/node_modules/@deepseek-ai/dsh-web-frontend/dist${pathname}`;
      const stat = fs.statSync(localPath);
      if (!stat.isFile() || stat.size <= 0 || stat.size > 8 * 1024 * 1024) {
        return null;
      }
      const buf = new ArrayBuffer(stat.size);
      const file = fs.openSync(localPath, fs.OpenMode.READ_ONLY);
      try {
        let total = 0;
        while (total < stat.size) {
          const n = fs.readSync(file.fd, buf, { offset: total, length: stat.size - total });
          if (n <= 0) {
            break;
          }
          total += n;
        }
        if (total !== stat.size) {
          return null;
        }
      } finally {
        fs.closeSync(file);
      }
      const meta = this.resolveStaticMime(localPath);
      const resp = new WebResourceResponse();
      resp.setResponseData(buf);
      resp.setResponseEncoding(meta.encoding);
      resp.setResponseMimeType(meta.mime);
      resp.setResponseCode(200);
      resp.setReasonMessage('OK');
      resp.setResponseIsReady(true);
      resp.setResponseHeader([
        { headerKey: 'Cache-Control', headerValue: 'public, max-age=31536000, immutable' },
        { headerKey: 'Access-Control-Allow-Origin', headerValue: '*' }
      ]);
      return resp;
    } catch (_err) {
      return null;
    }
  }

  onPageShow(): void {
    if (this.context !== undefined) {
      AgentWorkspace.getInstance().requestStoragePermissionsOnce(this.context);
    }
    this.triggerForegroundRecheckIfNeeded();
    if (this.dshRenderNeedsRecover) {
      this.ensureDshWebviewHealthy('page_show');
    }
  }

  onBackPress(): boolean {
    if (this.isFeedbackDialogOpen) {
      this.isFeedbackDialogOpen = false;
      return true;
    }
    if (this.isFileViewerOpen) {
      this.isFileViewerOpen = false;
      return true;
    }
    if (this.isAboutOpen) {
      this.isAboutOpen = false;
      return true;
    }
    if (this.isRemoteSshOpen) {
      if (!this.remoteSshController.handleBackPress()) {
        this.isRemoteSshOpen = false;
      }
      return true;
    }
    if (this.isDebugGuideOpen) {
      this.isDebugGuideOpen = false;
      return true;
    }
    if (this.isSettingsOpen) {
      this.isSettingsOpen = false;
      return true;
    }
    if (this.activeMainTab !== 'dsh') {
      this.exitSubpageToParent();
      return true;
    }
    return false;
  }

  onAppForegroundTick(): void {
    this.triggerForegroundRecheckIfNeeded();
    this.ensureDshWebviewHealthy('foreground');
    AppUpdateManager.getInstance().checkForUpdates(false).catch(() => {});
  }

  syncSettingsUpdateBadge(): void {
    if (!this.dshWebAttached) {
      return;
    }
    const show = this.appUpdateShowBadge ? 'true' : 'false';
    try {
      this.dshWebviewController.runJavaScript(
        `if (typeof window.__swaiSetUpdateBadge === 'function') { window.__swaiSetUpdateBadge(${show}); }`
      ).catch(() => {});
    } catch (_e) {}
  }

  onFileViewerTrigger(): void {
    const p = (this.fileViewerPath || '').trim();
    if (!p) {
      return;
    }
    try {
      this.fileViewerContent = fs.readTextSync(p);
      this.fileViewerDirty = false;
      this.isFileViewerOpen = true;
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      promptAction.showToast({ message: `无法读取文件: ${msg}`, duration: 2000 });
    }
  }

  private getFileViewerBasename(): string {
    const p = this.fileViewerPath || '';
    const idx = p.lastIndexOf('/');
    return idx >= 0 ? p.slice(idx + 1) : (p || '配置文件');
  }

  private saveFileViewerContent(): void {
    const p = (this.fileViewerPath || '').trim();
    if (!p) {
      return;
    }
    try {
      const f = fs.openSync(p, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, this.fileViewerContent);
      } finally {
        fs.closeSync(f);
      }
      this.fileViewerDirty = false;
      promptAction.showToast({ message: '已保存配置文件', duration: 1500 });
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      promptAction.showToast({ message: `保存失败: ${msg}`, duration: 2000 });
    }
  }

  aboutToDisappear(): void {
    if (this.deferredInitTimer !== -1) {
      clearTimeout(this.deferredInitTimer);
      this.deferredInitTimer = -1;
    }
    if (this.removeDshStateListener) {
      this.removeDshStateListener();
      this.removeDshStateListener = undefined;
    }
    if (this.removeDebugStateListener) {
      this.removeDebugStateListener();
      this.removeDebugStateListener = undefined;
    }
    if (this.removeOverlayListener) {
      this.removeOverlayListener();
    }
    ThinkingCapsuleManager.getInstance().setStopRequestHandler(null);
    if (this.mainWindow) {
      try {
        this.mainWindow.off('windowStatusChange');
      } catch (err) {
        // ignore
      }
    }
  }

  private async startDshAutoLoader(): Promise<void> {
    if (this.isAutoLoadingDsh || this.isDshReady) {
      return;
    }
    this.isAutoLoadingDsh = true;

    const existingState = DshAgentManager.getInstance().getState();
    const existingUrl = DshAgentManager.getInstance().getAuthenticatedUrl();
    if (existingState.phase === 'running' && existingState.port > 0 && existingUrl && existingUrl.length > 0) {
      this.loadDshIntoWebview(existingUrl);
      return;
    }

    // Event-driven fast path is handled by addUiStateListener; keep lightweight fallback probe
    const startTime = Date.now();
    while (Date.now() - startTime < 65000 && !this.isDshReady) {
      const state = DshAgentManager.getInstance().getState();
      const authUrl = DshAgentManager.getInstance().getAuthenticatedUrl();

      if (state.phase === 'running' && state.port > 0 && authUrl && authUrl.length > 0) {
        this.loadDshIntoWebview(authUrl);
        return;
      } else if (state.phase === 'error') {
        this.dshLoadingStatusText = 'DSH 启动遇到错误';
        this.dshLoadingDetailText = state.lastError || '请点击重试加载';
        this.isAutoLoadingDsh = false;
        return;
      } else {
        this.dshLoadingStatusText = 'DeepSeek Harness 正在启动...';
        this.dshLoadingDetailText = 'Node.js 运行时与手机宿主环境正在初始化...';
      }

      await new Promise<void>((resolve) => setTimeout(resolve, 100));
    }

    this.isAutoLoadingDsh = false;
  }

  private reloadDsh(): void {
    this.isDshReady = false;
    this.dshRenderNeedsRecover = false;
    this.dshRecoverAttempts = 0;
    this.lastLoadedDshUrl = '';
    this.dshUrl = '';
    this.dshLoadingStatusText = '正在重新加载...';
    this.dshLoadingDetailText = '正在重新探测服务状态并连接';
    this.startDshAutoLoader();
  }

  private async initWindowListener(): Promise<void> {
    try {
      this.mainWindow = AppStorage.get<window.Window>('mainWindow');
      if (!this.mainWindow && this.context) {
        this.mainWindow = await window.getLastWindow(this.context);
      }
      if (this.mainWindow) {
        this.mainWindow.on('windowStatusChange', (status: window.WindowStatusType) => {
          this.isFloatingMode = (status === window.WindowStatusType.FLOATING);
          this.isSplitScreenMode = (status === window.WindowStatusType.SPLIT_SCREEN);
          AppStorage.setOrCreate('isFloatingMode', this.isFloatingMode);
          AppStorage.setOrCreate('isSplitScreenMode', this.isSplitScreenMode);
        });
      }
    } catch (err) {
      // Window listener fallback
    }
  }

  private async loadRemoteConfig(): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    await AgentConfigStore.getInstance().load(this.context);
  }

  private async copyTextToClipboard(text: string): Promise<void> {
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const systemPasteboard = pasteboard.getSystemPasteboard();
      await systemPasteboard.setData(pasteData);
      promptAction.showToast({ message: '已复制到剪贴板', duration: 1500 });
    } catch (err) {
      promptAction.showToast({ message: '复制失败', duration: 1500 });
    }
  }

  private handleCapsuleStopRequest(): void {
    try {
      BridgeController.getInstance().abort();
    } catch (_abortErr) {}
    if (this.dshWebAttached) {
      try {
        this.dshWebviewController.runJavaScript(`(() => {
          const selectors = [
            'button[aria-label*="Stop" i]',
            'button[aria-label*="停止"]',
            'button[title*="Stop" i]',
            'button[title*="停止"]',
            '[data-testid*="stop" i]'
          ];
          for (const sel of selectors) {
            const btn = document.querySelector(sel);
            if (btn && !btn.disabled) { btn.click(); return 'clicked'; }
          }
          return 'none';
        })();`);
      } catch (_jsErr) {}
    }
  }

  private applyDebugSnapshot(snap: HdcDebugSnapshot): void {
    this.debugPhase = snap.phase;
    this.connected = snap.connected;
    this.debugPort = snap.port;
    this.debugLastPort = snap.lastPort;
    this.debugLastError = snap.lastError;
    this.uidVerified = snap.uidVerified;
    this.uidInfo = snap.uidInfo;
    if (snap.publicKey.length > 0) {
      this.publicKey = snap.publicKey;
    }
    if (snap.port > 0) {
      this.port = String(snap.port);
    } else if (this.port.trim().length === 0 && snap.lastPort > 0) {
      this.port = String(snap.lastPort);
    }

    if (snap.connected) {
      this.message = snap.uidInfo.length > 0
        ? `已连接 (${snap.uidInfo})`
        : '已连接，命令以 uid 2000 (shell) 运行。';
      if (!this.lastConnectedNotified) {
        this.lastConnectedNotified = true;
        this.onShellConnectedSideEffects();
      }
    } else {
      this.lastConnectedNotified = false;
      if (snap.phase === 'checking') {
        this.message = '正在自动检测本机无线调试服务...';
      } else if (snap.phase === 'awaiting_auth') {
        this.message = '请在系统弹出的「允许无线调试」提示框中选择「始终允许」。';
      } else if (snap.phase === 'auth_rejected') {
        this.message = '调试授权被拒绝或超时，请重试并选择「始终允许」。';
      } else if (snap.phase === 'need_port') {
        this.message = '未自动识别端口，请在「开发者选项 → 无线调试」查看端口并手动填写。';
      } else if (snap.lastError.length > 0) {
        this.message = `${snap.lastError} 请在「开发者选项 → 无线调试」中开启后重试。`;
      } else {
        this.message = '请在「设置 → 系统 → 开发者选项」中开启「无线调试」。';
      }
    }
  }

  private async onShellConnectedSideEffects(): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    try {
      AgentWorkspace.getInstance().ensurePermissionsSilently();
    } catch (_e) {
      // ignore
    }
    this.loadGrants();
  }

  private triggerForegroundRecheckIfNeeded(): void {
    if (this.context !== undefined) {
      this.applyDebugSnapshot(BridgeController.getInstance().getDebugSnapshot());
    }
    if (this.context === undefined || this.connected || this.busy) {
      this.waitingForSettingsReturn = false;
      return;
    }
    const now = Date.now();
    const fromSettings = this.waitingForSettingsReturn;
    if (!fromSettings && !this.deferredInitStarted && (now - this.appStartMs) < 10000) {
      return;
    }
    if (!fromSettings && (now - this.lastAutoRecheckMs) < 3000) {
      return;
    }
    this.waitingForSettingsReturn = false;
    this.lastAutoRecheckMs = now;
    this.runForegroundAutoRecheck(fromSettings);
  }

  private async runForegroundAutoRecheck(fromSettings: boolean): Promise<void> {
    await this.tryAutoConnect();
    if (this.connected && fromSettings) {
      promptAction.showToast({ message: '已自动检测到无线调试并完成连接', duration: 2000 });
    }
  }

  private openSystemSettings(): void {
    if (this.context === undefined) {
      return;
    }
    this.waitingForSettingsReturn = true;
    const want: Want = {
      bundleName: 'com.huawei.hmos.settings',
      abilityName: 'com.huawei.hmos.settings.MainAbility'
    };
    this.context.startAbility(want).then(() => {
      promptAction.showToast({
        message: '请在设置中进入「系统 → 开发者选项 → 无线调试」并开启，切回 Swai 将自动连接',
        duration: 3500
      });
    }).catch((err: Error) => {
      this.waitingForSettingsReturn = false;
      hilog.warn(0x3F00, 'Index', 'Failed to open system settings: %{public}s', JSON.stringify(err));
      promptAction.showToast({
        message: '未能自动跳转，请手动打开「设置 → 系统 → 开发者选项 → 无线调试」',
        duration: 3500
      });
    });
  }

  /**
   * On startup or foreground recheck, automatically find and connect to hdcd.
   */
  private async tryAutoConnect(): Promise<void> {
    if (this.context === undefined || this.connected) {
      return;
    }
    this.lastAutoRecheckMs = Date.now();
    this.busy = true;
    try {
      await BridgeController.getInstance().autoConnect(this.context as common.Context);
    } catch (error) {
      this.message = `连接失败：${error}`;
    } finally {
      this.busy = false;
      this.refresh();
    }
  }

  private refresh(): void {
    this.applyDebugSnapshot(BridgeController.getInstance().getDebugSnapshot());
    this.loadGrants();
  }

  private async loadGrants(): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    await GrantStore.getInstance().load(this.context);
    this.grants = GrantStore.getInstance().list();
  }

  private async connectWithTarget(targetHost: string, targetPort: number): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    this.busy = true;
    this.message = '正在连接设备… 设备会弹出授权对话框，请选择「始终允许」。';
    try {
      const result = await BridgeController.getInstance().connect(this.context, targetHost, targetPort);
      if (result.ok) {
        promptAction.showToast({ message: `已连接 ${targetHost}:${result.port > 0 ? result.port : targetPort}`, duration: 1800 });
      }
    } catch (error) {
      this.connected = false;
      this.message = `连接失败：${error}`;
    } finally {
      this.busy = false;
      this.refresh();
    }
  }

  private async connect(): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    const trimmedPort = this.port.trim();
    if (trimmedPort.length === 0) {
      await this.tryAutoConnect();
      return;
    }
    if (!isValidPortInput(trimmedPort)) {
      this.message = '请输入 1 - 65535 之间的有效端口号。';
      promptAction.showToast({ message: '请输入 1 - 65535 之间的有效端口号', duration: 2000 });
      return;
    }
    const parsedPort = parsePortInput(trimmedPort);
    const targetHost = this.host.trim().length > 0 ? this.host.trim() : '127.0.0.1';
    await this.connectWithTarget(targetHost, parsedPort);
  }

  private async discover(): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    await this.tryAutoConnect();
  }

  private disconnectBridge(): void {
    this.terminalFullscreen = false;
    BridgeController.getInstance().disconnect();
    this.refresh();
    promptAction.showToast({ message: '已断开开发者调试连接', duration: 1500 });
  }

  private async verifyBridgeUid(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const info = await BridgeController.getInstance().verifyUid();
      if (info.length > 0) {
        promptAction.showToast({ message: `校验成功：${info}`, duration: 2000 });
      } else {
        promptAction.showToast({ message: '校验失败，请确认调试服务仍在运行', duration: 2000 });
      }
    } finally {
      this.busy = false;
      this.refresh();
    }
  }

  /**
   * Executes the command with real-time streaming output.
   */
  private async run(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.output = '';
    this.consoleHScroller.scrollEdge(Edge.Start);
    try {
      const result = await BridgeController.getInstance().execStream(
        this.command,
        (chunk: string) => {
          const clearIdx = chunk.lastIndexOf('\u001b[H\u001b[J');
          if (clearIdx !== -1) {
            this.output = this.cleanAnsi(chunk.slice(clearIdx + 6));
          } else {
            const altClearIdx = chunk.lastIndexOf('\u001b[2J');
            if (altClearIdx !== -1) {
              this.output = this.cleanAnsi(chunk.slice(altClearIdx + 4));
            } else {
              this.output += this.cleanAnsi(chunk);
            }
          }
          if (this.output.length > 80000) {
            this.output = this.output.slice(this.output.length - 60000);
          }
          this.consoleScroller.scrollEdge(Edge.Bottom);
        },
        '',
        0
      );
      if (this.output.length === 0) {
        this.output = result.ok ? '(无输出)' : `错误：${result.error}`;
      } else if (!result.ok && result.error.length > 0) {
        this.output += `\n[${result.error}]`;
      }
    } catch (error) {
      this.output += `\n执行异常：${error}`;
    } finally {
      this.busy = false;
      this.consoleScroller.scrollEdge(Edge.Bottom);
    }
  }

  private cleanAnsi(text: string): string {
    return text
      .replace(/\u001b(?:\[[0-?]*[ -/]*[@-~]|\].*?(?:\x07|\u001b\\)|[@-Z\\-_])/g, '')
      .replace(/\r\n/g, '\n')
      .replace(/\r/g, '');
  }

  private stop(): void {
    BridgeController.getInstance().abort();
  }

  private clearOutput(): void {
    this.output = '';
    this.consoleHScroller.scrollEdge(Edge.Start);
  }

  private copyOutput(): void {
    if (this.output.length === 0) {
      promptAction.showToast({ message: '暂无可复制的输出', duration: 1500 });
      return;
    }
    this.copyTextToClipboard(this.output);
  }

  private async revoke(bundleName: string): Promise<void> {
    if (this.context === undefined) {
      return;
    }
    await GrantStore.getInstance().revoke(this.context, bundleName);
    await this.loadGrants();
  }

  // -------------------------------------------------------------------------
  // UI Builders
  // -------------------------------------------------------------------------

  @Builder
  buildConsoleTab() {
    if (this.terminalFullscreen && this.connected) {
      Column() {
        Row({ space: 8 }) {
          Text('终端输出')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor('#f8fafc')

          Blank()

          Button('复制')
            .fontSize(12)
            .height(28)
            .backgroundColor('#1e293b')
            .fontColor('#e2e8f0')
            .border({ width: 1, color: '#334155' })
            .borderRadius(6)
            .onClick(() => { this.copyOutput(); })

          Button('清屏')
            .fontSize(12)
            .height(28)
            .backgroundColor('#1e293b')
            .fontColor('#e2e8f0')
            .border({ width: 1, color: '#334155' })
            .borderRadius(6)
            .onClick(() => { this.clearOutput(); })

          Button('退出全屏')
            .fontSize(12)
            .height(28)
            .backgroundColor('#0284c7')
            .fontColor('#ffffff')
            .borderRadius(6)
            .onClick(() => { this.terminalFullscreen = false; })
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 10, bottom: 10 })
        .backgroundColor('#1e293b')
        .alignItems(VerticalAlign.Center)

        Scroll(this.consoleScroller) {
          Scroll(this.consoleHScroller) {
            Text(this.output.length > 0 ? this.output : '(暂无输出，输入命令后点击「执行」)')
              .fontSize(12)
              .fontFamily('monospace')
              .fontColor(this.output.length > 0 ? '#38bdf8' : '#64748b')
              .copyOption(CopyOptions.LocalDevice)
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Auto)
          .align(Alignment.TopStart)
        }
        .scrollable(ScrollDirection.Vertical)
        .layoutWeight(1)
        .width('100%')
        .padding(12)
        .backgroundColor('#0f172a')
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
        .align(Alignment.TopStart)

        Row({ space: 8 }) {
          TextInput({ text: this.command, placeholder: '输入 shell 命令' })
            .layoutWeight(1)
            .height(38)
            .fontSize(13)
            .fontColor('#f8fafc')
            .placeholderColor('#64748b')
            .backgroundColor('#0f172a')
            .border({ width: 1, color: '#334155' })
            .borderRadius(8)
            .cancelButton({
              style: CancelButtonStyle.INPUT,
              icon: { size: 16, color: '#94a3b8' }
            })
            .onChange((value: string) => { this.command = value; })
            .onSubmit(() => {
              if (!this.busy) {
                this.run();
              }
            })

          if (this.busy) {
            Button('停止')
              .height(38)
              .fontSize(13)
              .backgroundColor('#ef4444')
              .fontColor('#ffffff')
              .borderRadius(8)
              .onClick(() => { this.stop(); })
          } else {
            Button('执行')
              .height(38)
              .fontSize(13)
              .backgroundColor('#0284c7')
              .fontColor('#ffffff')
              .borderRadius(8)
              .onClick(() => { this.run(); })
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 12 })
        .backgroundColor('#1e293b')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#0f172a')
    } else {
      Scroll(this.pageScroller) {
        Column({ space: 14 }) {
          Row({ space: 8 }) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.chevron_left'))
                .fontSize(20)
                .fontColor([$r('sys.color.icon_primary')])
            }
            .width(36)
            .height(36)
            .backgroundColor(Color.Transparent)
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick(() => {
              this.exitSubpageToParent();
            })

            Text('Swai 系统控制台')
              .fontSize(19)
              .fontWeight(FontWeight.Bold)
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Row() {
            Text(this.connected
              ? `状态：已连接 (uid 2000${this.debugPort > 0 ? ' · :' + this.debugPort : ''})`
              : '状态：未开启或未连接开发者调试')
              .fontSize(14)
              .layoutWeight(1)
              .fontColor(this.connected ? '#0a7d28' : '#b45309')

            Button(this.connected ? '调试状态' : '配置向导')
              .fontSize(12)
              .height(28)
              .backgroundColor(this.connected ? '#f0fdf4' : '#fffbeb')
              .fontColor(this.connected ? '#15803d' : '#b45309')
              .border({ width: 1, color: this.connected ? '#bbf7d0' : '#fde68a' })
              .borderRadius(8)
              .onClick(() => {
                this.isDebugGuideOpen = true;
              })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          if (!this.connected) {
            Column({ space: 10 }) {
              Button('打开开发者调试引导向导', { type: ButtonType.Normal })
                .height(40)
                .borderRadius(8)
                .backgroundColor('#0284c7')
                .fontColor('#ffffff')
                .onClick(() => {
                  this.isDebugGuideOpen = true;
                })
                .width('100%')

              Text('第 1 步：在「设置 → 系统 → 开发者选项」中开启「无线调试」。')
                .fontSize(13)
                .width('100%')
              Text('第 2 步：App 会自动查找设备上的调试服务；也可以把开发者选项里显示的端口填到下面。')
                .fontSize(13)
                .width('100%')
              Text('第 3 步：点击连接。设备会弹出「允许调试」的对话框，请选择「始终允许」。')
                .fontSize(13)
                .width('100%')

              Button('自动发现并连接')
                .enabled(!this.busy)
                .backgroundColor('#f0f9ff')
                .fontColor('#0284c7')
                .border({ width: 1, color: '#bae6fd' })
                .onClick(() => { this.discover(); })
                .width('100%')

              TextInput({ text: this.host, placeholder: '127.0.0.1' })
                .onChange((value: string) => { this.host = value; })
                .width('100%')
              TextInput({ text: this.port, placeholder: '开发者选项中的 5 位端口' })
                .type(InputType.Number)
                .onChange((value: string) => { this.port = value; })
                .width('100%')

              Button('使用端口连接')
                .enabled(!this.busy)
                .backgroundColor('#0f766e')
                .fontColor('#ffffff')
                .onClick(() => { this.connect(); })
                .width('100%')
            }
            .padding(14)
            .backgroundColor('#ffffff')
            .borderRadius(10)
            .border({ width: 1, color: '#e2e8f0' })
            .width('100%')
          } else {
            Column({ space: 10 }) {
              Text('命令以 uid 2000 (shell) 运行，SELinux 上下文 u:r:shell:s0。')
                .fontSize(13)
                .fontColor('#475569')
                .width('100%')

              TextInput({ text: this.command, placeholder: '输入 shell 命令，例如 top -n 1, id' })
                .cancelButton({
                  style: CancelButtonStyle.INPUT,
                  icon: { size: 16, color: '#94a3b8' }
                })
                .onChange((value: string) => { this.command = value; })
                .onSubmit(() => {
                  if (!this.busy) {
                    this.run();
                  }
                })
                .width('100%')

              // Execution / Abort and Clear buttons
              Row({ space: 10 }) {
                if (this.busy) {
                  Button('停止 (Ctrl+C)')
                    .backgroundColor('#ef4444')
                    .fontColor('#ffffff')
                    .layoutWeight(1)
                    .onClick(() => { this.stop(); })
                } else {
                  Button('执行')
                    .backgroundColor('#0284c7')
                    .fontColor('#ffffff')
                    .layoutWeight(1)
                    .onClick(() => { this.run(); })
                }

                Button('清屏')
                  .backgroundColor('#f1f5f9')
                  .fontColor('#475569')
                  .border({ width: 1, color: '#cbd5e1' })
                  .onClick(() => { this.clearOutput(); })
              }
              .width('100%')

              // Terminal output title bar
              Row() {
                Text('终端输出')
                  .fontSize(13)
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#334155')

                Blank()

                Row({ space: 6 }) {
                  Button('复制')
                    .fontSize(11)
                    .height(24)
                    .backgroundColor('#f1f5f9')
                    .fontColor('#334155')
                    .border({ width: 1, color: '#cbd5e1' })
                    .borderRadius(4)
                    .onClick(() => { this.copyOutput(); })

                  Button('全屏')
                    .fontSize(11)
                    .height(24)
                    .backgroundColor('#334155')
                    .fontColor('#f8fafc')
                    .borderRadius(4)
                    .onClick(() => { this.terminalFullscreen = true; })
                }
              }
              .width('100%')
              .margin({ top: 4 })

              // Dedicated scrollable terminal view supporting both vertical and horizontal scrolling
              Scroll(this.consoleScroller) {
                Scroll(this.consoleHScroller) {
                  Text(this.output.length > 0 ? this.output : '(暂无输出，点击「执行」运行命令)')
                    .fontSize(12)
                    .fontFamily('monospace')
                    .fontColor(this.output.length > 0 ? '#38bdf8' : '#64748b')
                    .copyOption(CopyOptions.LocalDevice)
                }
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Auto)
                .align(Alignment.TopStart)
              }
              .scrollable(ScrollDirection.Vertical)
              .height(340)
              .width('100%')
              .padding(10)
              .backgroundColor('#0f172a')
              .borderRadius(8)
              .border({ width: 1, color: '#1e293b' })
              .scrollBar(BarState.Auto)
              .edgeEffect(EdgeEffect.Spring)
              .align(Alignment.TopStart)
            }
            .padding(14)
            .backgroundColor('#ffffff')
            .borderRadius(10)
            .border({ width: 1, color: '#e2e8f0' })
            .width('100%')
          }

          if (this.message.length > 0) {
            Text(this.message)
              .fontSize(13)
              .width('100%')
              .fontColor('#64748b')
          }

          Text('已授权的应用')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .width('100%')
            .margin({ top: 8 })

          if (this.grants.length === 0) {
            Text('还没有应用被授权。')
              .fontSize(13)
              .fontColor('#8a8a8a')
              .width('100%')
          } else {
            ForEach(this.grants, (entry: GrantEntry) => {
              Row() {
                Column({ space: 2 }) {
                  Text(entry.bundleName)
                    .fontSize(13)
                    .width('100%')
                  Text(new Date(entry.grantedAt).toLocaleString())
                    .fontSize(11)
                    .fontColor('#8a8a8a')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Button('撤销')
                  .fontSize(12)
                  .onClick(() => {
                    this.revoke(entry.bundleName);
                  })
              }
              .width('100%')
              .padding(10)
              .backgroundColor('#ffffff')
              .borderRadius(8)
              .border({ width: 1, color: '#e2e8f0' })
            }, (entry: GrantEntry) => entry.bundleName)
          }

          if (this.publicKey.length > 0) {
            Text('客户端公钥（设备据此记住本应用）')
              .fontSize(13)
              .width('100%')
              .margin({ top: 8 })
            Text(this.publicKey)
              .fontSize(10)
              .width('100%')
              .maxLines(4)
              .fontColor('#8a8a8a')
              .copyOption(CopyOptions.LocalDevice)
          }
        }
        .width('100%')
        .padding(16)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
      .backgroundColor('#f8fafc')
    }
  }

  private switchMainTab(page: 'console' | 'dsh' | 'browser'): void {
    if (page === 'console' || page === 'browser') {
      this.runDeferredInit();
    }
    this.activeMainTab = page;
    if (page === 'dsh') {
      if (!this.isDshReady && !this.dshRenderNeedsRecover) {
        this.startDshAutoLoader();
      } else {
        this.ensureDshWebviewHealthy('select_dsh');
      }
    }
  }

  private exitSubpageToParent(): void {
    const returnToSettings = this.returnToSettingsOnSubpageBack;
    this.returnToSettingsOnSubpageBack = false;
    this.switchMainTab('dsh');
    if (returnToSettings) {
      this.isSettingsOpen = true;
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 1. Main Viewport Switcher (full-height, zero extra native top chrome)
      if (this.activeMainTab === 'console') {
        Column() {
          this.buildConsoleTab();
        }
        .width('100%')
        .height('100%')
      } else if (this.activeMainTab === 'dsh') {
        // DSH Agent Webview
        Stack({ alignContent: Alignment.TopStart }) {
          Web({
            src: this.dshUrl && this.dshUrl.length > 0 ? this.dshUrl : 'about:blank',
            controller: this.dshWebviewController
          })
            .width('100%')
            .height('100%')
            .userAgent('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36')
            .domStorageAccess(true)
            .fileAccess(true)
            .imageAccess(true)
            .javaScriptAccess(true)
            .onlineImageAccess(true)
            .databaseAccess(true)
            .javaScriptProxy({
              object: this.swaiWebBridge,
              name: 'swaiBridge',
              methodList: ['openUrl', 'copyToClipboard', 'notifyUiMounted', 'openSettings', 'openFeedback'],
              controller: this.dshWebviewController
            })
            .onInterceptRequest((event?: OnInterceptRequestEvent): WebResourceResponse => {
              const intercepted = this.interceptDshStaticAsset(event);
              return (intercepted ?? null) as WebResourceResponse;
            })
            .onPermissionRequest((event?: OnPermissionRequestEvent): void => {
              this.handleDshWebPermissionRequest(event);
            })
            .onLoadIntercept((event): boolean => {
              if (!event || !event.data || this.dshEnginePort <= 0) {
                return false;
              }
              try {
                if (!event.data.isMainFrame()) {
                  return false;
                }
                const reqUrl = event.data.getRequestUrl() || '';
                if (reqUrl.length === 0 || reqUrl === 'about:blank') {
                  if (this.isDshReady && this.dshUrl.length > 0) {
                    hilog.warn(0x3F00, 'Index', '[DshGuard] Blocked unexpected main-frame navigation to %{public}s', reqUrl);
                    setTimeout(() => {
                      this.recoverDshWebviewIfHijacked('load_intercept_blank');
                    }, 50);
                    return true;
                  }
                  return false;
                }
                if (!this.isAllowedDshUrl(reqUrl)) {
                  hilog.warn(0x3F00, 'Index', '[DshGuard] Blocked external main-frame hijack on DSH WebView: %{public}s', reqUrl);
                  if (reqUrl.startsWith('http://') || reqUrl.startsWith('https://')) {
                    this.swaiWebBridge.openUrl(reqUrl);
                  }
                  return true;
                }
              } catch (e) {
                hilog.warn(0x3F00, 'Index', '[DshGuard] onLoadIntercept error: %{public}s', JSON.stringify(e));
              }
              return false;
            })
            .multiWindowAccess(false)
            .mixedMode(MixedMode.All)
            .zoomAccess(true)
            .overviewModeAccess(true)
            .metaViewport(true)
            .horizontalScrollBarAccess(true)
            .verticalScrollBarAccess(true)
            .overScrollMode(OverScrollMode.ALWAYS)
            .onControllerAttached(() => {
              this.dshWebAttached = true;
              const pending = this.pendingDshUrl;
              if (pending.length > 0) {
                this.pendingDshUrl = '';
                this.loadDshUrl(pending);
              }
            })
            .onPageBegin(() => {
              this.isDshLoading = true;
              try {
                this.dshWebviewController.runJavaScript(`
                  (function() {
                    if (window.__swaiShimInjected) return;
                    window.__swaiShimInjected = true;
                    function openExternal(url) {
                      if (!url || url === 'about:blank') return;
                      if (window.swaiBridge && typeof window.swaiBridge.openUrl === 'function') {
                        window.swaiBridge.openUrl(url);
                      } else {
                        var retries = 0;
                        var t = setInterval(function() {
                          retries++;
                          if (window.swaiBridge && typeof window.swaiBridge.openUrl === 'function') {
                            clearInterval(t);
                            window.swaiBridge.openUrl(url);
                          } else if (retries > 30) {
                            clearInterval(t);
                          }
                        }, 100);
                      }
                    }
                    var origOpen = window.open;
                    window.open = function(url, target, features) {
                      console.log('[SwaiShim] window.open intercepted:', url, target);
                      var dummy = {
                        closed: false,
                        opener: null,
                        location: {
                          _href: url || '',
                          replace: function(newUrl) {
                            console.log('[SwaiShim] dummy.location.replace:', newUrl);
                            dummy.location._href = newUrl;
                            openExternal(newUrl);
                          },
                          assign: function(newUrl) { dummy.location.replace(newUrl); },
                          reload: function() {},
                          get href() { return dummy.location._href; },
                          set href(newUrl) { dummy.location.replace(newUrl); },
                          toString: function() { return dummy.location._href; }
                        },
                        close: function() { dummy.closed = true; },
                        focus: function() {},
                        blur: function() {},
                        postMessage: function() {}
                      };
                      if (url && url !== 'about:blank') {
                        openExternal(url);
                      }
                      return dummy;
                    };
                  })();
                `);
              } catch (e) {
                // ignore
              }
            })
            .onFirstContentfulPaint(() => {
              this.markDshUiReady('fcp');
            })
            .onPageEnd((event) => {
              const endedUrl = event?.url || '';
              if (this.isDshReady && this.dshEnginePort > 0 && !this.isAllowedDshUrl(endedUrl)) {
                hilog.warn(0x3F00, 'Index', '[DshGuard] DSH WebView ended on non-DSH URL (%{public}s), auto-restoring...', endedUrl);
                this.recoverDshWebviewIfHijacked('onPageEnd');
                return;
              }
              this.markDshUiReady('page_end');
            })
            .onRenderExited((event: OnRenderExitedEvent) => {
              this.handleDshRenderExited(event ? event.renderExitReason : -1);
            })
            .onRenderProcessNotResponding((data: RenderProcessNotRespondingData) => {
              const inBg = AppStorage.get<boolean>('appInBackground') === true;
              hilog.warn(0x3F00, 'Index', '[DshHealth] ArkWeb render process not responding (reason=%{public}d, inBackground=%{public}s)',
                data ? data.reason : -1, inBg ? 'true' : 'false');
              if (!inBg && this.activeMainTab === 'dsh') {
                this.recoverDshWebview('render_not_responding');
              } else {
                this.dshRenderNeedsRecover = true;
              }
            })
            .onErrorReceive((event) => {
              let errCode = 0;
              let isMainFrame = false;
              try {
                errCode = event?.error?.getErrorCode() ?? 0;
                isMainFrame = event?.request?.isMainFrame() ?? false;
              } catch (_e) {}
              if (errCode === -3 || (this.isDshReady && !isMainFrame)) {
                return;
              }
              hilog.warn(0x3F00, 'Index', 'DSH webview error (code=%{public}d, mainFrame=%{public}s), scheduling auto retry...',
                errCode, isMainFrame ? 'true' : 'false');
              this.isDshReady = false;
              this.lastLoadedDshUrl = '';
              setTimeout(() => {
                this.startDshAutoLoader();
              }, 300);
            })

          // Instant-Open Native Chat Shell (renders in ~300ms while DSH engine boots in background)
          if (!this.isDshReady) {
            Column() {
              // Top bar
              Row() {
                Row({ space: 8 }) {
                  Circle({ width: 10, height: 10 })
                    .fill(this.dshEnginePort > 0 ? '#10b981' : '#0284c7')
                  Text('Swai · DeepSeek Harness')
                    .fontSize(16)
                    .fontWeight(FontWeight.Bold)
                    .fontColor('#0f172a')
                }
                .layoutWeight(1)

                Row({ space: 8 }) {
                  Button('设置', { type: ButtonType.Normal })
                    .fontSize(12)
                    .height(28)
                    .padding({ left: 10, right: 10 })
                    .borderRadius(14)
                    .backgroundColor('#e0f2fe')
                    .fontColor('#0284c7')
                    .onClick(() => {
                      this.runDeferredInit();
                      this.isSettingsOpen = true;
                    })

                  Button('重试', { type: ButtonType.Normal })
                    .fontSize(12)
                    .height(28)
                    .padding({ left: 10, right: 10 })
                    .borderRadius(14)
                    .backgroundColor('#f1f5f9')
                    .fontColor('#475569')
                    .onClick(() => {
                      this.reloadDsh();
                    })
                }
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 14, bottom: 12 })
              .backgroundColor('#ffffff')
              .border({ width: { bottom: 0.6 }, color: '#e2e8f0' })

              // Center live status + lightweight skeleton preview
              Column({ space: 18 }) {
                Column({ space: 10 }) {
                  LoadingProgress()
                    .width(42)
                    .height(42)
                    .color('#0284c7')

                  Text(this.dshLoadingStatusText)
                    .fontSize(17)
                    .fontWeight(FontWeight.Bold)
                    .fontColor('#0f172a')

                  Text(this.dshLoadingDetailText)
                    .fontSize(12)
                    .fontColor('#64748b')
                    .textAlign(TextAlign.Center)
                }
                .padding({ top: 20, bottom: 12 })

                // Subtle chat skeleton placeholders
                Column({ space: 10 }) {
                  Row()
                    .width('72%')
                    .height(14)
                    .borderRadius(7)
                    .backgroundColor('#e2e8f0')
                  Row()
                    .width('92%')
                    .height(14)
                    .borderRadius(7)
                    .backgroundColor('#eef2f7')
                  Row()
                    .width('56%')
                    .height(14)
                    .borderRadius(7)
                    .backgroundColor('#eef2f7')
                }
                .width('86%')
                .padding(16)
                .alignItems(HorizontalAlign.Start)
                .backgroundColor('#ffffff')
                .borderRadius(14)
                .border({ width: 0.8, color: '#e2e8f0' })
              }
              .width('100%')
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)

              // Interactive bottom draft bar so user can type immediately while engine finishes starting
              Column({ space: 6 }) {
                if (this.instantDraftText.trim().length > 0) {
                  Text('✓ 草稿已暂存，界面就绪后将自动填入')
                    .fontSize(11)
                    .fontColor('#0284c7')
                    .width('100%')
                    .padding({ left: 4 })
                }
                Row({ space: 8 }) {
                  TextInput({
                    placeholder: '正在后台唤醒引擎，现在即可先输入想法...',
                    text: this.instantDraftText
                  })
                    .layoutWeight(1)
                    .height(42)
                    .fontSize(14)
                    .backgroundColor('#f8fafc')
                    .borderRadius(21)
                    .padding({ left: 16, right: 16 })
                    .onChange((val: string) => {
                      this.instantDraftText = val;
                    })
                }
                .width('100%')
              }
              .width('100%')
              .padding({ left: 14, right: 14, top: 10, bottom: 16 })
              .backgroundColor('#ffffff')
              .border({ width: { top: 0.6 }, color: '#e2e8f0' })
            }
            .width('100%')
            .height('100%')
            .backgroundColor('#f8fafc')
          }
        }
        .width('100%')
        .height('100%')
      } else {
        // Dedicated Browser Home View (returns to Settings if opened from Settings)
        BrowserHomeView({
          showHeader: true,
          onBack: () => {
            this.exitSubpageToParent();
          },
          onLaunchUrl: (url: string) => {
            BrowserManager.getInstance().navigateToUrl(url);
            BrowserPipState.getInstance().setGlow(PipGlowStatus.NORMAL);
            BrowserPipState.getInstance().showExpanded();
          }
        })
        .width('100%')
        .height('100%')
      }

      // 2. Autonomous Draggable Floating Pip / DSH Right Browser Drawer
      BrowserFloatingPip()

      // 3. Full-Screen Settings Page
      SettingsPage({
        isOpen: this.isSettingsOpen,
        shellConnected: this.connected,
        dshReady: this.isDshReady,
        debugPhase: this.debugPhase,
        debugPort: this.debugPort,
        currentActivePage: this.activeMainTab,
        onClose: () => {
          this.isSettingsOpen = false;
        },
        onSelectPage: (page: string) => {
          if (page === 'console' || page === 'browser') {
            this.returnToSettingsOnSubpageBack = true;
            this.isSettingsOpen = false;
            this.switchMainTab(page as ('console' | 'browser'));
          } else if (page === 'dsh') {
            this.returnToSettingsOnSubpageBack = false;
            this.isSettingsOpen = false;
            this.switchMainTab('dsh');
          }
        },
        onOpenUrl: (url: string) => {
          this.isSettingsOpen = false;
          BrowserManager.getInstance().navigateToUrl(url);
          BrowserPipState.getInstance().setGlow(PipGlowStatus.NORMAL);
          BrowserPipState.getInstance().showExpanded();
        },
        onOpenDebugGuide: () => {
          this.runDeferredInit();
          this.isDebugGuideOpen = true;
        },
        onOpenRemoteSsh: () => {
          this.isRemoteSshOpen = true;
        },
        onOpenAbout: () => {
          this.isAboutOpen = true;
        }
      })

      // 5. Developer Debugging Setup Wizard & Status Modal
      DeveloperDebugGuide({
        isOpen: this.isDebugGuideOpen,
        phase: this.debugPhase,
        connected: this.connected,
        host: this.host,
        port: this.debugPort,
        lastPort: this.debugLastPort,
        lastError: this.debugLastError,
        uidVerified: this.uidVerified,
        uidInfo: this.uidInfo,
        publicKey: this.publicKey,
        isBusy: this.busy,
        onClose: () => {
          this.isDebugGuideOpen = false;
        },
        onAutoDetect: () => {
          this.tryAutoConnect();
        },
        onManualConnect: (targetHost: string, targetPort: number) => {
          this.host = targetHost;
          this.port = String(targetPort);
          this.connectWithTarget(targetHost, targetPort);
        },
        onOpenSettings: () => {
          this.openSystemSettings();
        },
        onVerifyUid: () => {
          this.verifyBridgeUid();
        },
        onDisconnect: () => {
          this.disconnectBridge();
        }
      })

      // 6. Remote Devices Manager (SSH & Android ADB, Full-Screen Page)
      RemoteSshPage({
        isOpen: this.isRemoteSshOpen,
        controller: this.remoteSshController,
        onClose: () => {
          this.isRemoteSshOpen = false;
        }
      })

      // 7. About Swai & Update Center (Mika-inspired 3-tier update experience)
      AboutPage({
        isOpen: this.isAboutOpen,
        debugSummaryText: getDebugPhaseSummary(this.connected ? 'connected' : this.debugPhase, this.debugPort).headerText,
        debugPort: this.debugPort,
        dshReady: this.isDshReady,
        onClose: () => {
          this.isAboutOpen = false;
        }
      })

      // 8. WeChat Official Account Feedback Modal (replaces external DSH feedback URL)
      WechatFeedbackDialog({
        isOpen: this.isFeedbackDialogOpen,
        onClose: () => {
          this.isFeedbackDialogOpen = false;
        }
      })

      // 7. Native In-App Config / Text File Viewer & Editor (for DSH "打开配置文件" / xdg-open)
      if (this.isFileViewerOpen) {
        Column() {
          // Unified 48vp Header
          Row({ space: 10 }) {
            Button({ type: ButtonType.Circle }) {
              Text('‹')
                .fontSize(22)
                .fontWeight(FontWeight.Medium)
                .fontColor('#1C1C1E')
                .offset({ y: -1 })
            }
            .width(34)
            .height(34)
            .backgroundColor('#F2F2F7')
            .onClick(() => {
              this.isFileViewerOpen = false;
            })

            Text(this.getFileViewerBasename())
              .fontSize(17)
              .fontWeight(FontWeight.Bold)
              .fontColor('#1C1C1E')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            Button('复制')
              .height(32)
              .fontSize(13)
              .fontColor('#1C1C1E')
              .backgroundColor('#F2F2F7')
              .borderRadius(16)
              .padding({ left: 12, right: 12 })
              .onClick(() => {
                this.swaiWebBridge.copyToClipboard(this.fileViewerContent);
              })

            Button(this.fileViewerDirty ? '保存 *' : '保存')
              .height(32)
              .fontSize(13)
              .fontColor('#FFFFFF')
              .backgroundColor(this.fileViewerDirty ? '#0A59F7' : '#1C1C1E')
              .borderRadius(16)
              .padding({ left: 14, right: 14 })
              .onClick(() => {
                this.saveFileViewerContent();
              })
          }
          .width('100%')
          .height(48)
          .padding({ left: 16, right: 16 })
          .alignItems(VerticalAlign.Center)
          .backgroundColor('#FFFFFF')

          // Path bar
          Text(this.fileViewerPath)
            .width('100%')
            .fontSize(11)
            .fontColor('#6E6E73')
            .padding({ left: 16, right: 16, top: 6, bottom: 8 })
            .backgroundColor('#F7F8FA')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          Divider().color('#E5E5EA').strokeWidth(0.5)

          // Editable monospace YAML/text content
          TextArea({ text: this.fileViewerContent, placeholder: '空文件' })
            .width('100%')
            .layoutWeight(1)
            .fontSize(13)
            .fontColor('#1C1C1E')
            .backgroundColor('#FFFFFF')
            .borderRadius(0)
            .padding({ left: 14, right: 14, top: 12, bottom: 24 })
            .onChange((val: string) => {
              if (val !== this.fileViewerContent) {
                this.fileViewerContent = val;
                this.fileViewerDirty = true;
              }
            })
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#FFFFFF')
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
        .zIndex(920)
      }

    }
    .width('100%')
    .height('100%')
  }
}
