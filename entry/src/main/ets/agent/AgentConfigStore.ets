/*
 * Persistent configuration store for Swai multi-host remote SSH (`remote_bash`) and
 * remote Android ADB TCP/IP (`remote_adb`) devices.
 * Supports managing multiple SSH/ADB profiles, independent default routing, selector resolution
 * (by id / name / host:port / user@host / host), and seamless migration from legacy single-host config.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import dataPreferences from '@ohos.data.preferences';
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import {
  AdbDeviceConfig,
  AdbDeviceResolution,
  RemoteAdbStoreState,
  RemoteServerConfig,
  RemoteServerResolution,
  RemoteSshStoreState
} from './types';

const STORE_NAME = 'swshell_agent_config';
const SERVERS_FILE_NAME = '.remote_ssh_servers_v2.json';
const ADB_DEVICES_FILE_NAME = '.remote_adb_devices_v1.json';

// Legacy v1 single-server preference keys (read-only migration source)
const KEY_REMOTE_ENABLED = 'remote_ssh_enabled';
const KEY_REMOTE_HOST = 'remote_ssh_host';
const KEY_REMOTE_PORT = 'remote_ssh_port';
const KEY_REMOTE_USER = 'remote_ssh_user';
const KEY_REMOTE_PASSWORD = 'remote_ssh_password';
const KEY_REMOTE_KEY_PEM = 'remote_ssh_key_pem';
const KEY_REMOTE_WORKDIR = 'remote_ssh_workdir';
const KEY_REMOTE_FINGERPRINT = 'remote_ssh_fingerprint';

// v2 fallback preference keys (used when filesDir is unavailable)
const KEY_REMOTE_SERVERS_V2 = 'remote_ssh_servers_v2';
const KEY_REMOTE_DEFAULT_ID = 'remote_ssh_default_id';

// ADB v1 fallback preference keys (used when filesDir is unavailable)
const KEY_REMOTE_ADB_DEVICES_V1 = 'remote_adb_devices_v1';
const KEY_REMOTE_ADB_DEFAULT_ID = 'remote_adb_default_id';

export const APP_STORAGE_SSH_ENABLED_COUNT = 'remoteSshEnabledCount';
export const APP_STORAGE_SSH_TOTAL_COUNT = 'remoteSshTotalCount';
export const APP_STORAGE_SSH_SUMMARY_TEXT = 'remoteSshSummaryText';

export const APP_STORAGE_ADB_ENABLED_COUNT = 'remoteAdbEnabledCount';
export const APP_STORAGE_ADB_TOTAL_COUNT = 'remoteAdbTotalCount';
export const APP_STORAGE_ADB_SUMMARY_TEXT = 'remoteAdbSummaryText';

export const APP_STORAGE_REMOTE_ENABLED_COUNT = 'remoteDeviceEnabledCount';
export const APP_STORAGE_REMOTE_TOTAL_COUNT = 'remoteDeviceTotalCount';
export const APP_STORAGE_REMOTE_SUMMARY_TEXT = 'remoteDeviceSummaryText';

interface PersistedRemoteSshPayload {
  version: number;
  defaultServerId: string;
  servers: RemoteServerConfig[];
}

interface PersistedRemoteAdbPayload {
  version: number;
  defaultDeviceId: string;
  devices: AdbDeviceConfig[];
}

export interface LegacyRemoteSshFields {
  enabled: boolean;
  host: string;
  port: number;
  username: string;
  password: string;
  privateKeyPem: string;
  defaultWorkDir: string;
  expectedFingerprint: string;
}

let serverIdSequence: number = 0;
let adbDeviceIdSequence: number = 0;

export function generateRemoteServerId(): string {
  serverIdSequence += 1;
  const rand = Math.floor(Math.random() * 0xffff).toString(16).padStart(4, '0');
  return `ssh_${Date.now().toString(36)}_${serverIdSequence.toString(36)}_${rand}`;
}

export function generateAdbDeviceId(): string {
  adbDeviceIdSequence += 1;
  const rand = Math.floor(Math.random() * 0xffff).toString(16).padStart(4, '0');
  return `adb_${Date.now().toString(36)}_${adbDeviceIdSequence.toString(36)}_${rand}`;
}

export function normalizeAdbTmpDir(raw?: string): string {
  let cleaned = (raw ?? '').trim().replace(/\\/g, '/');
  while (cleaned.length > 1 && cleaned.endsWith('/')) {
    cleaned = cleaned.substring(0, cleaned.length - 1);
  }
  if (cleaned.length === 0) {
    return '/data/local/tmp';
  }
  return cleaned;
}

export function createEmptyAdbDevice(id?: string): AdbDeviceConfig {
  const effectiveId = id !== undefined && id.trim().length > 0 ? id.trim() : generateAdbDeviceId();
  return {
    id: effectiveId,
    name: '',
    description: '',
    enabled: true,
    host: '',
    port: 5555,
    defaultTmpDir: '/data/local/tmp',
    androidModel: ''
  };
}

export function cloneAdbDevice(src: AdbDeviceConfig): AdbDeviceConfig {
  return {
    id: src.id,
    name: src.name,
    description: src.description,
    enabled: src.enabled,
    host: src.host,
    port: src.port,
    defaultTmpDir: src.defaultTmpDir,
    androidModel: src.androidModel
  };
}

export function sanitizeAdbDevice(input: AdbDeviceConfig): AdbDeviceConfig {
  const host = (input.host ?? '').trim();
  const port = (typeof input.port === 'number' && !Number.isNaN(input.port) && input.port > 0 && input.port <= 65535)
    ? Math.round(input.port)
    : 5555;
  const rawId = (input.id ?? '').trim();
  const id = rawId.length > 0 ? rawId : generateAdbDeviceId();
  const rawName = (input.name ?? '').trim();
  const name = rawName.length > 0 ? rawName : (host.length > 0 ? host : 'Android 设备');
  return {
    id: id,
    name: name,
    description: (input.description ?? '').trim(),
    enabled: Boolean(input.enabled),
    host: host,
    port: port,
    defaultTmpDir: normalizeAdbTmpDir(input.defaultTmpDir),
    androidModel: (input.androidModel ?? '').trim()
  };
}

export function createEmptyRemoteServer(id?: string): RemoteServerConfig {
  const effectiveId = id !== undefined && id.trim().length > 0 ? id.trim() : generateRemoteServerId();
  return {
    id: effectiveId,
    name: '',
    description: '',
    enabled: true,
    host: '',
    port: 22,
    username: '',
    password: '',
    privateKeyPem: '',
    defaultWorkDir: '',
    expectedFingerprint: ''
  };
}

export function cloneRemoteServer(src: RemoteServerConfig): RemoteServerConfig {
  return {
    id: src.id,
    name: src.name,
    description: src.description,
    enabled: src.enabled,
    host: src.host,
    port: src.port,
    username: src.username,
    password: src.password,
    privateKeyPem: src.privateKeyPem,
    defaultWorkDir: src.defaultWorkDir,
    expectedFingerprint: src.expectedFingerprint
  };
}

export function sanitizeRemoteServer(input: RemoteServerConfig): RemoteServerConfig {
  const host = (input.host ?? '').trim();
  const port = (typeof input.port === 'number' && !Number.isNaN(input.port) && input.port > 0 && input.port <= 65535)
    ? Math.round(input.port)
    : 22;
  const rawId = (input.id ?? '').trim();
  const id = rawId.length > 0 ? rawId : generateRemoteServerId();
  const rawName = (input.name ?? '').trim();
  const name = rawName.length > 0 ? rawName : (host.length > 0 ? host : 'SSH 服务器');
  return {
    id: id,
    name: name,
    description: (input.description ?? '').trim(),
    enabled: Boolean(input.enabled),
    host: host,
    port: port,
    username: (input.username ?? '').trim(),
    password: input.password ?? '',
    privateKeyPem: input.privateKeyPem ?? '',
    defaultWorkDir: (input.defaultWorkDir ?? '').trim(),
    expectedFingerprint: (input.expectedFingerprint ?? '').trim()
  };
}

export function migrateLegacyRemoteConfig(legacy: LegacyRemoteSshFields): RemoteServerConfig | null {
  const host = (legacy.host ?? '').trim();
  if (host.length === 0) {
    return null;
  }
  const port = (typeof legacy.port === 'number' && legacy.port > 0 && legacy.port <= 65535)
    ? Math.round(legacy.port)
    : 22;
  const isHiSh = host === '127.0.0.1' && port === 2222;
  return sanitizeRemoteServer({
    id: 'migrated_default',
    name: isHiSh ? 'HiSH 本地 Linux' : host,
    description: isHiSh ? '本地 HiSH Linux 环境' : '',
    enabled: Boolean(legacy.enabled),
    host: host,
    port: port,
    username: (legacy.username ?? '').trim(),
    password: legacy.password ?? '',
    privateKeyPem: legacy.privateKeyPem ?? '',
    defaultWorkDir: (legacy.defaultWorkDir ?? '').trim(),
    expectedFingerprint: (legacy.expectedFingerprint ?? '').trim()
  });
}

function readStringField(obj: Record<string, Object>, key: string): string {
  const val = obj[key];
  return typeof val === 'string' ? val : '';
}

function readNumberField(obj: Record<string, Object>, key: string, fallback: number): number {
  const val = obj[key];
  if (typeof val === 'number' && !Number.isNaN(val) && Number.isFinite(val)) {
    return val;
  }
  if (typeof val === 'string') {
    const parsed = parseInt(val.trim(), 10);
    if (!Number.isNaN(parsed)) {
      return parsed;
    }
  }
  return fallback;
}

function readBoolField(obj: Record<string, Object>, key: string, fallback: boolean): boolean {
  const val = obj[key];
  return typeof val === 'boolean' ? val : fallback;
}

export function parseRemoteSshStateJson(rawJson: string): RemoteSshStoreState | null {
  const trimmed = (rawJson ?? '').trim();
  if (trimmed.length === 0) {
    return null;
  }
  try {
    const parsed = JSON.parse(trimmed) as Object;
    let rawList: Object[] = [];
    let defaultId = '';
    if (Array.isArray(parsed)) {
      rawList = parsed as Object[];
    } else if (parsed !== null && typeof parsed === 'object') {
      const obj = parsed as Record<string, Object>;
      defaultId = readStringField(obj, 'defaultServerId').trim();
      const maybeServers = obj['servers'];
      if (Array.isArray(maybeServers)) {
        rawList = maybeServers as Object[];
      }
    } else {
      return null;
    }

    const seenIds: Set<string> = new Set();
    const servers: RemoteServerConfig[] = [];
    for (let i = 0; i < rawList.length; i++) {
      const item = rawList[i];
      if (item === null || typeof item !== 'object') {
        continue;
      }
      const rec = item as Record<string, Object>;
      const sanitized = sanitizeRemoteServer({
        id: readStringField(rec, 'id'),
        name: readStringField(rec, 'name'),
        description: readStringField(rec, 'description'),
        enabled: readBoolField(rec, 'enabled', true),
        host: readStringField(rec, 'host'),
        port: readNumberField(rec, 'port', 22),
        username: readStringField(rec, 'username'),
        password: readStringField(rec, 'password'),
        privateKeyPem: readStringField(rec, 'privateKeyPem'),
        defaultWorkDir: readStringField(rec, 'defaultWorkDir'),
        expectedFingerprint: readStringField(rec, 'expectedFingerprint')
      });
      if (seenIds.has(sanitized.id)) {
        sanitized.id = generateRemoteServerId();
      }
      seenIds.add(sanitized.id);
      servers.push(sanitized);
    }

    return {
      servers: servers,
      defaultServerId: defaultId
    };
  } catch (_err) {
    return null;
  }
}

export function parseRemoteAdbStateJson(rawJson: string): RemoteAdbStoreState | null {
  const trimmed = (rawJson ?? '').trim();
  if (trimmed.length === 0) {
    return null;
  }
  try {
    const parsed = JSON.parse(trimmed) as Object;
    let rawList: Object[] = [];
    let defaultId = '';
    if (Array.isArray(parsed)) {
      rawList = parsed as Object[];
    } else if (parsed !== null && typeof parsed === 'object') {
      const obj = parsed as Record<string, Object>;
      defaultId = readStringField(obj, 'defaultDeviceId').trim();
      const maybeDevices = obj['devices'];
      if (Array.isArray(maybeDevices)) {
        rawList = maybeDevices as Object[];
      }
    } else {
      return null;
    }

    const seenIds: Set<string> = new Set();
    const devices: AdbDeviceConfig[] = [];
    for (let i = 0; i < rawList.length; i++) {
      const item = rawList[i];
      if (item === null || typeof item !== 'object') {
        continue;
      }
      const rec = item as Record<string, Object>;
      const sanitized = sanitizeAdbDevice({
        id: readStringField(rec, 'id'),
        name: readStringField(rec, 'name'),
        description: readStringField(rec, 'description'),
        enabled: readBoolField(rec, 'enabled', true),
        host: readStringField(rec, 'host'),
        port: readNumberField(rec, 'port', 5555),
        defaultTmpDir: readStringField(rec, 'defaultTmpDir'),
        androidModel: readStringField(rec, 'androidModel')
      });
      if (seenIds.has(sanitized.id)) {
        sanitized.id = generateAdbDeviceId();
      }
      seenIds.add(sanitized.id);
      devices.push(sanitized);
    }

    return {
      devices: devices,
      defaultDeviceId: defaultId
    };
  } catch (_err) {
    return null;
  }
}

export function formatRemoteSshSummary(servers: RemoteServerConfig[], defaultServerId: string): string {
  const total = servers.length;
  if (total === 0) {
    return '未配置 · 可添加 HiSH 或远程服务器';
  }
  const enabledList: RemoteServerConfig[] = [];
  for (let i = 0; i < servers.length; i++) {
    if (servers[i].enabled) {
      enabledList.push(servers[i]);
    }
  }
  if (enabledList.length === 0) {
    return `已配置 ${total} 台 · 均未启用`;
  }
  if (enabledList.length === 1) {
    const only = enabledList[0];
    return `${only.name} · ${only.host}:${only.port}`;
  }
  let defName = '';
  for (let i = 0; i < enabledList.length; i++) {
    if (enabledList[i].id === defaultServerId) {
      defName = enabledList[i].name;
      break;
    }
  }
  if (defName.length > 0) {
    return `已启用 ${enabledList.length}/${total} 台 · 默认: ${defName}`;
  }
  return `已启用 ${enabledList.length}/${total} 台`;
}

export function formatRemoteAdbSummary(devices: AdbDeviceConfig[], defaultDeviceId: string): string {
  const total = devices.length;
  if (total === 0) {
    return '未配置 · 可添加 Android ADB 设备';
  }
  const enabledList: AdbDeviceConfig[] = [];
  for (let i = 0; i < devices.length; i++) {
    if (devices[i].enabled) {
      enabledList.push(devices[i]);
    }
  }
  if (enabledList.length === 0) {
    return `已配置 ${total} 台 · 均未启用`;
  }
  if (enabledList.length === 1) {
    const only = enabledList[0];
    return `${only.name} · ${only.host}:${only.port}`;
  }
  let defName = '';
  for (let i = 0; i < enabledList.length; i++) {
    if (enabledList[i].id === defaultDeviceId) {
      defName = enabledList[i].name;
      break;
    }
  }
  if (defName.length > 0) {
    return `已启用 ${enabledList.length}/${total} 台 · 默认: ${defName}`;
  }
  return `已启用 ${enabledList.length}/${total} 台`;
}

export function formatCombinedRemoteSummary(
  servers: RemoteServerConfig[],
  defaultServerId: string,
  adbDevices: AdbDeviceConfig[],
  defaultAdbDeviceId: string
): string {
  const sshTotal = servers.length;
  const adbTotal = adbDevices.length;
  if (sshTotal === 0 && adbTotal === 0) {
    return '未配置 · 可添加 SSH 主机或 Android ADB';
  }
  if (adbTotal === 0) {
    return formatRemoteSshSummary(servers, defaultServerId);
  }
  if (sshTotal === 0) {
    return formatRemoteAdbSummary(adbDevices, defaultAdbDeviceId);
  }
  let sshEnabled = 0;
  for (let i = 0; i < servers.length; i++) {
    if (servers[i].enabled) {
      sshEnabled += 1;
    }
  }
  let adbEnabled = 0;
  for (let i = 0; i < adbDevices.length; i++) {
    if (adbDevices[i].enabled) {
      adbEnabled += 1;
    }
  }
  if (sshEnabled === 0 && adbEnabled === 0) {
    return `已配置 ${sshTotal + adbTotal} 台 · 均未启用`;
  }
  return `SSH ${sshEnabled}/${sshTotal} 台 · ADB ${adbEnabled}/${adbTotal} 台`;
}

export class AgentConfigStore {
  private static instance: AgentConfigStore = new AgentConfigStore();
  private store: dataPreferences.Preferences | undefined = undefined;

  private servers: RemoteServerConfig[] = [];
  private defaultServerId: string = '';
  private adbDevices: AdbDeviceConfig[] = [];
  private defaultAdbDeviceId: string = '';
  private loaded: boolean = false;

  static getInstance(): AgentConfigStore {
    return AgentConfigStore.instance;
  }

  isLoaded(): boolean {
    return this.loaded;
  }

  private async open(context: common.Context): Promise<dataPreferences.Preferences> {
    if (this.store === undefined) {
      this.store = await dataPreferences.getPreferences(context, { name: STORE_NAME });
    }
    return this.store;
  }

  private getServersFilePath(context: common.Context): string {
    if (!context || !context.filesDir || context.filesDir.length === 0) {
      return '';
    }
    return `${context.filesDir}/${SERVERS_FILE_NAME}`;
  }

  private getAdbDevicesFilePath(context: common.Context): string {
    if (!context || !context.filesDir || context.filesDir.length === 0) {
      return '';
    }
    return `${context.filesDir}/${ADB_DEVICES_FILE_NAME}`;
  }

  private readAdbStateFromFile(context: common.Context): RemoteAdbStoreState | null {
    const filePath = this.getAdbDevicesFilePath(context);
    if (filePath.length === 0) {
      return null;
    }
    try {
      if (!fs.accessSync(filePath)) {
        return null;
      }
      const raw = fs.readTextSync(filePath);
      return parseRemoteAdbStateJson(raw);
    } catch (_err) {
      return null;
    }
  }

  private writeAdbStateToFile(context: common.Context): boolean {
    const filePath = this.getAdbDevicesFilePath(context);
    if (filePath.length === 0) {
      return false;
    }
    const payload: PersistedRemoteAdbPayload = {
      version: 1,
      defaultDeviceId: this.defaultAdbDeviceId,
      devices: this.adbDevices
    };
    const serialized = JSON.stringify(payload);
    const tmpPath = `${filePath}.tmp`;
    try {
      const f = fs.openSync(tmpPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, serialized);
      } finally {
        fs.closeSync(f);
      }
      fs.renameSync(tmpPath, filePath);
      return true;
    } catch (_err) {
      try {
        const f = fs.openSync(filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
          fs.writeSync(f.fd, serialized);
        } finally {
          fs.closeSync(f);
        }
        return true;
      } catch (_fallbackErr) {
        return false;
      }
    }
  }

  private readStateFromFile(context: common.Context): RemoteSshStoreState | null {
    const filePath = this.getServersFilePath(context);
    if (filePath.length === 0) {
      return null;
    }
    try {
      if (!fs.accessSync(filePath)) {
        return null;
      }
      const raw = fs.readTextSync(filePath);
      return parseRemoteSshStateJson(raw);
    } catch (_err) {
      return null;
    }
  }

  private writeStateToFile(context: common.Context): boolean {
    const filePath = this.getServersFilePath(context);
    if (filePath.length === 0) {
      return false;
    }
    const payload: PersistedRemoteSshPayload = {
      version: 2,
      defaultServerId: this.defaultServerId,
      servers: this.servers
    };
    const serialized = JSON.stringify(payload);
    const tmpPath = `${filePath}.tmp`;
    try {
      const f = fs.openSync(tmpPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, serialized);
      } finally {
        fs.closeSync(f);
      }
      fs.renameSync(tmpPath, filePath);
      return true;
    } catch (_err) {
      try {
        const f = fs.openSync(filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
          fs.writeSync(f.fd, serialized);
        } finally {
          fs.closeSync(f);
        }
        return true;
      } catch (_fallbackErr) {
        return false;
      }
    }
  }

  private reconcileDefaultServerId(): void {
    if (this.servers.length === 0) {
      this.defaultServerId = '';
      return;
    }
    let currentDefault: RemoteServerConfig | null = null;
    let firstEnabled: RemoteServerConfig | null = null;
    for (let i = 0; i < this.servers.length; i++) {
      const s = this.servers[i];
      if (s.id === this.defaultServerId) {
        currentDefault = s;
      }
      if (firstEnabled === null && s.enabled) {
        firstEnabled = s;
      }
    }
    if (currentDefault !== null && (currentDefault.enabled || firstEnabled === null)) {
      return;
    }
    if (firstEnabled !== null) {
      this.defaultServerId = firstEnabled.id;
    } else {
      this.defaultServerId = this.servers[0].id;
    }
  }

  private reconcileDefaultAdbDeviceId(): void {
    if (this.adbDevices.length === 0) {
      this.defaultAdbDeviceId = '';
      return;
    }
    let currentDefault: AdbDeviceConfig | null = null;
    let firstEnabled: AdbDeviceConfig | null = null;
    for (let i = 0; i < this.adbDevices.length; i++) {
      const d = this.adbDevices[i];
      if (d.id === this.defaultAdbDeviceId) {
        currentDefault = d;
      }
      if (firstEnabled === null && d.enabled) {
        firstEnabled = d;
      }
    }
    if (currentDefault !== null && (currentDefault.enabled || firstEnabled === null)) {
      return;
    }
    if (firstEnabled !== null) {
      this.defaultAdbDeviceId = firstEnabled.id;
    } else {
      this.defaultAdbDeviceId = this.adbDevices[0].id;
    }
  }

  private syncAppStorageSummary(): void {
    let sshEnabledCount = 0;
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].enabled) {
        sshEnabledCount += 1;
      }
    }
    let adbEnabledCount = 0;
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].enabled) {
        adbEnabledCount += 1;
      }
    }
    const sshSummaryText = formatRemoteSshSummary(this.servers, this.defaultServerId);
    const adbSummaryText = formatRemoteAdbSummary(this.adbDevices, this.defaultAdbDeviceId);
    const combinedSummaryText = formatCombinedRemoteSummary(
      this.servers,
      this.defaultServerId,
      this.adbDevices,
      this.defaultAdbDeviceId
    );
    try {
      AppStorage.setOrCreate<number>(APP_STORAGE_SSH_ENABLED_COUNT, sshEnabledCount);
      AppStorage.setOrCreate<number>(APP_STORAGE_SSH_TOTAL_COUNT, this.servers.length);
      AppStorage.setOrCreate<string>(APP_STORAGE_SSH_SUMMARY_TEXT, sshSummaryText);

      AppStorage.setOrCreate<number>(APP_STORAGE_ADB_ENABLED_COUNT, adbEnabledCount);
      AppStorage.setOrCreate<number>(APP_STORAGE_ADB_TOTAL_COUNT, this.adbDevices.length);
      AppStorage.setOrCreate<string>(APP_STORAGE_ADB_SUMMARY_TEXT, adbSummaryText);

      AppStorage.setOrCreate<number>(APP_STORAGE_REMOTE_ENABLED_COUNT, sshEnabledCount + adbEnabledCount);
      AppStorage.setOrCreate<number>(APP_STORAGE_REMOTE_TOTAL_COUNT, this.servers.length + this.adbDevices.length);
      AppStorage.setOrCreate<string>(APP_STORAGE_REMOTE_SUMMARY_TEXT, combinedSummaryText);
    } catch (_err) {
      // Safe no-op in headless unit test environments without ArkUI runtime
    }
  }

  private async persistState(context: common.Context): Promise<void> {
    const wroteFile = this.writeStateToFile(context);
    try {
      const store = await this.open(context);
      await store.put(KEY_REMOTE_DEFAULT_ID, this.defaultServerId);
      if (!wroteFile) {
        const payload: PersistedRemoteSshPayload = {
          version: 2,
          defaultServerId: this.defaultServerId,
          servers: this.servers
        };
        await store.put(KEY_REMOTE_SERVERS_V2, JSON.stringify(payload));
      }
      await store.flush();
    } catch (_err) {
      // File persistence already attempted; swallow preference flush errors
    }
  }

  private async persistAdbState(context: common.Context): Promise<void> {
    const wroteFile = this.writeAdbStateToFile(context);
    try {
      const store = await this.open(context);
      await store.put(KEY_REMOTE_ADB_DEFAULT_ID, this.defaultAdbDeviceId);
      if (!wroteFile) {
        const payload: PersistedRemoteAdbPayload = {
          version: 1,
          defaultDeviceId: this.defaultAdbDeviceId,
          devices: this.adbDevices
        };
        await store.put(KEY_REMOTE_ADB_DEVICES_V1, JSON.stringify(payload));
      }
      await store.flush();
    } catch (_err) {
      // File persistence already attempted; swallow preference flush errors
    }
  }

  private async loadSshServers(context: common.Context): Promise<void> {
    // 1. Primary v2 file store (no 8KB preference value cap for multi-key PEMs)
    const fileState = this.readStateFromFile(context);
    if (fileState !== null) {
      this.servers = fileState.servers;
      this.defaultServerId = fileState.defaultServerId;
      this.reconcileDefaultServerId();
      return;
    }

    // 2. Fallback v2 preference key
    const store = await this.open(context);
    const prefV2 = (await store.get(KEY_REMOTE_SERVERS_V2, '')) as string;
    const prefState = parseRemoteSshStateJson(prefV2);
    if (prefState !== null) {
      this.servers = prefState.servers;
      const prefDefault = (await store.get(KEY_REMOTE_DEFAULT_ID, '')) as string;
      this.defaultServerId = prefState.defaultServerId.length > 0 ? prefState.defaultServerId : (prefDefault ?? '').trim();
      this.reconcileDefaultServerId();
      this.writeStateToFile(context);
      return;
    }

    // 3. Migrate legacy v1 single-server keys seamlessly
    const rEnabled = (await store.get(KEY_REMOTE_ENABLED, false)) as boolean;
    const rHost = (await store.get(KEY_REMOTE_HOST, '')) as string;
    const rPort = (await store.get(KEY_REMOTE_PORT, 22)) as number;
    const rUser = (await store.get(KEY_REMOTE_USER, '')) as string;
    const rPass = (await store.get(KEY_REMOTE_PASSWORD, '')) as string;
    const rKeyPem = (await store.get(KEY_REMOTE_KEY_PEM, '')) as string;
    const rWorkDir = (await store.get(KEY_REMOTE_WORKDIR, '')) as string;
    const rFingerprint = (await store.get(KEY_REMOTE_FINGERPRINT, '')) as string;

    const migrated = migrateLegacyRemoteConfig({
      enabled: Boolean(rEnabled),
      host: rHost ?? '',
      port: rPort,
      username: rUser ?? '',
      password: rPass ?? '',
      privateKeyPem: rKeyPem ?? '',
      defaultWorkDir: rWorkDir ?? '',
      expectedFingerprint: rFingerprint ?? ''
    });
    if (migrated !== null) {
      this.servers = [migrated];
      this.defaultServerId = migrated.id;
      await this.persistState(context);
    } else {
      this.servers = [];
      this.defaultServerId = '';
    }
  }

  private async loadAdbDevices(context: common.Context): Promise<void> {
    // 1. Primary v1 file store
    const fileState = this.readAdbStateFromFile(context);
    if (fileState !== null) {
      this.adbDevices = fileState.devices;
      this.defaultAdbDeviceId = fileState.defaultDeviceId;
      this.reconcileDefaultAdbDeviceId();
      return;
    }

    // 2. Fallback v1 preference key
    const store = await this.open(context);
    const prefV1 = (await store.get(KEY_REMOTE_ADB_DEVICES_V1, '')) as string;
    const prefState = parseRemoteAdbStateJson(prefV1);
    if (prefState !== null) {
      this.adbDevices = prefState.devices;
      const prefDefault = (await store.get(KEY_REMOTE_ADB_DEFAULT_ID, '')) as string;
      this.defaultAdbDeviceId = prefState.defaultDeviceId.length > 0 ? prefState.defaultDeviceId : (prefDefault ?? '').trim();
      this.reconcileDefaultAdbDeviceId();
      this.writeAdbStateToFile(context);
      return;
    }

    this.adbDevices = [];
    this.defaultAdbDeviceId = '';
  }

  async load(context: common.Context): Promise<RemoteSshStoreState> {
    let loadedAny = false;
    try {
      await this.loadSshServers(context);
      loadedAny = true;
    } catch (_err) {
      // Keep current in-memory SSH state on IO error
    }
    try {
      await this.loadAdbDevices(context);
      loadedAny = true;
    } catch (_err) {
      // Keep current in-memory ADB state on IO error
    }
    if (loadedAny) {
      this.loaded = true;
    }
    this.syncAppStorageSummary();
    return this.getStoreState();
  }

  async ensureLoaded(context: common.Context): Promise<RemoteSshStoreState> {
    if (this.loaded) {
      this.syncAppStorageSummary();
      return this.getStoreState();
    }
    return await this.load(context);
  }

  getStoreState(): RemoteSshStoreState {
    return {
      servers: this.getRemoteServers(),
      defaultServerId: this.defaultServerId
    };
  }

  getRemoteServers(): RemoteServerConfig[] {
    const out: RemoteServerConfig[] = [];
    for (let i = 0; i < this.servers.length; i++) {
      out.push(cloneRemoteServer(this.servers[i]));
    }
    return out;
  }

  getEnabledRemoteServers(): RemoteServerConfig[] {
    const out: RemoteServerConfig[] = [];
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].enabled) {
        out.push(cloneRemoteServer(this.servers[i]));
      }
    }
    return out;
  }

  getDefaultServerId(): string {
    return this.defaultServerId;
  }

  getRemoteServerById(id: string): RemoteServerConfig | null {
    const target = (id ?? '').trim();
    if (target.length === 0) {
      return null;
    }
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].id === target) {
        return cloneRemoteServer(this.servers[i]);
      }
    }
    return null;
  }

  getSummaryText(): string {
    return formatRemoteSshSummary(this.servers, this.defaultServerId);
  }

  setRemoteServersMemory(servers: RemoteServerConfig[], defaultServerId?: string): void {
    const next: RemoteServerConfig[] = [];
    const seenIds: Set<string> = new Set();
    for (let i = 0; i < servers.length; i++) {
      const sanitized = sanitizeRemoteServer(servers[i]);
      if (seenIds.has(sanitized.id)) {
        sanitized.id = generateRemoteServerId();
      }
      seenIds.add(sanitized.id);
      next.push(sanitized);
    }
    this.servers = next;
    this.defaultServerId = defaultServerId !== undefined ? defaultServerId.trim() : this.defaultServerId;
    this.reconcileDefaultServerId();
    this.loaded = true;
    this.syncAppStorageSummary();
  }

  upsertRemoteServerMemory(server: RemoteServerConfig, makeDefault?: boolean): RemoteServerConfig {
    const sanitized = sanitizeRemoteServer(server);
    let updated = false;
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].id === sanitized.id) {
        this.servers[i] = sanitized;
        updated = true;
        break;
      }
    }
    if (!updated) {
      this.servers.push(sanitized);
    }
    if (makeDefault === true || this.defaultServerId.length === 0) {
      this.defaultServerId = sanitized.id;
    }
    this.reconcileDefaultServerId();
    this.loaded = true;
    this.syncAppStorageSummary();
    return cloneRemoteServer(sanitized);
  }

  deleteRemoteServerMemory(id: string): boolean {
    const target = (id ?? '').trim();
    const before = this.servers.length;
    const next: RemoteServerConfig[] = [];
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].id !== target) {
        next.push(this.servers[i]);
      }
    }
    if (next.length === before) {
      return false;
    }
    this.servers = next;
    if (this.defaultServerId === target) {
      this.defaultServerId = '';
    }
    this.reconcileDefaultServerId();
    this.syncAppStorageSummary();
    return true;
  }

  setDefaultServerMemory(id: string): boolean {
    const target = (id ?? '').trim();
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].id === target) {
        this.defaultServerId = target;
        this.syncAppStorageSummary();
        return true;
      }
    }
    return false;
  }

  setServerEnabledMemory(id: string, enabled: boolean): boolean {
    const target = (id ?? '').trim();
    for (let i = 0; i < this.servers.length; i++) {
      if (this.servers[i].id === target) {
        this.servers[i].enabled = enabled;
        this.reconcileDefaultServerId();
        this.syncAppStorageSummary();
        return true;
      }
    }
    return false;
  }

  async upsertRemoteServer(
    context: common.Context,
    server: RemoteServerConfig,
    makeDefault?: boolean
  ): Promise<RemoteServerConfig> {
    const saved = this.upsertRemoteServerMemory(server, makeDefault);
    await this.persistState(context);
    return saved;
  }

  async deleteRemoteServer(context: common.Context, id: string): Promise<boolean> {
    const removed = this.deleteRemoteServerMemory(id);
    if (removed) {
      await this.persistState(context);
    }
    return removed;
  }

  async setDefaultServer(context: common.Context, id: string): Promise<boolean> {
    const ok = this.setDefaultServerMemory(id);
    if (ok) {
      await this.persistState(context);
    }
    return ok;
  }

  async setServerEnabled(context: common.Context, id: string, enabled: boolean): Promise<boolean> {
    const ok = this.setServerEnabledMemory(id, enabled);
    if (ok) {
      await this.persistState(context);
    }
    return ok;
  }

  formatAvailableServersHint(includeDisabled?: boolean): string {
    const list = includeDisabled === true ? this.servers : this.getEnabledRemoteServers();
    if (list.length === 0) {
      return 'No enabled SSH servers available. Ask the user to add or enable one in 设置 -> 本地 Linux / SSH.';
    }
    const items: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const s = list[i];
      const defTag = s.id === this.defaultServerId ? ' [default]' : '';
      const stateTag = s.enabled ? '' : ' [disabled]';
      items.push(`"${s.name}" (id: ${s.id}, ${s.username}@${s.host}:${s.port})${defTag}${stateTag}`);
    }
    return `Available SSH servers: ${items.join('; ')}.`;
  }

  private finalizeSelectorMatches(
    rawSelector: string,
    matches: RemoteServerConfig[],
    includeDisabled: boolean
  ): RemoteServerResolution {
    if (matches.length === 1) {
      const m = matches[0];
      if (!includeDisabled && !m.enabled) {
        return {
          server: null,
          error: `SSH server "${m.name}" (id: ${m.id}, ${m.host}:${m.port}) is currently disabled. ${this.formatAvailableServersHint(false)}`
        };
      }
      return {
        server: cloneRemoteServer(m),
        error: ''
      };
    }

    // Multiple matches: if not including disabled, see if only one enabled server matches
    if (!includeDisabled) {
      const enabledMatches: RemoteServerConfig[] = [];
      for (let i = 0; i < matches.length; i++) {
        if (matches[i].enabled) {
          enabledMatches.push(matches[i]);
        }
      }
      if (enabledMatches.length === 1) {
        return {
          server: cloneRemoteServer(enabledMatches[0]),
          error: ''
        };
      }
      if (enabledMatches.length === 0) {
        return {
          server: null,
          error: `All SSH servers matching "${rawSelector}" are disabled. ${this.formatAvailableServersHint(false)}`
        };
      }
      matches = enabledMatches;
    }

    const desc: string[] = [];
    const clonedMatches: RemoteServerConfig[] = [];
    for (let i = 0; i < matches.length; i++) {
      const s = matches[i];
      clonedMatches.push(cloneRemoteServer(s));
      desc.push(`"${s.name}" (id: ${s.id}, ${s.username}@${s.host}:${s.port})`);
    }
    return {
      server: null,
      error: `Ambiguous SSH server selector "${rawSelector}" matched ${matches.length} servers: ${desc.join('; ')}. Please specify the exact id or name.`,
      ambiguousMatches: clonedMatches
    };
  }

  resolveRemoteServer(selector?: string, includeDisabled?: boolean): RemoteServerResolution {
    const allowDisabled = includeDisabled === true;
    const rawSel = (selector ?? '').trim();

    if (rawSel.length > 0) {
      const lowerSel = rawSel.toLowerCase();

      // Priority 1: exact id match
      for (let i = 0; i < this.servers.length; i++) {
        if (this.servers[i].id === rawSel) {
          return this.finalizeSelectorMatches(rawSel, [this.servers[i]], allowDisabled);
        }
      }

      // Priority 2: case-insensitive name match
      const byName: RemoteServerConfig[] = [];
      for (let i = 0; i < this.servers.length; i++) {
        if (this.servers[i].name.trim().toLowerCase() === lowerSel) {
          byName.push(this.servers[i]);
        }
      }
      if (byName.length > 0) {
        return this.finalizeSelectorMatches(rawSel, byName, allowDisabled);
      }

      // Priority 3: user@host:port or user@host match
      const byUserHost: RemoteServerConfig[] = [];
      for (let i = 0; i < this.servers.length; i++) {
        const s = this.servers[i];
        const uhp = `${s.username}@${s.host}:${s.port}`.toLowerCase();
        const uh = `${s.username}@${s.host}`.toLowerCase();
        if (uhp === lowerSel || uh === lowerSel) {
          byUserHost.push(s);
        }
      }
      if (byUserHost.length > 0) {
        return this.finalizeSelectorMatches(rawSel, byUserHost, allowDisabled);
      }

      // Priority 4: host:port match
      const byHostPort: RemoteServerConfig[] = [];
      for (let i = 0; i < this.servers.length; i++) {
        const s = this.servers[i];
        if (`${s.host}:${s.port}`.toLowerCase() === lowerSel) {
          byHostPort.push(s);
        }
      }
      if (byHostPort.length > 0) {
        return this.finalizeSelectorMatches(rawSel, byHostPort, allowDisabled);
      }

      // Priority 5: host match
      const byHost: RemoteServerConfig[] = [];
      for (let i = 0; i < this.servers.length; i++) {
        if (this.servers[i].host.trim().toLowerCase() === lowerSel) {
          byHost.push(this.servers[i]);
        }
      }
      if (byHost.length > 0) {
        return this.finalizeSelectorMatches(rawSel, byHost, allowDisabled);
      }

      return {
        server: null,
        error: `SSH server "${rawSel}" not found. ${this.formatAvailableServersHint(allowDisabled)}`
      };
    }

    // No selector: use default enabled server, or sole enabled server
    if (this.servers.length === 0) {
      return {
        server: null,
        error: 'No remote SSH servers configured. Ask the user to add one in 设置 -> 本地 Linux / SSH.'
      };
    }

    const enabledList = this.getEnabledRemoteServers();
    if (enabledList.length === 0) {
      if (allowDisabled) {
        const def = this.getRemoteServerById(this.defaultServerId);
        return {
          server: def !== null ? def : cloneRemoteServer(this.servers[0]),
          error: ''
        };
      }
      return {
        server: null,
        error: `All ${this.servers.length} configured remote SSH server(s) are disabled. Ask the user to enable one in 设置 -> 本地 Linux / SSH.`
      };
    }

    if (this.defaultServerId.length > 0) {
      for (let i = 0; i < enabledList.length; i++) {
        if (enabledList[i].id === this.defaultServerId) {
          return {
            server: enabledList[i],
            error: ''
          };
        }
      }
    }

    if (enabledList.length === 1) {
      return {
        server: enabledList[0],
        error: ''
      };
    }

    return {
      server: null,
      error: `Multiple remote SSH servers are enabled and no default is selected. Specify the "server" parameter (id, name, or host:port). ${this.formatAvailableServersHint(false)}`,
      ambiguousMatches: enabledList
    };
  }

  // --- Backward-compatible single-server wrappers ---

  getRemoteConfig(): RemoteServerConfig {
    const resolved = this.resolveRemoteServer(undefined, false);
    if (resolved.server !== null) {
      return resolved.server;
    }
    if (this.servers.length > 0) {
      return cloneRemoteServer(this.servers[0]);
    }
    const empty = createEmptyRemoteServer('default');
    empty.enabled = false;
    return empty;
  }

  setRemoteConfigMemory(remote: RemoteServerConfig): void {
    const sanitized = sanitizeRemoteServer(remote);
    this.servers = [sanitized];
    this.defaultServerId = sanitized.id;
    this.loaded = true;
    this.syncAppStorageSummary();
  }

  async saveRemoteConfig(context: common.Context, remote: RemoteServerConfig): Promise<void> {
    await this.upsertRemoteServer(context, remote, true);
  }

  // --- Remote Android ADB TCP/IP multi-device store & routing ---

  getAdbStoreState(): RemoteAdbStoreState {
    return {
      devices: this.getAdbDevices(),
      defaultDeviceId: this.defaultAdbDeviceId
    };
  }

  getAdbDevices(): AdbDeviceConfig[] {
    const out: AdbDeviceConfig[] = [];
    for (let i = 0; i < this.adbDevices.length; i++) {
      out.push(cloneAdbDevice(this.adbDevices[i]));
    }
    return out;
  }

  getEnabledAdbDevices(): AdbDeviceConfig[] {
    const out: AdbDeviceConfig[] = [];
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].enabled) {
        out.push(cloneAdbDevice(this.adbDevices[i]));
      }
    }
    return out;
  }

  getDefaultAdbDeviceId(): string {
    return this.defaultAdbDeviceId;
  }

  getAdbDeviceById(id: string): AdbDeviceConfig | null {
    const target = (id ?? '').trim();
    if (target.length === 0) {
      return null;
    }
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].id === target) {
        return cloneAdbDevice(this.adbDevices[i]);
      }
    }
    return null;
  }

  getAdbSummaryText(): string {
    return formatRemoteAdbSummary(this.adbDevices, this.defaultAdbDeviceId);
  }

  getCombinedSummaryText(): string {
    return formatCombinedRemoteSummary(
      this.servers,
      this.defaultServerId,
      this.adbDevices,
      this.defaultAdbDeviceId
    );
  }

  setAdbDevicesMemory(devices: AdbDeviceConfig[], defaultDeviceId?: string): void {
    const next: AdbDeviceConfig[] = [];
    const seenIds: Set<string> = new Set();
    for (let i = 0; i < devices.length; i++) {
      const sanitized = sanitizeAdbDevice(devices[i]);
      if (seenIds.has(sanitized.id)) {
        sanitized.id = generateAdbDeviceId();
      }
      seenIds.add(sanitized.id);
      next.push(sanitized);
    }
    this.adbDevices = next;
    this.defaultAdbDeviceId = defaultDeviceId !== undefined ? defaultDeviceId.trim() : this.defaultAdbDeviceId;
    this.reconcileDefaultAdbDeviceId();
    this.loaded = true;
    this.syncAppStorageSummary();
  }

  upsertAdbDeviceMemory(device: AdbDeviceConfig, makeDefault?: boolean): AdbDeviceConfig {
    const sanitized = sanitizeAdbDevice(device);
    let updated = false;
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].id === sanitized.id) {
        this.adbDevices[i] = sanitized;
        updated = true;
        break;
      }
    }
    if (!updated) {
      this.adbDevices.push(sanitized);
    }
    if (makeDefault === true || this.defaultAdbDeviceId.length === 0) {
      this.defaultAdbDeviceId = sanitized.id;
    }
    this.reconcileDefaultAdbDeviceId();
    this.loaded = true;
    this.syncAppStorageSummary();
    return cloneAdbDevice(sanitized);
  }

  deleteAdbDeviceMemory(id: string): boolean {
    const target = (id ?? '').trim();
    const before = this.adbDevices.length;
    const next: AdbDeviceConfig[] = [];
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].id !== target) {
        next.push(this.adbDevices[i]);
      }
    }
    if (next.length === before) {
      return false;
    }
    this.adbDevices = next;
    if (this.defaultAdbDeviceId === target) {
      this.defaultAdbDeviceId = '';
    }
    this.reconcileDefaultAdbDeviceId();
    this.syncAppStorageSummary();
    return true;
  }

  setDefaultAdbDeviceMemory(id: string): boolean {
    const target = (id ?? '').trim();
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].id === target) {
        this.defaultAdbDeviceId = target;
        this.syncAppStorageSummary();
        return true;
      }
    }
    return false;
  }

  setAdbDeviceEnabledMemory(id: string, enabled: boolean): boolean {
    const target = (id ?? '').trim();
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].id === target) {
        this.adbDevices[i].enabled = enabled;
        this.reconcileDefaultAdbDeviceId();
        this.syncAppStorageSummary();
        return true;
      }
    }
    return false;
  }

  updateAdbDeviceModelMemory(id: string, androidModel: string): boolean {
    const target = (id ?? '').trim();
    const cleaned = (androidModel ?? '').trim();
    for (let i = 0; i < this.adbDevices.length; i++) {
      if (this.adbDevices[i].id === target) {
        if (this.adbDevices[i].androidModel === cleaned) {
          return false;
        }
        this.adbDevices[i].androidModel = cleaned;
        return true;
      }
    }
    return false;
  }

  async upsertAdbDevice(
    context: common.Context,
    device: AdbDeviceConfig,
    makeDefault?: boolean
  ): Promise<AdbDeviceConfig> {
    const saved = this.upsertAdbDeviceMemory(device, makeDefault);
    await this.persistAdbState(context);
    return saved;
  }

  async deleteAdbDevice(context: common.Context, id: string): Promise<boolean> {
    const removed = this.deleteAdbDeviceMemory(id);
    if (removed) {
      await this.persistAdbState(context);
    }
    return removed;
  }

  async setDefaultAdbDevice(context: common.Context, id: string): Promise<boolean> {
    const ok = this.setDefaultAdbDeviceMemory(id);
    if (ok) {
      await this.persistAdbState(context);
    }
    return ok;
  }

  async setAdbDeviceEnabled(context: common.Context, id: string, enabled: boolean): Promise<boolean> {
    const ok = this.setAdbDeviceEnabledMemory(id, enabled);
    if (ok) {
      await this.persistAdbState(context);
    }
    return ok;
  }

  async updateAdbDeviceModel(context: common.Context, id: string, androidModel: string): Promise<boolean> {
    const changed = this.updateAdbDeviceModelMemory(id, androidModel);
    if (changed) {
      await this.persistAdbState(context);
    }
    return changed;
  }

  formatAvailableAdbDevicesHint(includeDisabled?: boolean): string {
    const list = includeDisabled === true ? this.adbDevices : this.getEnabledAdbDevices();
    if (list.length === 0) {
      return 'No enabled Android ADB devices available. Ask the user to add or enable one in 设置 -> 远程设备 · SSH / ADB.';
    }
    const items: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const d = list[i];
      const defTag = d.id === this.defaultAdbDeviceId ? ' [default]' : '';
      const stateTag = d.enabled ? '' : ' [disabled]';
      const modelTag = d.androidModel.length > 0 ? `, ${d.androidModel}` : '';
      items.push(`"${d.name}" (id: ${d.id}, ${d.host}:${d.port}${modelTag})${defTag}${stateTag}`);
    }
    return `Available Android ADB devices: ${items.join('; ')}.`;
  }

  private finalizeAdbSelectorMatches(
    rawSelector: string,
    matches: AdbDeviceConfig[],
    includeDisabled: boolean
  ): AdbDeviceResolution {
    if (matches.length === 1) {
      const m = matches[0];
      if (!includeDisabled && !m.enabled) {
        return {
          device: null,
          error: `Android ADB device "${m.name}" (id: ${m.id}, ${m.host}:${m.port}) is currently disabled. ${this.formatAvailableAdbDevicesHint(false)}`
        };
      }
      return {
        device: cloneAdbDevice(m),
        error: ''
      };
    }

    if (!includeDisabled) {
      const enabledMatches: AdbDeviceConfig[] = [];
      for (let i = 0; i < matches.length; i++) {
        if (matches[i].enabled) {
          enabledMatches.push(matches[i]);
        }
      }
      if (enabledMatches.length === 1) {
        return {
          device: cloneAdbDevice(enabledMatches[0]),
          error: ''
        };
      }
      if (enabledMatches.length === 0) {
        return {
          device: null,
          error: `All Android ADB devices matching "${rawSelector}" are disabled. ${this.formatAvailableAdbDevicesHint(false)}`
        };
      }
      matches = enabledMatches;
    }

    const desc: string[] = [];
    const clonedMatches: AdbDeviceConfig[] = [];
    for (let i = 0; i < matches.length; i++) {
      const d = matches[i];
      clonedMatches.push(cloneAdbDevice(d));
      desc.push(`"${d.name}" (id: ${d.id}, ${d.host}:${d.port})`);
    }
    return {
      device: null,
      error: `Ambiguous Android ADB device selector "${rawSelector}" matched ${matches.length} devices: ${desc.join('; ')}. Please specify the exact id or name.`,
      ambiguousMatches: clonedMatches
    };
  }

  resolveAdbDevice(selector?: string, includeDisabled?: boolean): AdbDeviceResolution {
    const allowDisabled = includeDisabled === true;
    const rawSel = (selector ?? '').trim();

    if (rawSel.length > 0) {
      const lowerSel = rawSel.toLowerCase();

      // Priority 1: exact id match
      for (let i = 0; i < this.adbDevices.length; i++) {
        if (this.adbDevices[i].id === rawSel) {
          return this.finalizeAdbSelectorMatches(rawSel, [this.adbDevices[i]], allowDisabled);
        }
      }

      // Priority 2: case-insensitive name match
      const byName: AdbDeviceConfig[] = [];
      for (let i = 0; i < this.adbDevices.length; i++) {
        if (this.adbDevices[i].name.trim().toLowerCase() === lowerSel) {
          byName.push(this.adbDevices[i]);
        }
      }
      if (byName.length > 0) {
        return this.finalizeAdbSelectorMatches(rawSel, byName, allowDisabled);
      }

      // Priority 3: host:port match
      const byHostPort: AdbDeviceConfig[] = [];
      for (let i = 0; i < this.adbDevices.length; i++) {
        const d = this.adbDevices[i];
        if (`${d.host}:${d.port}`.toLowerCase() === lowerSel) {
          byHostPort.push(d);
        }
      }
      if (byHostPort.length > 0) {
        return this.finalizeAdbSelectorMatches(rawSel, byHostPort, allowDisabled);
      }

      // Priority 4: host match
      const byHost: AdbDeviceConfig[] = [];
      for (let i = 0; i < this.adbDevices.length; i++) {
        if (this.adbDevices[i].host.trim().toLowerCase() === lowerSel) {
          byHost.push(this.adbDevices[i]);
        }
      }
      if (byHost.length > 0) {
        return this.finalizeAdbSelectorMatches(rawSel, byHost, allowDisabled);
      }

      return {
        device: null,
        error: `Android ADB device "${rawSel}" not found. ${this.formatAvailableAdbDevicesHint(allowDisabled)}`
      };
    }

    // No selector: use default enabled device, or sole enabled device
    if (this.adbDevices.length === 0) {
      return {
        device: null,
        error: 'No remote Android ADB devices configured. Ask the user to add one in 设置 -> 远程设备 · SSH / ADB.'
      };
    }

    const enabledList = this.getEnabledAdbDevices();
    if (enabledList.length === 0) {
      if (allowDisabled) {
        const def = this.getAdbDeviceById(this.defaultAdbDeviceId);
        return {
          device: def !== null ? def : cloneAdbDevice(this.adbDevices[0]),
          error: ''
        };
      }
      return {
        device: null,
        error: `All ${this.adbDevices.length} configured Android ADB device(s) are disabled. Ask the user to enable one in 设置 -> 远程设备 · SSH / ADB.`
      };
    }

    if (this.defaultAdbDeviceId.length > 0) {
      for (let i = 0; i < enabledList.length; i++) {
        if (enabledList[i].id === this.defaultAdbDeviceId) {
          return {
            device: enabledList[i],
            error: ''
          };
        }
      }
    }

    if (enabledList.length === 1) {
      return {
        device: enabledList[0],
        error: ''
      };
    }

    return {
      device: null,
      error: `Multiple Android ADB devices are enabled and no default is selected. Specify the "device" parameter (id, name, or host:port). ${this.formatAvailableAdbDevicesHint(false)}`,
      ambiguousMatches: enabledList
    };
  }
}
