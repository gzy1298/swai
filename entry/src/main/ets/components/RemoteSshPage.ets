/*
 * RemoteSshPage: Full-screen HarmonyOS multi-device remote manager (SSH & Android ADB TCP/IP).
 * Follows the unified Swai full-screen settings page language (grey surface + white 20vp cards +
 * 48vp native top navigation bar, matching SettingsPage / AboutPage / DeveloperDebugGuide).
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import {
  AgentConfigStore,
  generateAdbDeviceId,
  generateRemoteServerId,
  normalizeAdbTmpDir
} from '../agent/AgentConfigStore';
import { RemoteBashTool } from '../agent/tools/RemoteBashTool';
import { UsbAdbBootstrapper } from '../common/UsbAdbBootstrapper';
import {
  AdbDeviceConfig,
  RemoteDeviceKind,
  RemoteDeviceListItem,
  RemoteServerConfig
} from '../agent/types';

export interface AdbConnectionTestResult {
  ok: boolean;
  summary: string;
  androidModel?: string;
  error?: string;
  reason?: string;
}

export type AdbConnectionTester = (
  device: AdbDeviceConfig,
  timeoutSeconds?: number
) => Promise<AdbConnectionTestResult>;

let customAdbConnectionTester: AdbConnectionTester | null = null;

/**
 * Registers the native ADB connection tester (wired by RemoteAdbTool once native adb_client is loaded).
 */
export function registerAdbConnectionTester(tester: AdbConnectionTester | null): void {
  customAdbConnectionTester = tester;
}

export class RemoteSshPageController {
  private backPressHandler?: () => boolean = undefined;

  attach(handler: () => boolean): void {
    this.backPressHandler = handler;
  }

  detach(): void {
    this.backPressHandler = undefined;
  }

  handleBackPress(): boolean {
    if (this.backPressHandler) {
      return this.backPressHandler();
    }
    return false;
  }
}

@Component
export struct RemoteSshPage {
  @Prop @Watch('onOpenChange') isOpen: boolean = false;

  @State private viewMode: 'list' | 'edit' = 'list';
  @State private activeFilter: 'all' | 'ssh' | 'adb' = 'all';

  @State private servers: RemoteServerConfig[] = [];
  @State private defaultServerId: string = '';
  @State private adbDevices: AdbDeviceConfig[] = [];
  @State private defaultAdbDeviceId: string = '';

  // List-mode inline test & delete confirmation states (ssh_ / adb_ id prefixes never collide)
  @State private testingItemId: string = '';
  @State private lastTestItemId: string = '';
  @State private lastTestOk: boolean = false;
  @State private lastTestMessage: string = '';
  @State private pendingDeleteId: string = '';

  // Edit-mode form states
  @State private isNewItem: boolean = true;
  @State private editKind: RemoteDeviceKind = 'ssh';
  @State private editId: string = '';
  @State private editName: string = '';
  @State private editDescription: string = '';
  @State private editEnabled: boolean = true;
  @State private editHost: string = '';
  @State private editPort: string = '22';
  @State private editUser: string = '';
  @State private editPassword: string = '';
  @State private editWorkDir: string = '';
  @State private editPrivateKeyPem: string = '';
  @State private editFingerprint: string = '';
  @State private editTmpDir: string = '/data/local/tmp';
  @State private editAndroidModel: string = '';
  @State private editMakeDefault: boolean = false;
  @State private showAdvancedAuth: boolean = false;
  @State private formTesting: boolean = false;
  @State private formTestOk: boolean = false;
  @State private formTestResult: string = '';
  @State private usbBootstrapping: boolean = false;
  @State private usbBootstrapOk: boolean = false;
  @State private usbBootstrapMessage: string = '';

  controller?: RemoteSshPageController = undefined;
  onClose?: () => void = undefined;

  aboutToAppear(): void {
    if (this.controller) {
      this.controller.attach((): boolean => this.handleBackPress());
    }
    this.syncStore();
  }

  aboutToDisappear(): void {
    if (this.controller) {
      this.controller.detach();
    }
  }

  private handleBackPress(): boolean {
    if (!this.isOpen) {
      return false;
    }
    if (this.viewMode === 'edit') {
      this.viewMode = 'list';
      this.formTestResult = '';
      this.usbBootstrapMessage = '';
      return true;
    }
    if (this.onClose) {
      this.onClose();
      return true;
    }
    return false;
  }

  onOpenChange(): void {
    if (this.isOpen) {
      this.viewMode = 'list';
      this.pendingDeleteId = '';
      this.syncStore();
    }
  }

  private syncStore(): void {
    this.refreshFromStore();
    const store = AgentConfigStore.getInstance();
    if (!store.isLoaded()) {
      try {
        const ctx = getContext(this) as common.Context;
        store.ensureLoaded(ctx).then(() => {
          this.refreshFromStore();
        }).catch(() => {});
      } catch (_err) {}
    }
  }

  private refreshFromStore(): void {
    const store = AgentConfigStore.getInstance();
    const sshState = store.getStoreState();
    const adbState = store.getAdbStoreState();
    this.servers = sshState.servers;
    this.defaultServerId = sshState.defaultServerId;
    this.adbDevices = adbState.devices;
    this.defaultAdbDeviceId = adbState.defaultDeviceId;
  }

  private hasHiShPreset(): boolean {
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].host === '127.0.0.1' && this.servers[i].port === 2222) {
        return true;
      }
    }
    return false;
  }

  private getEnabledSshCount(): number {
    let count = 0;
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].enabled) {
        count += 1;
      }
    }
    return count;
  }

  private getEnabledAdbCount(): number {
    let count = 0;
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].enabled) {
        count += 1;
      }
    }
    return count;
  }

  private getTotalDeviceCount(): number {
    return this.servers.length + this.adbDevices.length;
  }

  private getFilteredItems(): RemoteDeviceListItem[] {
    const out: RemoteDeviceListItem[] = [];
    if (this.activeFilter === 'all' || this.activeFilter === 'ssh') {
      for (let i = 0; i < this.servers.length; i++) {
        const srv = this.servers[i];
        out.push({
          kind: 'ssh',
          id: srv.id,
          ssh: srv
        });
      }
    }
    if (this.activeFilter === 'all' || this.activeFilter === 'adb') {
      for (let i = 0; i < this.adbDevices.length; i++) {
        const dev = this.adbDevices[i];
        out.push({
          kind: 'adb',
          id: dev.id,
          adb: dev
        });
      }
    }
    return out;
  }

  private getAuthBadgeLabel(srv: RemoteServerConfig): string {
    const mode = RemoteBashTool.getAuthMode(srv);
    if (mode === 'password+key') {
      return '密码+密钥';
    }
    if (mode === 'key') {
      return '私钥';
    }
    if (mode === 'password') {
      return '密码';
    }
    return '未设凭据';
  }

  private openAddForm(kind: RemoteDeviceKind, prefillHiSh: boolean): void {
    this.isNewItem = true;
    this.editKind = prefillHiSh ? 'ssh' : kind;
    this.editId = this.editKind === 'adb' ? generateAdbDeviceId() : generateRemoteServerId();
    this.editEnabled = true;
    this.editMakeDefault = this.editKind === 'adb'
      ? this.adbDevices.length === 0
      : this.servers.length === 0;
    this.editPrivateKeyPem = '';
    this.editFingerprint = '';
    this.editTmpDir = '/data/local/tmp';
    this.editAndroidModel = '';
    this.showAdvancedAuth = false;
    this.formTesting = false;
    this.formTestOk = false;
    this.formTestResult = '';
    this.usbBootstrapping = false;
    this.usbBootstrapOk = false;
    this.usbBootstrapMessage = '';
    this.pendingDeleteId = '';

    if (prefillHiSh) {
      this.editName = 'HiSH 本地 Linux';
      this.editDescription = '本机 HiSH Linux 环境';
      this.editHost = '127.0.0.1';
      this.editPort = '2222';
      this.editUser = 'root';
      this.editPassword = 'swai123';
      this.editWorkDir = '/root';
    } else {
      this.editName = '';
      this.editDescription = '';
      this.editHost = '';
      this.editPort = this.editKind === 'adb' ? '5555' : '22';
      this.editUser = '';
      this.editPassword = '';
      this.editWorkDir = '';
    }
    this.viewMode = 'edit';
  }

  private switchEditKind(nextKind: RemoteDeviceKind): void {
    if (!this.isNewItem || this.editKind === nextKind) {
      return;
    }
    this.editKind = nextKind;
    this.editId = nextKind === 'adb' ? generateAdbDeviceId() : generateRemoteServerId();
    const curPort = this.editPort.trim();
    if (nextKind === 'adb') {
      if (curPort.length === 0 || curPort === '22' || curPort === '2222') {
        this.editPort = '5555';
      }
      this.editMakeDefault = this.adbDevices.length === 0;
    } else {
      if (curPort.length === 0 || curPort === '5555') {
        this.editPort = '22';
      }
      this.editMakeDefault = this.servers.length === 0;
    }
    this.formTestOk = false;
    this.formTestResult = '';
    this.usbBootstrapOk = false;
    this.usbBootstrapMessage = '';
  }

  private openEditSshForm(srv: RemoteServerConfig): void {
    this.isNewItem = false;
    this.editKind = 'ssh';
    this.editId = srv.id;
    this.editName = srv.name;
    this.editDescription = srv.description;
    this.editEnabled = srv.enabled;
    this.editHost = srv.host;
    this.editPort = srv.port > 0 ? `${srv.port}` : '22';
    this.editUser = srv.username;
    this.editPassword = srv.password;
    this.editWorkDir = srv.defaultWorkDir;
    this.editPrivateKeyPem = srv.privateKeyPem;
    this.editFingerprint = srv.expectedFingerprint;
    this.editTmpDir = '/data/local/tmp';
    this.editAndroidModel = '';
    this.editMakeDefault = srv.id === this.defaultServerId;
    this.showAdvancedAuth = srv.privateKeyPem.trim().length > 0 || srv.expectedFingerprint.trim().length > 0;
    this.formTesting = false;
    this.formTestOk = false;
    this.formTestResult = '';
    this.usbBootstrapping = false;
    this.usbBootstrapOk = false;
    this.usbBootstrapMessage = '';
    this.pendingDeleteId = '';
    this.viewMode = 'edit';
  }

  private openEditAdbForm(dev: AdbDeviceConfig): void {
    this.isNewItem = false;
    this.editKind = 'adb';
    this.editId = dev.id;
    this.editName = dev.name;
    this.editDescription = dev.description;
    this.editEnabled = dev.enabled;
    this.editHost = dev.host;
    this.editPort = dev.port > 0 ? `${dev.port}` : '5555';
    this.editUser = '';
    this.editPassword = '';
    this.editWorkDir = '';
    this.editPrivateKeyPem = '';
    this.editFingerprint = '';
    this.editTmpDir = normalizeAdbTmpDir(dev.defaultTmpDir);
    this.editAndroidModel = dev.androidModel;
    this.editMakeDefault = dev.id === this.defaultAdbDeviceId;
    this.showAdvancedAuth = false;
    this.formTesting = false;
    this.formTestOk = false;
    this.formTestResult = '';
    this.usbBootstrapping = false;
    this.usbBootstrapOk = false;
    this.usbBootstrapMessage = '';
    this.pendingDeleteId = '';
    this.viewMode = 'edit';
  }

  private async runUsbTcpipBootstrap(): Promise<void> {
    if (this.usbBootstrapping || this.formTesting) {
      return;
    }
    const parsedPort = parseInt(this.editPort.trim(), 10);
    const targetPort = !Number.isNaN(parsedPort) && parsedPort > 0 && parsedPort <= 65535 ? parsedPort : 5555;

    this.usbBootstrapping = true;
    this.usbBootstrapOk = false;
    this.usbBootstrapMessage = '正在扫描 USB OTG 设备...';
    this.formTestResult = '';

    try {
      const res = await UsbAdbBootstrapper.bootstrapTcpip({
        port: targetPort,
        timeoutSeconds: 30,
        onProgress: (msg: string) => {
          this.usbBootstrapMessage = msg;
        }
      });

      if (res.ok) {
        this.editPort = `${res.port}`;
        if (res.wifiIp.length > 0) {
          this.editHost = res.wifiIp;
        }
        if (res.androidModelLabel.length > 0) {
          this.editAndroidModel = res.androidModelLabel;
        }
        if (this.editName.trim().length === 0 && res.model.length > 0) {
          this.editName = res.model;
        }
        this.usbBootstrapOk = true;
        if (res.wifiIp.length > 0) {
          this.usbBootstrapMessage = `已开启 ${res.port} 端口并自动填入局域网 IP (${res.wifiIp})，现在可以拔掉数据线，点击「测试连接」或「保存设备」。`;
        } else {
          this.usbBootstrapMessage = `已开启 ${res.port} 端口（未检测到 Wi-Fi IP），请确认老安卓已连入同一 Wi-Fi 后手动填入 IP 再拔线测试。`;
        }
        promptAction.showToast({ message: `已开启 adb tcpip ${res.port}` });
      } else {
        this.usbBootstrapOk = false;
        this.usbBootstrapMessage = res.error.length > 0 ? res.error : `USB 开启 ${targetPort} 失败 (${res.reason})`;
      }
    } catch (err) {
      this.usbBootstrapOk = false;
      this.usbBootstrapMessage = `USB 引导异常: ${err}`;
    } finally {
      this.usbBootstrapping = false;
    }
  }

  private buildDraftSshConfig(): RemoteServerConfig {
    const parsedPort = parseInt(this.editPort.trim(), 10);
    const safePort = !Number.isNaN(parsedPort) && parsedPort > 0 && parsedPort <= 65535 ? parsedPort : 22;
    const host = this.editHost.trim();
    const rawName = this.editName.trim();
    return {
      id: this.editId.trim().length > 0 ? this.editId.trim() : generateRemoteServerId(),
      name: rawName.length > 0 ? rawName : host,
      description: this.editDescription.trim(),
      enabled: this.editEnabled,
      host: host,
      port: safePort,
      username: this.editUser.trim(),
      password: this.editPassword,
      privateKeyPem: this.editPrivateKeyPem,
      defaultWorkDir: this.editWorkDir.trim(),
      expectedFingerprint: this.editFingerprint.trim()
    };
  }

  private buildDraftAdbConfig(): AdbDeviceConfig {
    const parsedPort = parseInt(this.editPort.trim(), 10);
    const safePort = !Number.isNaN(parsedPort) && parsedPort > 0 && parsedPort <= 65535 ? parsedPort : 5555;
    const host = this.editHost.trim();
    const rawName = this.editName.trim();
    return {
      id: this.editId.trim().length > 0 ? this.editId.trim() : generateAdbDeviceId(),
      name: rawName.length > 0 ? rawName : host,
      description: this.editDescription.trim(),
      enabled: this.editEnabled,
      host: host,
      port: safePort,
      defaultTmpDir: normalizeAdbTmpDir(this.editTmpDir),
      androidModel: this.editAndroidModel.trim()
    };
  }

  private async runAdbConnectionTest(dev: AdbDeviceConfig): Promise<AdbConnectionTestResult> {
    if (customAdbConnectionTester === null) {
      return {
        ok: false,
        summary: '',
        reason: 'not_wired',
        error: `配置校验通过 (${dev.host}:${dev.port})，但 Native ADB 客户端尚未接入，待编译接入后即可执行真实握手测活`
      };
    }
    return await customAdbConnectionTester(dev, 20);
  }

  private formatAdbFailureMessage(res: AdbConnectionTestResult): string {
    if (res.reason === 'auth_timeout') {
      return '等待调试授权超时：请在老安卓手机屏幕点击「允许」并勾选「始终允许」，或确认已执行 adb tcpip 5555';
    }
    const errText = (res.error ?? '').trim();
    if (errText.length > 0) {
      return `连接失败: ${errText}`;
    }
    return '连接失败，请检查老手机 IP/端口及是否在同一 Wi-Fi 下';
  }

  private async testDraftConnection(): Promise<void> {
    if (this.editKind === 'adb') {
      const cfg = this.buildDraftAdbConfig();
      if (cfg.host.length === 0) {
        this.formTestOk = false;
        this.formTestResult = '请先填写老安卓手机的局域网 IP / Host';
        return;
      }
      this.formTesting = true;
      this.formTestOk = false;
      this.formTestResult = '正在连接 ADB 端口... 若为首次连接，请在 Android 手机屏幕点击「允许」';
      try {
        const res = await this.runAdbConnectionTest(cfg);
        if (res.ok) {
          if (res.androidModel && res.androidModel.trim().length > 0) {
            this.editAndroidModel = res.androidModel.trim();
          }
          this.formTestOk = true;
          this.formTestResult = `连接成功: ${res.summary.length > 0 ? res.summary : `${cfg.host}:${cfg.port}`}`;
        } else {
          this.formTestOk = false;
          this.formTestResult = this.formatAdbFailureMessage(res);
        }
      } catch (err) {
        this.formTestOk = false;
        this.formTestResult = `连接异常: ${err}`;
      } finally {
        this.formTesting = false;
      }
      return;
    }

    const cfg = this.buildDraftSshConfig();
    if (!cfg.host || !cfg.username || (!cfg.password && !cfg.privateKeyPem.trim())) {
      this.formTestOk = false;
      this.formTestResult = '请先填写 Host、用户名以及密码或 PEM 私钥';
      return;
    }
    this.formTesting = true;
    this.formTestOk = false;
    this.formTestResult = '正在连接...';
    try {
      const res = await RemoteBashTool.testConnection(cfg);
      if (res.ok) {
        const line = (res.output ?? '').trim().split('\n')[0] || '连接成功';
        this.formTestOk = true;
        this.formTestResult = `连接成功: ${line}`;
      } else {
        this.formTestOk = false;
        this.formTestResult = `连接失败: ${res.error || 'Exit ' + res.exitCode}`;
      }
    } catch (err) {
      this.formTestOk = false;
      this.formTestResult = `连接异常: ${err}`;
    } finally {
      this.formTesting = false;
    }
  }

  private async saveDraftDevice(): Promise<void> {
    const ctx = getContext(this) as common.Context;
    if (this.editKind === 'adb') {
      const cfg = this.buildDraftAdbConfig();
      if (cfg.host.length === 0) {
        promptAction.showToast({ message: '请填写 Android 设备局域网 IP / Host' });
        return;
      }
      await AgentConfigStore.getInstance().upsertAdbDevice(ctx, cfg, this.editMakeDefault);
      this.refreshFromStore();
      promptAction.showToast({ message: this.isNewItem ? `已添加 ${cfg.name}` : `已保存 ${cfg.name}` });
      this.viewMode = 'list';
      return;
    }

    const cfg = this.buildDraftSshConfig();
    if (cfg.host.length === 0) {
      promptAction.showToast({ message: '请填写 Host / IP 地址' });
      return;
    }
    if (cfg.username.length === 0) {
      promptAction.showToast({ message: '请填写 SSH 用户名' });
      return;
    }
    await AgentConfigStore.getInstance().upsertRemoteServer(ctx, cfg, this.editMakeDefault);
    this.refreshFromStore();
    promptAction.showToast({ message: this.isNewItem ? `已添加 ${cfg.name}` : `已保存 ${cfg.name}` });
    this.viewMode = 'list';
  }

  private async toggleSshEnabled(srv: RemoteServerConfig, nextEnabled: boolean): Promise<void> {
    const ctx = getContext(this) as common.Context;
    await AgentConfigStore.getInstance().setServerEnabled(ctx, srv.id, nextEnabled);
    this.refreshFromStore();
  }

  private async toggleAdbEnabled(dev: AdbDeviceConfig, nextEnabled: boolean): Promise<void> {
    const ctx = getContext(this) as common.Context;
    await AgentConfigStore.getInstance().setAdbDeviceEnabled(ctx, dev.id, nextEnabled);
    this.refreshFromStore();
  }

  private async makeSshDefault(srv: RemoteServerConfig): Promise<void> {
    const ctx = getContext(this) as common.Context;
    await AgentConfigStore.getInstance().setDefaultServer(ctx, srv.id);
    this.refreshFromStore();
    promptAction.showToast({ message: `已将 "${srv.name}" 设为默认 SSH` });
  }

  private async makeAdbDefault(dev: AdbDeviceConfig): Promise<void> {
    const ctx = getContext(this) as common.Context;
    await AgentConfigStore.getInstance().setDefaultAdbDevice(ctx, dev.id);
    this.refreshFromStore();
    promptAction.showToast({ message: `已将 "${dev.name}" 设为默认 ADB` });
  }

  private async confirmDeleteSsh(srv: RemoteServerConfig): Promise<void> {
    const ctx = getContext(this) as common.Context;
    await AgentConfigStore.getInstance().deleteRemoteServer(ctx, srv.id);
    if (this.lastTestItemId === srv.id) {
      this.lastTestItemId = '';
      this.lastTestMessage = '';
    }
    this.pendingDeleteId = '';
    this.refreshFromStore();
    promptAction.showToast({ message: `已删除 "${srv.name}"` });
  }

  private async confirmDeleteAdb(dev: AdbDeviceConfig): Promise<void> {
    const ctx = getContext(this) as common.Context;
    await AgentConfigStore.getInstance().deleteAdbDevice(ctx, dev.id);
    if (this.lastTestItemId === dev.id) {
      this.lastTestItemId = '';
      this.lastTestMessage = '';
    }
    this.pendingDeleteId = '';
    this.refreshFromStore();
    promptAction.showToast({ message: `已删除 "${dev.name}"` });
  }

  private async testExistingSsh(srv: RemoteServerConfig): Promise<void> {
    if (this.testingItemId.length > 0) {
      return;
    }
    this.testingItemId = srv.id;
    this.lastTestItemId = srv.id;
    this.lastTestOk = false;
    this.lastTestMessage = '正在连接...';
    try {
      const res = await RemoteBashTool.testConnection(srv);
      if (res.ok) {
        const line = (res.output ?? '').trim().split('\n')[0] || '连接成功';
        this.lastTestOk = true;
        this.lastTestMessage = `连接成功: ${line}`;
      } else {
        this.lastTestOk = false;
        this.lastTestMessage = `连接失败: ${res.error || 'Exit ' + res.exitCode}`;
      }
    } catch (err) {
      this.lastTestOk = false;
      this.lastTestMessage = `连接异常: ${err}`;
    } finally {
      this.testingItemId = '';
    }
  }

  private async testExistingAdb(dev: AdbDeviceConfig): Promise<void> {
    if (this.testingItemId.length > 0) {
      return;
    }
    this.testingItemId = dev.id;
    this.lastTestItemId = dev.id;
    this.lastTestOk = false;
    this.lastTestMessage = '正在连接 ADB... 首次连接请在 Android 手机点「允许」';
    try {
      const res = await this.runAdbConnectionTest(dev);
      if (res.ok) {
        this.lastTestOk = true;
        this.lastTestMessage = `连接成功: ${res.summary.length > 0 ? res.summary : `${dev.host}:${dev.port}`}`;
        if (res.androidModel && res.androidModel.trim().length > 0 && res.androidModel.trim() !== dev.androidModel) {
          try {
            const ctx = getContext(this) as common.Context;
            await AgentConfigStore.getInstance().updateAdbDeviceModel(ctx, dev.id, res.androidModel.trim());
            this.refreshFromStore();
          } catch (_err) {}
        }
      } else {
        this.lastTestOk = false;
        this.lastTestMessage = this.formatAdbFailureMessage(res);
      }
    } catch (err) {
      this.lastTestOk = false;
      this.lastTestMessage = `连接异常: ${err}`;
    } finally {
      this.testingItemId = '';
    }
  }

  private getListItemKey(item: RemoteDeviceListItem): string {
    const isDel = item.id === this.pendingDeleteId ? '1' : '0';
    const isTst = item.id === this.testingItemId ? '1' : '0';
    const testMsg = item.id === this.lastTestItemId ? `${this.lastTestOk ? '1' : '0'}:${this.lastTestMessage}` : '';
    if (item.kind === 'ssh' && item.ssh !== undefined) {
      const srv = item.ssh;
      const isDef = srv.id === this.defaultServerId ? '1' : '0';
      return `ssh|${srv.id}|${srv.name}|${srv.description}|${srv.enabled ? '1' : '0'}|${srv.host}:${srv.port}|${srv.username}|${isDef}|${isDel}|${isTst}|${testMsg}`;
    }
    if (item.kind === 'adb' && item.adb !== undefined) {
      const dev = item.adb;
      const isDef = dev.id === this.defaultAdbDeviceId ? '1' : '0';
      return `adb|${dev.id}|${dev.name}|${dev.description}|${dev.enabled ? '1' : '0'}|${dev.host}:${dev.port}|${dev.androidModel}|${isDef}|${isDel}|${isTst}|${testMsg}`;
    }
    return `${item.kind}|${item.id}`;
  }

  private getOverviewTitle(): string {
    const total = this.getTotalDeviceCount();
    if (total === 0) {
      return '支持多台 SSH 主机与 Android ADB 设备';
    }
    return `已配置 ${total} 台 · SSH ${this.getEnabledSshCount()}/${this.servers.length} · ADB ${this.getEnabledAdbCount()}/${this.adbDevices.length}`;
  }

  private getEditPageTitle(): string {
    if (this.editKind === 'adb') {
      return this.isNewItem ? '新增 Android (ADB)' : '编辑 Android (ADB)';
    }
    return this.isNewItem ? '新增 SSH 服务器' : '编辑 SSH 服务器';
  }

  @Builder
  FilterPill(filter: 'all' | 'ssh' | 'adb', label: string) {
    Text(label)
      .fontSize(13)
      .fontWeight(this.activeFilter === filter ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.activeFilter === filter ? $r('sys.color.icon_emphasize') : $r('sys.color.font_secondary'))
      .padding({ left: 14, right: 14, top: 6, bottom: 6 })
      .borderRadius(14)
      .backgroundColor(this.activeFilter === filter
        ? 'rgba(10, 89, 247, 0.12)'
        : $r('sys.color.comp_background_list_card'))
      .onClick(() => {
        this.activeFilter = filter;
      })
  }

  @Builder
  ServerCard(srv: RemoteServerConfig) {
    Column({ space: 10 }) {
      // Top row: SSH badge + server name + badges + enable toggle
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text('SSH')
              .fontSize(10)
              .fontWeight(FontWeight.Bold)
              .fontColor('#0A59F7')
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor('rgba(10, 89, 247, 0.12)')

            Text(srv.name)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(srv.enabled ? $r('sys.color.font_primary') : $r('sys.color.font_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: '52%' })

            if (srv.id === this.defaultServerId) {
              Text('默认')
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.icon_emphasize'))
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                .borderRadius(8)
                .backgroundColor('rgba(10, 89, 247, 0.12)')
            }

            if (!srv.enabled) {
              Text('已停用')
                .fontSize(11)
                .fontColor($r('sys.color.font_tertiary'))
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                .borderRadius(8)
                .backgroundColor($r('sys.color.comp_background_tertiary'))
            }
          }
          .alignItems(VerticalAlign.Center)

          Text(`${srv.username}@${srv.host}:${srv.port} · ${this.getAuthBadgeLabel(srv)}`)
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (srv.description.length > 0) {
            Text(srv.description)
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .onClick(() => {
          this.openEditSshForm(srv);
        })

        Toggle({ type: ToggleType.Switch, isOn: srv.enabled })
          .selectedColor($r('sys.color.icon_emphasize'))
          .onChange((isOn: boolean) => {
            if (isOn !== srv.enabled) {
              this.toggleSshEnabled(srv, isOn);
            }
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Inline test status for this server
      if (this.lastTestItemId === srv.id && this.lastTestMessage.length > 0) {
        Text(this.lastTestMessage)
          .fontSize(12)
          .fontColor(this.lastTestOk ? '#166534' : '#b91c1c')
          .width('100%')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .borderRadius(10)
          .backgroundColor(this.lastTestOk ? '#f0fdf4' : '#fef2f2')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      Divider()
        .color($r('sys.color.comp_divider'))
        .strokeWidth(0.5)

      // Action row or inline delete confirmation
      if (this.pendingDeleteId === srv.id) {
        Row({ space: 8 }) {
          Text(`确认删除 "${srv.name}"？`)
            .fontSize(13)
            .fontColor('#b91c1c')
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          Button('取消')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .borderRadius(10)
            .onClick(() => {
              this.pendingDeleteId = '';
            })

          Button('确认删除')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor('#dc2626')
            .fontColor(Color.White)
            .borderRadius(10)
            .onClick(() => {
              this.confirmDeleteSsh(srv);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else {
        Row({ space: 8 }) {
          Button('编辑')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .borderRadius(10)
            .onClick(() => {
              this.openEditSshForm(srv);
            })

          Button(this.testingItemId === srv.id ? '测试中...' : '测试连接')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .enabled(this.testingItemId.length === 0)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .borderRadius(10)
            .onClick(() => {
              this.testExistingSsh(srv);
            })

          if (srv.id !== this.defaultServerId && srv.enabled) {
            Button('设为默认')
              .height(30)
              .fontSize(12)
              .padding({ left: 12, right: 12 })
              .backgroundColor('rgba(10, 89, 247, 0.10)')
              .fontColor($r('sys.color.icon_emphasize'))
              .borderRadius(10)
              .onClick(() => {
                this.makeSshDefault(srv);
              })
          }

          Blank()

          Button('删除')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor('rgba(220, 38, 38, 0.08)')
            .fontColor('#dc2626')
            .borderRadius(10)
            .onClick(() => {
              this.pendingDeleteId = srv.id;
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderRadius(20)
    .border({
      width: srv.id === this.defaultServerId && srv.enabled ? 1 : 0,
      color: srv.id === this.defaultServerId && srv.enabled ? 'rgba(10, 89, 247, 0.35)' : Color.Transparent
    })
  }

  @Builder
  AdbDeviceCard(dev: AdbDeviceConfig) {
    Column({ space: 10 }) {
      // Top row: ADB badge + device name + badges + enable toggle
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text('ADB')
              .fontSize(10)
              .fontWeight(FontWeight.Bold)
              .fontColor('#0F766E')
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor('rgba(15, 118, 110, 0.12)')

            Text(dev.name)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(dev.enabled ? $r('sys.color.font_primary') : $r('sys.color.font_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: '52%' })

            if (dev.id === this.defaultAdbDeviceId) {
              Text('默认')
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor('#0F766E')
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                .borderRadius(8)
                .backgroundColor('rgba(15, 118, 110, 0.12)')
            }

            if (!dev.enabled) {
              Text('已停用')
                .fontSize(11)
                .fontColor($r('sys.color.font_tertiary'))
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                .borderRadius(8)
                .backgroundColor($r('sys.color.comp_background_tertiary'))
            }
          }
          .alignItems(VerticalAlign.Center)

          Text(`${dev.host}:${dev.port} · ${dev.androidModel.length > 0 ? dev.androidModel : 'ADB TCP/IP'}`)
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (dev.description.length > 0) {
            Text(dev.description)
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .onClick(() => {
          this.openEditAdbForm(dev);
        })

        Toggle({ type: ToggleType.Switch, isOn: dev.enabled })
          .selectedColor('#0F766E')
          .onChange((isOn: boolean) => {
            if (isOn !== dev.enabled) {
              this.toggleAdbEnabled(dev, isOn);
            }
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Inline test status for this ADB device
      if (this.lastTestItemId === dev.id && this.lastTestMessage.length > 0) {
        Text(this.lastTestMessage)
          .fontSize(12)
          .fontColor(this.testingItemId === dev.id
            ? '#0369a1'
            : (this.lastTestOk ? '#166534' : '#b91c1c'))
          .width('100%')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .borderRadius(10)
          .backgroundColor(this.testingItemId === dev.id
            ? '#f0f9ff'
            : (this.lastTestOk ? '#f0fdf4' : '#fef2f2'))
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      Divider()
        .color($r('sys.color.comp_divider'))
        .strokeWidth(0.5)

      // Action row or inline delete confirmation
      if (this.pendingDeleteId === dev.id) {
        Row({ space: 8 }) {
          Text(`确认删除 "${dev.name}"？`)
            .fontSize(13)
            .fontColor('#b91c1c')
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          Button('取消')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .borderRadius(10)
            .onClick(() => {
              this.pendingDeleteId = '';
            })

          Button('确认删除')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor('#dc2626')
            .fontColor(Color.White)
            .borderRadius(10)
            .onClick(() => {
              this.confirmDeleteAdb(dev);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else {
        Row({ space: 8 }) {
          Button('编辑')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .borderRadius(10)
            .onClick(() => {
              this.openEditAdbForm(dev);
            })

          Button(this.testingItemId === dev.id ? '测试中...' : '测试连接')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .enabled(this.testingItemId.length === 0)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .borderRadius(10)
            .onClick(() => {
              this.testExistingAdb(dev);
            })

          if (dev.id !== this.defaultAdbDeviceId && dev.enabled) {
            Button('设为默认')
              .height(30)
              .fontSize(12)
              .padding({ left: 12, right: 12 })
              .backgroundColor('rgba(15, 118, 110, 0.10)')
              .fontColor('#0F766E')
              .borderRadius(10)
              .onClick(() => {
                this.makeAdbDefault(dev);
              })
          }

          Blank()

          Button('删除')
            .height(30)
            .fontSize(12)
            .padding({ left: 12, right: 12 })
            .backgroundColor('rgba(220, 38, 38, 0.08)')
            .fontColor('#dc2626')
            .borderRadius(10)
            .onClick(() => {
              this.pendingDeleteId = dev.id;
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderRadius(20)
    .border({
      width: dev.id === this.defaultAdbDeviceId && dev.enabled ? 1 : 0,
      color: dev.id === this.defaultAdbDeviceId && dev.enabled ? 'rgba(15, 118, 110, 0.35)' : Color.Transparent
    })
  }

  @Builder
  ListBody() {
    List({ space: 12 }) {
      // Overview & Quick Action Card
      ListItem() {
        Column({ space: 12 }) {
          Column({ space: 4 }) {
            Text(this.getOverviewTitle())
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))

            Text('AI 可通过 remote_bash（SSH）与 remote_adb（Android）按别名或地址路由，并支持多台设备并发调度。')
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
              .lineHeight(18)
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')

          Row({ space: 10 }) {
            Button({ type: ButtonType.Normal, stateEffect: true }) {
              Row({ space: 6 }) {
                SymbolGlyph($r('sys.symbol.plus'))
                  .fontSize(15)
                  .fontColor([$r('sys.color.font_on_primary')])
                Text('添加 SSH')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_on_primary'))
              }
              .alignItems(VerticalAlign.Center)
            }
            .layoutWeight(1)
            .height(42)
            .backgroundColor($r('sys.color.icon_emphasize'))
            .borderRadius(12)
            .onClick(() => {
              this.openAddForm('ssh', false);
            })

            Button({ type: ButtonType.Normal, stateEffect: true }) {
              Row({ space: 6 }) {
                SymbolGlyph($r('sys.symbol.plus'))
                  .fontSize(15)
                  .fontColor([Color.White])
                Text('添加 ADB')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Color.White)
              }
              .alignItems(VerticalAlign.Center)
            }
            .layoutWeight(1)
            .height(42)
            .backgroundColor('#0F766E')
            .borderRadius(12)
            .onClick(() => {
              this.openAddForm('adb', false);
            })
          }
          .width('100%')

          Button('USB 插线一键开启老安卓 5555')
            .width('100%')
            .height(38)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .backgroundColor('rgba(15, 118, 110, 0.10)')
            .fontColor('#0F766E')
            .border({ width: 1, color: 'rgba(15, 118, 110, 0.25)' })
            .borderRadius(12)
            .onClick(() => {
              this.openAddForm('adb', false);
              void this.runUsbTcpipBootstrap();
            })

          if (!this.hasHiShPreset()) {
            Button('一键预填本机 HiSH Linux (127.0.0.1:2222)')
              .width('100%')
              .height(38)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .backgroundColor('#f0fdf4')
              .fontColor('#166534')
              .border({ width: 1, color: '#bbf7d0' })
              .borderRadius(12)
              .onClick(() => {
                this.openAddForm('ssh', true);
              })
          }
        }
        .width('100%')
        .padding(16)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(20)
      }

      if (this.getTotalDeviceCount() > 0) {
        // Filter pill row
        ListItem() {
          Row({ space: 8 }) {
            this.FilterPill('all', `全部 (${this.getTotalDeviceCount()})`)
            this.FilterPill('ssh', `SSH (${this.servers.length})`)
            this.FilterPill('adb', `ADB (${this.adbDevices.length})`)
          }
          .width('100%')
          .padding({ left: 2, right: 2 })
        }
      }

      if (this.getFilteredItems().length === 0) {
        ListItem() {
          Column({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.doc_plaintext'))
              .fontSize(32)
              .fontColor([$r('sys.color.icon_tertiary')])

            Text(this.activeFilter === 'adb'
              ? '尚未配置 Android ADB 设备'
              : (this.activeFilter === 'ssh' ? '尚未配置 SSH 服务器' : '尚未配置远程设备'))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))

            Text(this.activeFilter === 'adb'
              ? '点击上方「添加 ADB」录入局域网内已开启 adb tcpip 5555 的 Android 设备。'
              : '点击上方按钮添加本机 HiSH、远程 Linux / macOS 服务器或局域网 Android ADB 设备。')
              .fontSize(13)
              .fontColor($r('sys.color.font_secondary'))
              .lineHeight(19)
              .textAlign(TextAlign.Center)
          }
          .width('100%')
          .padding({ left: 24, right: 24, top: 36, bottom: 36 })
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(20)
          .alignItems(HorizontalAlign.Center)
        }
      } else {
        ForEach(this.getFilteredItems(), (item: RemoteDeviceListItem) => {
          ListItem() {
            if (item.kind === 'ssh' && item.ssh !== undefined) {
              this.ServerCard(item.ssh)
            } else if (item.kind === 'adb' && item.adb !== undefined) {
              this.AdbDeviceCard(item.adb)
            }
          }
        }, (item: RemoteDeviceListItem) => this.getListItemKey(item))
      }
    }
    .layoutWeight(1)
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 28 })
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  @Builder
  EditBody() {
    Scroll() {
      Column({ space: 12 }) {
        // Card 0: Device Type Selector (switchable on create, locked on edit)
        if (this.isNewItem) {
          Column({ space: 8 }) {
            Text('设备类型')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')

            Row({ space: 8 }) {
              Button('SSH 服务器')
                .layoutWeight(1)
                .height(40)
                .fontSize(14)
                .fontWeight(this.editKind === 'ssh' ? FontWeight.Medium : FontWeight.Normal)
                .backgroundColor(this.editKind === 'ssh'
                  ? 'rgba(10, 89, 247, 0.14)'
                  : $r('sys.color.comp_background_tertiary'))
                .fontColor(this.editKind === 'ssh'
                  ? $r('sys.color.icon_emphasize')
                  : $r('sys.color.font_secondary'))
                .border({
                  width: this.editKind === 'ssh' ? 1 : 0,
                  color: this.editKind === 'ssh' ? 'rgba(10, 89, 247, 0.35)' : Color.Transparent
                })
                .borderRadius(12)
                .onClick(() => {
                  this.switchEditKind('ssh');
                })

              Button('Android (ADB)')
                .layoutWeight(1)
                .height(40)
                .fontSize(14)
                .fontWeight(this.editKind === 'adb' ? FontWeight.Medium : FontWeight.Normal)
                .backgroundColor(this.editKind === 'adb'
                  ? 'rgba(15, 118, 110, 0.14)'
                  : $r('sys.color.comp_background_tertiary'))
                .fontColor(this.editKind === 'adb'
                  ? '#0F766E'
                  : $r('sys.color.font_secondary'))
                .border({
                  width: this.editKind === 'adb' ? 1 : 0,
                  color: this.editKind === 'adb' ? 'rgba(15, 118, 110, 0.35)' : Color.Transparent
                })
                .borderRadius(12)
                .onClick(() => {
                  this.switchEditKind('adb');
                })
            }
            .width('100%')
          }
          .width('100%')
          .padding(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(20)
        } else {
          Row({ space: 8 }) {
            Text(this.editKind === 'adb' ? 'ADB' : 'SSH')
              .fontSize(11)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.editKind === 'adb' ? '#0F766E' : '#0A59F7')
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(8)
              .backgroundColor(this.editKind === 'adb'
                ? 'rgba(15, 118, 110, 0.12)'
                : 'rgba(10, 89, 247, 0.12)')

            Text(this.editKind === 'adb' ? 'Android ADB TCP/IP 设备' : 'SSH-2.0 远程服务器')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)

            Text('类型已锁定')
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(16)
          .alignItems(VerticalAlign.Center)
        }

        if (this.isNewItem && this.editKind === 'ssh') {
          Button('一键预填 HiSH 本地 Linux (127.0.0.1:2222)')
            .width('100%')
            .height(42)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .backgroundColor('#f0fdf4')
            .fontColor('#166534')
            .border({ width: 1, color: '#bbf7d0' })
            .borderRadius(14)
            .onClick(() => {
              this.editName = 'HiSH 本地 Linux';
              this.editDescription = '本机 HiSH Linux 环境';
              this.editHost = '127.0.0.1';
              this.editPort = '2222';
              this.editUser = 'root';
              this.editWorkDir = '/root';
              if (!this.editPassword) {
                this.editPassword = 'swai123';
              }
              this.formTestResult = '';
            })
        }

        // Card 1: Basic identity & status
        Column({ space: 12 }) {
          Row({ space: 12 }) {
            Row({ space: 8 }) {
              Text(this.editKind === 'adb' ? '启用此设备' : '启用此服务器')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              Toggle({ type: ToggleType.Switch, isOn: this.editEnabled })
                .selectedColor(this.editKind === 'adb' ? '#0F766E' : $r('sys.color.icon_emphasize'))
                .onChange((isOn: boolean) => {
                  this.editEnabled = isOn;
                })
            }
            .layoutWeight(1)
            .alignItems(VerticalAlign.Center)

            Row({ space: 8 }) {
              Text(this.editKind === 'adb' ? '默认 ADB' : '默认 SSH')
                .fontSize(14)
                .fontColor($r('sys.color.font_primary'))
              Toggle({ type: ToggleType.Switch, isOn: this.editMakeDefault })
                .selectedColor(this.editKind === 'adb' ? '#0F766E' : $r('sys.color.icon_emphasize'))
                .onChange((isOn: boolean) => {
                  this.editMakeDefault = isOn;
                })
            }
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')

          Divider()
            .color($r('sys.color.comp_divider'))
            .strokeWidth(0.5)

          TextInput({
            text: this.editName,
            placeholder: this.editKind === 'adb'
              ? '名称 / 别名 (如 老小米备用机，供 AI 识别)'
              : '名称 / 别名 (如 GPU-L20、HiSH，供 AI 识别)'
          })
            .fontSize(14)
            .width('100%')
            .onChange((v: string) => { this.editName = v; })

          TextInput({
            text: this.editDescription,
            placeholder: this.editKind === 'adb'
              ? '用途说明 (可选，如 自动化挂机 / 微信操作)'
              : '用途说明 (可选，如 训练机 / 部署服务器)'
          })
            .fontSize(14)
            .width('100%')
            .onChange((v: string) => { this.editDescription = v; })
        }
        .width('100%')
        .padding(16)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(20)

        // Card 2: Connection & Credentials (branched by editKind)
        if (this.editKind === 'ssh') {
          Column({ space: 10 }) {
            Text('SSH 连接配置')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.editHost, placeholder: 'Host / IP (如 192.168.1.10)' })
                .fontSize(14)
                .layoutWeight(1)
                .onChange((v: string) => { this.editHost = v; })
              TextInput({ text: this.editPort, placeholder: '22' })
                .type(InputType.Number)
                .fontSize(14)
                .width(88)
                .onChange((v: string) => { this.editPort = v; })
            }
            .width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.editUser, placeholder: '用户名 (如 root)' })
                .fontSize(14)
                .layoutWeight(1)
                .onChange((v: string) => { this.editUser = v; })
              TextInput({ text: this.editWorkDir, placeholder: '默认目录 (如 /root)' })
                .fontSize(14)
                .layoutWeight(1)
                .onChange((v: string) => { this.editWorkDir = v; })
            }
            .width('100%')

            TextInput({ text: this.editPassword, placeholder: 'SSH 密码 (与下方 PEM 私钥至少填一项)' })
              .type(InputType.Password)
              .fontSize(14)
              .width('100%')
              .onChange((v: string) => { this.editPassword = v; })
          }
          .width('100%')
          .padding(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(20)

          // Card 3 (SSH): Advanced Auth (PEM Private Key & Host Fingerprint)
          Column({ space: 10 }) {
            Row() {
              Text(this.showAdvancedAuth ? '收起私钥与主机指纹' : 'PEM 私钥与主机指纹 (可选)')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(16)
                .fontColor([$r('sys.color.icon_tertiary')])
                .rotate({ angle: this.showAdvancedAuth ? 90 : 0 })
            }
            .width('100%')
            .padding({ top: 2, bottom: 2 })
            .onClick(() => {
              this.showAdvancedAuth = !this.showAdvancedAuth;
            })

            if (this.showAdvancedAuth) {
              TextArea({
                text: this.editPrivateKeyPem,
                placeholder: 'RSA PEM 私钥 (-----BEGIN ... PRIVATE KEY-----)'
              })
                .fontSize(12)
                .width('100%')
                .height(120)
                .onChange((v: string) => { this.editPrivateKeyPem = v; })

              TextInput({
                text: this.editFingerprint,
                placeholder: '预期主机指纹 SHA256:... (留空不固定)'
              })
                .fontSize(13)
                .width('100%')
                .onChange((v: string) => { this.editFingerprint = v; })
            }
          }
          .width('100%')
          .padding(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(20)
        } else {
          // USB OTG One-Click Bootstrap Card (usable for both new setup and post-reboot re-enable)
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              Text('USB OTG 一键开启 5555')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor('#0F766E')
                .layoutWeight(1)
              Text('免电脑 · 拔线可用')
                .fontSize(11)
                .fontColor('#0F766E')
                .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                .borderRadius(8)
                .backgroundColor('rgba(15, 118, 110, 0.10)')
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            Text('用数据线连接老安卓后点击下方按钮，将使用本机同一份 RSA 密钥完成授权、自动读取 Wi-Fi IP/机型并切换为 tcpip:5555。')
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
              .lineHeight(18)
              .width('100%')

            Button(this.usbBootstrapping ? '正在通过 USB 开启 5555...' : 'USB 一键开启 5555')
              .width('100%')
              .height(42)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .enabled(!this.usbBootstrapping && !this.formTesting)
              .backgroundColor('#0F766E')
              .fontColor(Color.White)
              .borderRadius(12)
              .onClick(() => {
                void this.runUsbTcpipBootstrap();
              })

            if (this.usbBootstrapMessage.length > 0) {
              Text(this.usbBootstrapMessage)
                .fontSize(12)
                .fontColor(this.usbBootstrapping
                  ? '#0369a1'
                  : (this.usbBootstrapOk ? '#166534' : '#b91c1c'))
                .width('100%')
                .padding({ left: 10, right: 10, top: 8, bottom: 8 })
                .borderRadius(10)
                .backgroundColor(this.usbBootstrapping
                  ? '#f0f9ff'
                  : (this.usbBootstrapOk ? '#f0fdf4' : '#fef2f2'))
                .lineHeight(18)
            }
          }
          .width('100%')
          .padding(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(20)

          Column({ space: 10 }) {
            Text('ADB TCP/IP 连接配置')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.editHost, placeholder: 'Android 局域网 IP (如 192.168.1.50)' })
                .fontSize(14)
                .layoutWeight(1)
                .onChange((v: string) => { this.editHost = v; })
              TextInput({ text: this.editPort, placeholder: '5555' })
                .type(InputType.Number)
                .fontSize(14)
                .width(88)
                .onChange((v: string) => { this.editPort = v; })
            }
            .width('100%')

            TextInput({ text: this.editTmpDir, placeholder: '远端临时目录 (默认 /data/local/tmp)' })
              .fontSize(14)
              .width('100%')
              .onChange((v: string) => { this.editTmpDir = v; })

            if (this.editAndroidModel.length > 0) {
              Text(`已识别设备: ${this.editAndroidModel}`)
                .fontSize(12)
                .fontColor('#0F766E')
                .width('100%')
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .borderRadius(10)
                .backgroundColor('rgba(15, 118, 110, 0.08)')
            }
          }
          .width('100%')
          .padding(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(20)

          // Card 3 (ADB): Setup & Authorization Guide
          Column({ space: 6 }) {
            Text('连接说明与排障提示')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#0F766E')
              .width('100%')

            Text('1. 免电脑：用 OTG 数据线连上老安卓，点上方「USB 一键开启 5555」并在老手机勾选「始终允许」，完成后即可拔线。\n2. 电脑方式：也可以在电脑执行一次 adb tcpip 5555 后拔线，再手动填老手机局域网 IP。\n3. 华为/小米/OPPO 等老机型建议在开发者选项打开「仅充电模式下允许 ADB」或「USB 调试（安全设置）」防止拔线断开。')
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
              .lineHeight(18)
              .width('100%')
          }
          .width('100%')
          .padding(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(20)
        }

        if (this.formTestResult.length > 0) {
          Text(this.formTestResult)
            .fontSize(13)
            .fontColor(this.formTesting
              ? '#0369a1'
              : (this.formTestOk ? '#166534' : '#b91c1c'))
            .width('100%')
            .padding(12)
            .borderRadius(14)
            .backgroundColor(this.formTesting
              ? '#f0f9ff'
              : (this.formTestOk ? '#f0fdf4' : '#fef2f2'))
            .maxLines(4)
        }

        // Action Buttons
        Row({ space: 10 }) {
          Button(this.formTesting ? '正在测试...' : '测试连接')
            .layoutWeight(1)
            .height(46)
            .fontSize(15)
            .enabled(!this.formTesting && !this.usbBootstrapping)
            .backgroundColor($r('sys.color.comp_background_list_card'))
            .fontColor($r('sys.color.font_primary'))
            .borderRadius(14)
            .onClick(() => {
              this.testDraftConnection();
            })

          Button(this.editKind === 'adb' ? '保存设备' : '保存服务器')
            .layoutWeight(1)
            .height(46)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .backgroundColor(this.editKind === 'adb' ? '#0F766E' : $r('sys.color.icon_emphasize'))
            .fontColor($r('sys.color.font_on_primary'))
            .borderRadius(14)
            .onClick(() => {
              this.saveDraftDevice();
            })
        }
        .width('100%')
        .padding({ top: 4 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 32 })
    }
    .layoutWeight(1)
    .width('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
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
              this.handleBackPress();
            })

            Blank()

            if (this.viewMode === 'list') {
              Button({ type: ButtonType.Circle, stateEffect: true }) {
                SymbolGlyph($r('sys.symbol.plus'))
                  .fontSize(20)
                  .fontColor([$r('sys.color.icon_primary')])
              }
              .width(38)
              .height(38)
              .backgroundColor(Color.Transparent)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                this.openAddForm(this.activeFilter === 'adb' ? 'adb' : 'ssh', false);
              })
            } else {
              Blank().width(38)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Text(this.viewMode === 'list' ? '远程设备' : this.getEditPageTitle())
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
        }
        .width('100%')
        .height(48)
        .padding({ left: 10, right: 10 })

        // 2. Full-Screen Content
        if (this.viewMode === 'list') {
          this.ListBody()
        } else {
          this.EditBody()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('sys.color.background_secondary'))
      .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseInOut }))
    }
  }
}
