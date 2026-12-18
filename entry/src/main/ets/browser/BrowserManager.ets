/*
 * Central Browser Manager for Swai's in-app ArkWeb Browser.
 * Holds the shared WebviewController, configures Web debugging (CDP 9222),
 * and coordinates PiP overlay attachment and browser session cleanup.
 *
 * Note: Automated browser navigation and WeChat publishing now run inside
 * DSH via rawfile/dsh_bridge/cdp-driver.mjs and wechat-poster.mjs.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import webview from '@ohos.web.webview';
import hilog from '@ohos.hilog';
import { CdpClient } from './CdpClient';

const DOMAIN: number = 0x0001;
const TAG: string = 'BrowserManager';

export class BrowserManager {
  private static instance: BrowserManager | null = null;

  public controller: webview.WebviewController = new webview.WebviewController();
  public cdpClient: CdpClient = new CdpClient();

  public currentUrl: string = 'about:blank';
  public currentTitle: string = '浏览器';
  public isLoading: boolean = false;
  public loadProgress: number = 0;
  public canGoBack: boolean = false;
  public canGoForward: boolean = false;
  public cdpPort: number = 9222;
  public cdpConnected: boolean = false;
  public isControllerAttached: boolean = false;

  private isInitialized: boolean = false;
  private pendingUrl: string = '';
  private protectedDshPort: number = 0;
  private controllerAttachedResolvers: Array<() => void> = [];
  private showOverlayListeners: Array<() => void> = [];

  public setProtectedDshPort(port: number): void {
    if (port > 0) {
      this.protectedDshPort = port;
    }
  }

  public onShowOverlay(listener: () => void): () => void {
    this.showOverlayListeners.push(listener);
    return () => {
      this.showOverlayListeners = this.showOverlayListeners.filter(l => l !== listener);
    };
  }

  public requestShowOverlay(): void {
    for (const listener of this.showOverlayListeners) {
      try {
        listener();
      } catch (_e) {
        // ignore
      }
    }
  }

  public static getInstance(): BrowserManager {
    if (!BrowserManager.instance) {
      BrowserManager.instance = new BrowserManager();
    }
    return BrowserManager.instance;
  }

  public notifyControllerAttached(): void {
    if (!this.isControllerAttached) {
      hilog.info(DOMAIN, TAG, 'WebviewController successfully associated with Web component');
      this.isControllerAttached = true;
    }
    for (const resolve of this.controllerAttachedResolvers) {
      try {
        resolve();
      } catch (_e) {
        // ignore
      }
    }
    this.controllerAttachedResolvers = [];
  }

  public notifyViewDisappear(): void {
    this.isControllerAttached = false;
  }

  /**
   * Navigates the in-app ArkWeb browser to `url`, safely handling cold-start before
   * BrowserView has mounted or bound its WebviewController (avoids first-open about:blank race).
   */
  public navigateToUrl(url: string): void {
    if (!url || url.length === 0 || url === 'about:blank') {
      return;
    }
    this.init(this.cdpPort);
    this.currentUrl = url;
    if (this.isControllerAttached) {
      this.pendingUrl = '';
      try {
        this.controller.loadUrl(url);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'navigateToUrl loadUrl error: %{public}s', JSON.stringify(err));
        this.pendingUrl = url;
      }
    } else {
      this.pendingUrl = url;
    }
  }

  /**
   * Called once in BrowserView.aboutToAppear() to pick the initial Web({ src }) URL.
   */
  public consumeInitialSrc(): string {
    if (this.pendingUrl.length > 0) {
      const target = this.pendingUrl;
      this.pendingUrl = '';
      this.currentUrl = target;
      return target;
    }
    return this.currentUrl || 'about:blank';
  }

  /**
   * Called in BrowserView.onControllerAttached() to flush any URL requested while Web was mounting.
   */
  public consumePendingUrl(): string {
    const target = this.pendingUrl;
    this.pendingUrl = '';
    return target;
  }

  public async ensureControllerAttached(timeoutMs: number = 6000): Promise<boolean> {
    this.init(this.cdpPort);
    if (this.isControllerAttached) {
      return true;
    }
    this.requestShowOverlay();
    return new Promise<boolean>((resolve) => {
      const timer = setTimeout(() => {
        hilog.warn(DOMAIN, TAG, 'Timed out waiting for WebviewController to associate with Web component (%{public}dms)', timeoutMs);
        resolve(this.isControllerAttached);
      }, timeoutMs);

      this.controllerAttachedResolvers.push(() => {
        clearTimeout(timer);
        resolve(true);
      });
    });
  }

  /**
   * Enable Web debugging and listen on port 9222
   */
  public init(port: number = 9222): void {
    if (this.isInitialized) {
      return;
    }
    this.cdpPort = port;
    try {
      webview.WebCookieManager.putAcceptCookieEnabled(true);
      webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
      hilog.info(DOMAIN, TAG, 'WebCookieManager first-party & third-party cookies enabled');
    } catch (cookieErr) {
      hilog.warn(DOMAIN, TAG, 'WebCookieManager cookie enable warning: %{public}s', JSON.stringify(cookieErr));
    }

    try {
      webview.WebviewController.setWebDebuggingAccess(true, this.cdpPort);
      hilog.info(DOMAIN, TAG, 'setWebDebuggingAccess(true, %{public}d) enabled', this.cdpPort);
      this.isInitialized = true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setWebDebuggingAccess failed: %{public}s, retrying default...', JSON.stringify(err));
      try {
        webview.WebviewController.setWebDebuggingAccess(true);
        this.isInitialized = true;
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'Fallback setWebDebuggingAccess failed: %{public}s', JSON.stringify(e));
      }
    }
  }

  /**
   * Attempt to establish the CDP WebSocket connection
   */
  public async ensureCdpConnected(): Promise<boolean> {
    if (this.cdpClient.isReady()) {
      this.cdpConnected = true;
      return true;
    }
    try {
      const excludePrefixes: string[] = [];
      if (this.protectedDshPort > 0) {
        excludePrefixes.push(`http://127.0.0.1:${this.protectedDshPort}`);
        excludePrefixes.push(`http://localhost:${this.protectedDshPort}`);
      }
      const ok = await this.cdpClient.connect(this.cdpPort, excludePrefixes);
      this.cdpConnected = ok;
      if (ok) {
        try {
          await this.cdpClient.send('Emulation.clearDeviceMetricsOverride', {});
          await this.cdpClient.send('Emulation.setTouchEmulationEnabled', { 'enabled': true });
        } catch (_e) {
          // ignore
        }
      }
      return ok;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'ensureCdpConnected error: %{public}s', JSON.stringify(err));
      this.cdpConnected = false;
      return false;
    }
  }

  /**
   * Called by Web component onPageBegin
   */
  public onPageBegin(url: string): void {
    this.isLoading = true;
    this.currentUrl = url;
  }

  /**
   * Called by Web component onPageEnd
   */
  public onPageEnd(url: string): void {
    this.isLoading = false;
    this.currentUrl = url;
    try {
      this.currentTitle = this.controller.getTitle();
      this.canGoBack = this.controller.accessBackward();
      this.canGoForward = this.controller.accessForward();
    } catch (_err) {
      // ignore
    }

    // Try auto-connecting CDP after page initial render
    if (!this.cdpConnected) {
      this.ensureCdpConnected();
    }
  }

  /**
   * Called by Web component onErrorReceive
   */
  public onError(_err: Object): void {
    this.isLoading = false;
  }

  /**
   * Clear browser cache, history, and cookies
   */
  public async clearCacheAndCookies(): Promise<void> {
    try {
      webview.WebCookieManager.clearAllCookiesSync();
      this.controller.removeCache(true);
      this.controller.clearHistory();
      hilog.info(DOMAIN, TAG, 'Browser cache and cookies cleared successfully');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Failed to clear some browser data: %{public}s', JSON.stringify(err));
    }
  }
}
