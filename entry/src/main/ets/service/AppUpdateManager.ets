/*
 * AppUpdateManager: Non-intrusive version check, SemVer comparison,
 * changelog fetching, and Preferences persistence for Swai (HarmonyOS NEXT).
 *
 * Design principles (inspired by Mika's 3-tier update funnel):
 * - Silent deferred check with 24h cooldown (never blocks cold startup, never shows error toasts on auto-check).
 * - Persists cached release & dismissed/skipped versions in Preferences.
 * - Exposes reactive AppStorage state for SettingsPage badge, AboutPage, and UpdateSheet.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

import http from '@ohos.net.http';
import hilog from '@ohos.hilog';
import bundleManager from '@ohos.bundle.bundleManager';
import dataPreferences from '@ohos.data.preferences';
import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { dshHostGetSnapshotNative } from '../common/NativeBridge';

const DOMAIN: number = 0x3F00;
const TAG: string = 'AppUpdateManager';

const PREF_NAME: string = 'swai_app_update_prefs';
const KEY_LAST_CHECKED_AT: string = 'last_checked_at';
const KEY_DISMISSED_BADGE_VERSION: string = 'dismissed_badge_version';
const KEY_SKIPPED_VERSION: string = 'skipped_version';
const KEY_CACHED_LATEST_JSON: string = 'cached_latest_json';
const KEY_CACHED_RELEASES_JSON: string = 'cached_releases_json';

const AUTO_CHECK_INTERVAL_MS: number = 30 * 60 * 1000; // 30 minutes
const RELEASES_CACHE_TTL_MS: number = 10 * 60 * 1000; // 10 minutes
const WEBSITE_VERSION_JSON_URL: string = 'https://shuwei-ai.github.io/swai/version.json';

export const SWAI_REPO_URL: string = 'https://github.com/shuwei-ai/swai';
export const SWAI_RELEASES_URL: string = 'https://github.com/shuwei-ai/swai/releases';
export const SWAI_ISSUES_URL: string = 'https://github.com/shuwei-ai/swai/issues/new';
export const SWAI_WEBSITE_URL: string = 'https://shuwei-ai.github.io/swai/';

const GITHUB_LATEST_API: string = 'https://api.github.com/repos/shuwei-ai/swai/releases/latest';
const GITHUB_RELEASES_API: string = 'https://api.github.com/repos/shuwei-ai/swai/releases?per_page=15';

export type AppUpdateStatus = 'idle' | 'checking' | 'available' | 'up_to_date' | 'error';

export interface AppReleaseInfo {
  tagName: string;
  version: string;
  name: string;
  body: string;
  publishedAt: string;
  publishedDate: string;
  htmlUrl: string;
  hapDownloadUrl: string;
  hapAssetName: string;
  hapSizeBytes: number;
  isPrerelease: boolean;
}

interface GitHubAssetDto {
  name?: string;
  browser_download_url?: string;
  size?: number;
}

interface GitHubReleaseDto {
  tag_name?: string;
  name?: string;
  body?: string;
  published_at?: string;
  html_url?: string;
  prerelease?: boolean;
  draft?: boolean;
  assets?: GitHubAssetDto[];
}

interface HttpFetchResult {
  ok: boolean;
  statusCode: number;
  body: string;
  errorMessage: string;
}

export function normalizeVersion(raw: string): string {
  const trimmed = (raw || '').trim();
  if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
    return trimmed.substring(1).trim();
  }
  return trimmed;
}

/**
 * Compares two SemVer strings (e.g. "1.0.10" vs "1.0.2", "1.0.6" vs "1.0.6-beta.1").
 * Returns > 0 if a > b, < 0 if a < b, 0 if equal.
 */
export function compareVersions(aRaw: string, bRaw: string): number {
  const aNorm = normalizeVersion(aRaw);
  const bNorm = normalizeVersion(bRaw);
  if (aNorm === bNorm) {
    return 0;
  }

  const aDash = aNorm.indexOf('-');
  const bDash = bNorm.indexOf('-');
  const aCoreStr = aDash >= 0 ? aNorm.substring(0, aDash) : aNorm;
  const bCoreStr = bDash >= 0 ? bNorm.substring(0, bDash) : bNorm;
  const aPreStr = aDash >= 0 ? aNorm.substring(aDash + 1) : '';
  const bPreStr = bDash >= 0 ? bNorm.substring(bDash + 1) : '';

  const aParts = aCoreStr.split('.');
  const bParts = bCoreStr.split('.');
  const maxCore = Math.max(aParts.length, bParts.length);

  for (let i = 0; i < maxCore; i++) {
    const aNum = i < aParts.length ? parseInt(aParts[i], 10) : 0;
    const bNum = i < bParts.length ? parseInt(bParts[i], 10) : 0;
    const safeA = isNaN(aNum) ? 0 : aNum;
    const safeB = isNaN(bNum) ? 0 : bNum;
    if (safeA !== safeB) {
      return safeA > safeB ? 1 : -1;
    }
  }

  // Stable release is newer than prerelease with identical core version
  if (aPreStr.length === 0 && bPreStr.length > 0) {
    return 1;
  }
  if (aPreStr.length > 0 && bPreStr.length === 0) {
    return -1;
  }
  if (aPreStr.length === 0 && bPreStr.length === 0) {
    return 0;
  }

  const aPreParts = aPreStr.split('.');
  const bPreParts = bPreStr.split('.');
  const maxPre = Math.max(aPreParts.length, bPreParts.length);
  for (let i = 0; i < maxPre; i++) {
    if (i >= aPreParts.length) {
      return -1;
    }
    if (i >= bPreParts.length) {
      return 1;
    }
    const ap = aPreParts[i];
    const bp = bPreParts[i];
    if (ap === bp) {
      continue;
    }
    const apNum = /^\d+$/.test(ap) ? parseInt(ap, 10) : -1;
    const bpNum = /^\d+$/.test(bp) ? parseInt(bp, 10) : -1;
    if (apNum >= 0 && bpNum >= 0) {
      return apNum > bpNum ? 1 : -1;
    }
    return ap > bp ? 1 : -1;
  }
  return 0;
}

export function formatFileSize(bytes: number): string {
  if (!bytes || bytes <= 0) {
    return '';
  }
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  const kb = bytes / 1024;
  if (kb < 1024) {
    return `${kb.toFixed(1)} KB`;
  }
  const mb = kb / 1024;
  return `${mb.toFixed(1)} MB`;
}

function formatPublishedDate(isoStr: string): string {
  if (!isoStr || isoStr.length < 10) {
    return '';
  }
  return isoStr.substring(0, 10);
}

function parseReleaseDto(dto: GitHubReleaseDto): AppReleaseInfo | null {
  const tagName = (dto.tag_name ?? '').trim();
  if (tagName.length === 0) {
    return null;
  }
  const version = normalizeVersion(tagName);
  let hapDownloadUrl = '';
  let hapAssetName = '';
  let hapSizeBytes = 0;

  if (dto.assets && Array.isArray(dto.assets)) {
    for (let i = 0; i < dto.assets.length; i++) {
      const asset = dto.assets[i];
      const assetName = (asset.name ?? '').trim();
      const assetUrl = (asset.browser_download_url ?? '').trim();
      if (assetName.toLowerCase().endsWith('.hap') && assetUrl.length > 0) {
        hapDownloadUrl = assetUrl;
        hapAssetName = assetName;
        hapSizeBytes = typeof asset.size === 'number' ? asset.size : 0;
        break;
      }
    }
  }

  const publishedAt = (dto.published_at ?? '').trim();
  return {
    tagName: tagName,
    version: version,
    name: (dto.name ?? '').trim() || tagName,
    body: (dto.body ?? '').trim(),
    publishedAt: publishedAt,
    publishedDate: formatPublishedDate(publishedAt),
    htmlUrl: (dto.html_url ?? '').trim() || `${SWAI_RELEASES_URL}/tag/${tagName}`,
    hapDownloadUrl: hapDownloadUrl,
    hapAssetName: hapAssetName,
    hapSizeBytes: hapSizeBytes,
    isPrerelease: Boolean(dto.prerelease)
  };
}

export class AppUpdateManager {
  private static instance: AppUpdateManager = new AppUpdateManager();

  private context: common.UIAbilityContext | undefined = undefined;
  private initialized: boolean = false;
  private currentVersion: string = '1.0.5';
  private currentVersionCode: number = 1000005;

  private status: AppUpdateStatus = 'idle';
  private latestRelease: AppReleaseInfo | null = null;
  private releases: AppReleaseInfo[] = [];
  private releasesLoadedAt: number = 0;
  private releasesLoading: boolean = false;
  private releasesError: string = '';

  private lastCheckedAt: number = 0;
  private lastError: string = '';
  private dismissedBadgeVersion: string = '';
  private skippedVersion: string = '';

  private inFlightCheck: Promise<boolean> | null = null;
  private inFlightReleases: Promise<AppReleaseInfo[]> | null = null;
  private revision: number = 0;

  private constructor() {
    this.ensureAppStorageDefaults();
  }

  static getInstance(): AppUpdateManager {
    return AppUpdateManager.instance;
  }

  private ensureAppStorageDefaults(): void {
    AppStorage.setOrCreate('appUpdateCurrentVersion', this.currentVersion);
    AppStorage.setOrCreate('appUpdateCurrentVersionCode', this.currentVersionCode);
    AppStorage.setOrCreate('appUpdateStatus', this.status);
    AppStorage.setOrCreate('appUpdateHasUpdate', false);
    AppStorage.setOrCreate('appUpdateShowBadge', false);
    AppStorage.setOrCreate('appUpdateLatestVersion', '');
    AppStorage.setOrCreate('appUpdateLastError', '');
    AppStorage.setOrCreate('appUpdateRevision', 0);
  }

  init(ctx: common.UIAbilityContext): void {
    this.context = ctx;
    if (this.initialized) {
      return;
    }
    this.initialized = true;
    this.loadBundleVersion();
    this.loadPersistedState().catch((err: Object) => {
      hilog.warn(DOMAIN, TAG, 'loadPersistedState failed: %{public}s', `${err}`);
    });
  }

  private loadBundleVersion(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (info && info.versionName && info.versionName.trim().length > 0) {
        this.currentVersion = normalizeVersion(info.versionName);
      }
      if (info && typeof info.versionCode === 'number' && info.versionCode > 0) {
        this.currentVersionCode = info.versionCode;
      }
      hilog.info(
        DOMAIN,
        TAG,
        'Loaded bundle version: %{public}s (build %{public}d)',
        this.currentVersion,
        this.currentVersionCode
      );
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getBundleInfoForSelfSync failed, using fallback: %{public}s', `${err}`);
    }
    this.syncAppStorage();
  }

  private async getPrefs(): Promise<dataPreferences.Preferences | null> {
    const ctx = this.context ?? AppStorage.get<common.UIAbilityContext>('abilityContext');
    if (!ctx) {
      return null;
    }
    try {
      return await dataPreferences.getPreferences(ctx, PREF_NAME);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getPreferences failed: %{public}s', `${err}`);
      return null;
    }
  }

  private async loadPersistedState(): Promise<void> {
    const pref = await this.getPrefs();
    if (!pref) {
      return;
    }
    try {
      this.lastCheckedAt = (await pref.get(KEY_LAST_CHECKED_AT, 0)) as number;
      this.dismissedBadgeVersion = (await pref.get(KEY_DISMISSED_BADGE_VERSION, '')) as string;
      this.skippedVersion = (await pref.get(KEY_SKIPPED_VERSION, '')) as string;

      const cachedLatestStr = (await pref.get(KEY_CACHED_LATEST_JSON, '')) as string;
      if (cachedLatestStr && cachedLatestStr.length > 0) {
        try {
          const parsed = JSON.parse(cachedLatestStr) as AppReleaseInfo;
          if (parsed && typeof parsed.version === 'string' && parsed.version.length > 0) {
            this.latestRelease = parsed;
            if (compareVersions(parsed.version, this.currentVersion) > 0) {
              this.status = 'available';
            } else {
              this.status = 'up_to_date';
            }
          }
        } catch (_parseErr) {
          // Ignore malformed cache
        }
      }

      const cachedReleasesStr = (await pref.get(KEY_CACHED_RELEASES_JSON, '')) as string;
      if (cachedReleasesStr && cachedReleasesStr.length > 0) {
        try {
          const parsedList = JSON.parse(cachedReleasesStr) as AppReleaseInfo[];
          if (Array.isArray(parsedList)) {
            this.releases = parsedList;
          }
        } catch (_parseListErr) {
          // Ignore malformed cache
        }
      }
      this.syncAppStorage();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'read persisted prefs failed: %{public}s', `${err}`);
    }
  }

  private async persistState(): Promise<void> {
    const pref = await this.getPrefs();
    if (!pref) {
      return;
    }
    try {
      await pref.put(KEY_LAST_CHECKED_AT, this.lastCheckedAt);
      await pref.put(KEY_DISMISSED_BADGE_VERSION, this.dismissedBadgeVersion);
      await pref.put(KEY_SKIPPED_VERSION, this.skippedVersion);
      if (this.latestRelease) {
        await pref.put(KEY_CACHED_LATEST_JSON, JSON.stringify(this.latestRelease));
      }
      if (this.releases.length > 0) {
        await pref.put(KEY_CACHED_RELEASES_JSON, JSON.stringify(this.releases));
      }
      await pref.flush();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'persistState failed: %{public}s', `${err}`);
    }
  }

  private syncAppStorage(): void {
    const hasUpdate = this.hasUpdateAvailable();
    const showBadge = this.shouldShowBadge();
    const latestVersion = this.latestRelease ? this.latestRelease.version : '';

    this.revision += 1;
    AppStorage.setOrCreate('appUpdateCurrentVersion', this.currentVersion);
    AppStorage.setOrCreate('appUpdateCurrentVersionCode', this.currentVersionCode);
    AppStorage.setOrCreate('appUpdateStatus', this.status);
    AppStorage.setOrCreate('appUpdateHasUpdate', hasUpdate);
    AppStorage.setOrCreate('appUpdateShowBadge', showBadge);
    AppStorage.setOrCreate('appUpdateLatestVersion', latestVersion);
    AppStorage.setOrCreate('appUpdateLastError', this.lastError);
    AppStorage.setOrCreate('appUpdateRevision', this.revision);
  }

  getCurrentVersion(): string {
    return this.currentVersion;
  }

  getCurrentVersionCode(): number {
    return this.currentVersionCode;
  }

  getStatus(): AppUpdateStatus {
    return this.status;
  }

  getLatestRelease(): AppReleaseInfo | null {
    return this.latestRelease;
  }

  getReleases(): AppReleaseInfo[] {
    return this.releases;
  }

  isReleasesLoading(): boolean {
    return this.releasesLoading;
  }

  getReleasesError(): string {
    return this.releasesError;
  }

  getLastCheckedAt(): number {
    return this.lastCheckedAt;
  }

  getLastError(): string {
    return this.lastError;
  }

  getSkippedVersion(): string {
    return this.skippedVersion;
  }

  hasUpdateAvailable(): boolean {
    if (!this.latestRelease) {
      return false;
    }
    return compareVersions(this.latestRelease.version, this.currentVersion) > 0;
  }

  /**
   * Controls the red dot on SettingsPage "关于 Swai".
   * Dismissed when the user taps "以后再说" or "忽略此版本" for the current latest version,
   * and lights up again automatically once a newer version is released.
   */
  shouldShowBadge(): boolean {
    if (!this.hasUpdateAvailable() || !this.latestRelease) {
      return false;
    }
    const ver = this.latestRelease.version;
    if (this.dismissedBadgeVersion === ver || this.skippedVersion === ver) {
      return false;
    }
    return true;
  }

  /**
   * Called when user taps "以后再说" on UpdateSheet:
   * clears the entry red dot for this version while keeping "X.Y.Z 可更新" visible in AboutPage.
   */
  dismissBadgeForCurrentUpdate(): void {
    if (!this.latestRelease) {
      return;
    }
    this.dismissedBadgeVersion = this.latestRelease.version;
    this.syncAppStorage();
    this.persistState().catch(() => {});
  }

  /**
   * Called when user explicitly chooses "忽略此版本".
   */
  skipVersion(version: string): void {
    const norm = normalizeVersion(version);
    if (norm.length === 0) {
      return;
    }
    this.skippedVersion = norm;
    this.dismissedBadgeVersion = norm;
    this.syncAppStorage();
    this.persistState().catch(() => {});
  }

  private async httpGetJson(url: string): Promise<HttpFetchResult> {
    const req = http.createHttp();
    try {
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 8000,
        readTimeout: 10000,
        header: {
          'Accept': 'application/vnd.github+json',
          'User-Agent': `Swai-HarmonyOS/${this.currentVersion}`
        }
      });
      const code = resp.responseCode;
      const bodyStr = typeof resp.result === 'string' ? resp.result : `${resp.result ?? ''}`;
      if (code >= 200 && code < 300) {
        return {
          ok: true,
          statusCode: code,
          body: bodyStr,
          errorMessage: ''
        };
      }
      if (code === 403 || code === 429) {
        return {
          ok: false,
          statusCode: code,
          body: bodyStr,
          errorMessage: 'GitHub API 请求受限，请稍后再试'
        };
      }
      return {
        ok: false,
        statusCode: code,
        body: bodyStr,
        errorMessage: `服务器响应异常 (${code})`
      };
    } catch (err) {
      const msg = `${err}`;
      hilog.warn(DOMAIN, TAG, 'httpGetJson error for %{public}s: %{public}s', url, msg);
      return {
        ok: false,
        statusCode: 0,
        body: '',
        errorMessage: '网络连接失败，请检查网络或代理设置'
      };
    } finally {
      try {
        req.destroy();
      } catch (_destroyErr) {
        // Ignore destroy failure
      }
    }
  }

  /**
   * Checks for new Swai releases on GitHub.
   * @param force If false, respects 24h cooldown and fails silently (preserving cached state).
   * @returns true if a newer version is available.
   */
  async checkForUpdates(force: boolean = false): Promise<boolean> {
    if (!force && this.lastCheckedAt > 0 && (Date.now() - this.lastCheckedAt) < AUTO_CHECK_INTERVAL_MS) {
      hilog.info(DOMAIN, TAG, 'Skipping auto update check (within 30m cooldown)');
      return this.hasUpdateAvailable();
    }

    if (this.inFlightCheck) {
      return this.inFlightCheck;
    }

    const runCheck = async (): Promise<boolean> => {
      const prevStatus = this.status;
      this.status = 'checking';
      this.lastError = '';
      this.syncAppStorage();

      // For silent auto-checks, probe lightweight website version.json first to avoid GitHub API rate limits.
      if (!force) {
        const siteRes = await this.httpGetJson(WEBSITE_VERSION_JSON_URL);
        if (siteRes.ok) {
          try {
            const siteObj = JSON.parse(siteRes.body) as Record<string, Object>;
            const siteVer = normalizeVersion(String(siteObj['version'] || ''));
            if (siteVer.length > 0 && compareVersions(siteVer, this.currentVersion) <= 0) {
              this.lastCheckedAt = Date.now();
              this.status = 'up_to_date';
              this.lastError = '';
              hilog.info(DOMAIN, TAG, 'Website version.json up-to-date: current=%{public}s site=%{public}s', this.currentVersion, siteVer);
              this.syncAppStorage();
              await this.persistState();
              return false;
            }
          } catch (_siteParseErr) {
            // Fall through to GitHub Releases API
          }
        }
      }

      let res = await this.httpGetJson(GITHUB_LATEST_API);
      let parsedRelease: AppReleaseInfo | null = null;

      if (res.ok) {
        try {
          const dto = JSON.parse(res.body) as GitHubReleaseDto;
          parsedRelease = parseReleaseDto(dto);
        } catch (parseErr) {
          hilog.warn(DOMAIN, TAG, 'Failed to parse latest release JSON: %{public}s', `${parseErr}`);
        }
      } else if (res.statusCode === 404) {
        // Fallback when only pre-releases exist on the repository
        const listRes = await this.httpGetJson(`${GITHUB_RELEASES_API}`);
        if (listRes.ok) {
          try {
            const dtos = JSON.parse(listRes.body) as GitHubReleaseDto[];
            if (Array.isArray(dtos)) {
              for (let i = 0; i < dtos.length; i++) {
                if (!dtos[i].draft) {
                  parsedRelease = parseReleaseDto(dtos[i]);
                  if (parsedRelease) {
                    break;
                  }
                }
              }
            }
          } catch (_fallbackErr) {}
        }
        res = listRes;
      }

      if (parsedRelease) {
        this.latestRelease = parsedRelease;
        this.lastCheckedAt = Date.now();
        this.lastError = '';
        const isNewer = compareVersions(parsedRelease.version, this.currentVersion) > 0;
        this.status = isNewer ? 'available' : 'up_to_date';
        hilog.info(
          DOMAIN,
          TAG,
          'Update check done: current=%{public}s latest=%{public}s hasUpdate=%{public}s',
          this.currentVersion,
          parsedRelease.version,
          String(isNewer)
        );
        this.syncAppStorage();
        await this.persistState();
        return isNewer;
      }

      // Failure handling: silent on auto-check, explicit error state on manual check
      if (force) {
        this.status = 'error';
        this.lastError = res.errorMessage || '检查更新失败，请稍后重试';
      } else {
        this.status = this.hasUpdateAvailable() ? 'available' : (prevStatus === 'checking' ? 'idle' : prevStatus);
        this.lastError = '';
      }
      this.syncAppStorage();
      return this.hasUpdateAvailable();
    };

    this.inFlightCheck = runCheck().finally(() => {
      this.inFlightCheck = null;
    });
    return this.inFlightCheck;
  }

  /**
   * Fetches full release history for the "更新记录" (Changelog) view.
   */
  async fetchReleaseHistory(force: boolean = false): Promise<AppReleaseInfo[]> {
    if (!force && this.releases.length > 0 && (Date.now() - this.releasesLoadedAt) < RELEASES_CACHE_TTL_MS) {
      return this.releases;
    }

    if (this.inFlightReleases) {
      return this.inFlightReleases;
    }

    const runFetch = async (): Promise<AppReleaseInfo[]> => {
      this.releasesLoading = true;
      this.releasesError = '';
      this.syncAppStorage();

      const res = await this.httpGetJson(GITHUB_RELEASES_API);
      if (res.ok) {
        try {
          const dtos = JSON.parse(res.body) as GitHubReleaseDto[];
          const list: AppReleaseInfo[] = [];
          if (Array.isArray(dtos)) {
            for (let i = 0; i < dtos.length; i++) {
              if (dtos[i].draft) {
                continue;
              }
              const item = parseReleaseDto(dtos[i]);
              if (item) {
                list.push(item);
              }
            }
          }
          this.releases = list;
          this.releasesLoadedAt = Date.now();
          this.releasesError = '';

          // Also refresh latestRelease if list has a newer non-prerelease (or first entry)
          if (list.length > 0) {
            let best: AppReleaseInfo = list[0];
            for (let i = 0; i < list.length; i++) {
              if (!list[i].isPrerelease) {
                best = list[i];
                break;
              }
            }
            if (!this.latestRelease || compareVersions(best.version, this.latestRelease.version) > 0) {
              this.latestRelease = best;
              this.status = compareVersions(best.version, this.currentVersion) > 0 ? 'available' : 'up_to_date';
            }
          }
          await this.persistState();
        } catch (parseErr) {
          this.releasesError = '更新记录解析失败';
          hilog.warn(DOMAIN, TAG, 'fetchReleaseHistory parse error: %{public}s', `${parseErr}`);
        }
      } else {
        this.releasesError = res.errorMessage || '加载更新记录失败';
      }

      this.releasesLoading = false;
      this.syncAppStorage();
      return this.releases;
    };

    this.inFlightReleases = runFetch().finally(() => {
      this.inFlightReleases = null;
    });
    return this.inFlightReleases;
  }

  /**
   * Builds structured diagnostic info for GitHub issue reporting.
   */
  buildDiagnosticInfo(debugSummaryText: string, debugPort: number, dshReady: boolean): string {
    let dshDiag = `- DSH 引擎: ${dshReady ? '已就绪' : '未就绪'}`;
    let bridgeDiag = '';
    try {
      const snap = dshHostGetSnapshotNative();
      if (snap) {
        if (snap.port > 0) {
          dshDiag = `- DSH 引擎: ${dshReady ? '已就绪' : snap.phase} (port ${snap.port})`;
        }
        const bPort = snap.bridgePort ?? 0;
        const bErr = snap.bridgeError ?? '';
        if (bPort > 0) {
          bridgeDiag = `- 工具桥: 127.0.0.1:${bPort}`;
        } else if (bErr.length > 0) {
          bridgeDiag = `- 工具桥: 启动失败 (${bErr})`;
        } else if (dshReady) {
          bridgeDiag = '- 工具桥: 未监听';
        }
      }
    } catch (_e) {
      // ignore snapshot failure in diagnostics
    }
    const lines: string[] = [
      '### Swai 诊断信息',
      `- 应用版本: v${this.currentVersion} (Build ${this.currentVersionCode})`,
      `- 系统版本: ${deviceInfo.osFullName || deviceInfo.distributionOSVersion || 'HarmonyOS NEXT'}`,
      `- 设备型号: ${deviceInfo.marketName || deviceInfo.productModel || 'Unknown'} (${deviceInfo.deviceType || 'phone'})`,
      `- 无线调试: ${debugSummaryText}${debugPort > 0 ? ` (port ${debugPort})` : ''}`,
      dshDiag
    ];
    if (bridgeDiag.length > 0) {
      lines.push(bridgeDiag);
    }
    if (this.latestRelease) {
      lines.push(`- 远端最新版本: ${this.latestRelease.tagName}`);
    }
    return lines.join('\n');
  }
}
