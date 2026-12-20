/*
 * Remote Android ADB TCP/IP Control Tool (`remote_adb`).
 * Controls configured remote Android devices over classic ADB TCP/IP (`adb tcpip 5555`)
 * via native C++ `adb_client` (`adbExecNative` / `adbSyncNative`):
 * - Multi-device management (`list`, `test`) with concurrent probing & model auto-detection
 * - Shell execution (`exec`), binary-safe `screenshot` (exec-out with sync fallback)
 * - Compact `ui_tree` XML parser with center coordinates & raw XML dump
 * - Touch/input actions (`tap`, `swipe`, `input_text`, `key`, `launch_app`)
 * - Bidirectional file transfer (`pull`, `push`) via ADB `sync:` sub-protocol
 * - Per-device serial lock so actions on the same Android phone never race while
 *   multiple Android phones execute concurrently.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import {
  AdbExecNativeRequest,
  AdbExecNativeResult,
  AdbSyncNativeRequest,
  AdbSyncNativeResult,
  adbExecNative,
  adbSyncNative
} from '../../common/NativeBridge';
import {
  AdbConnectionTestResult,
  registerAdbConnectionTester
} from '../../components/RemoteSshPage';
import { AgentConfigStore, normalizeAdbTmpDir } from '../AgentConfigStore';
import {
  AdbDeviceConfig,
  ToolDefinition,
  ToolFunctionDefinition,
  ToolParameters,
  ToolProperty,
  ToolResult
} from '../types';
import { AgentWorkspace } from './AgentWorkspace';
import { RemoteBashTool } from './RemoteBashTool';

export type RemoteAdbExecRunner = (req: AdbExecNativeRequest) => Promise<AdbExecNativeResult>;
export type RemoteAdbSyncRunner = (req: AdbSyncNativeRequest) => Promise<AdbSyncNativeResult>;

export interface AndroidUiNode {
  ref: number;
  text: string;
  desc: string;
  resourceId: string;
  className: string;
  left: number;
  top: number;
  right: number;
  bottom: number;
  cx: number;
  cy: number;
  clickable: boolean;
  editable: boolean;
  scrollable: boolean;
  checked: boolean;
  enabled: boolean;
  focused: boolean;
}

export interface AndroidUiParseResult {
  totalNodes: number;
  shownNodes: number;
  truncated: boolean;
  nodes: AndroidUiNode[];
  formattedText: string;
}

interface SanitizedAdbDeviceSummary {
  id: string;
  name: string;
  description: string;
  host: string;
  port: number;
  defaultTmpDir: string;
  androidModel: string;
  enabled: boolean;
  isDefault: boolean;
}

interface AdbProbeParsedInfo {
  model: string;
  release: string;
  uidLine: string;
  androidModelLabel: string;
  summary: string;
}

interface AdbMultiTestOutcome {
  device: AdbDeviceConfig;
  res: AdbConnectionTestResult;
}

interface ScreenResolution {
  width: number;
  height: number;
}

interface WorkspacePathCheck {
  ok: boolean;
  absPath: string;
  error: string;
}

interface PngFileCheck {
  ok: boolean;
  bytes: number;
}

interface AdbDeviceListPayload {
  defaultDeviceId: string;
  total: number;
  devices: SanitizedAdbDeviceSummary[];
}

const KEYCODE_ALIASES: Record<string, string> = {
  'home': '3',
  'back': '4',
  'call': '5',
  'endcall': '6',
  'up': '19',
  'down': '20',
  'left': '21',
  'right': '22',
  'center': '23',
  'volume_up': '24',
  'volume_down': '25',
  'power': '26',
  'camera': '27',
  'clear': '28',
  'tab': '61',
  'space': '62',
  'enter': '66',
  'delete': '67',
  'backspace': '67',
  'del': '67',
  'menu': '82',
  'search': '84',
  'play_pause': '85',
  'mute': '91',
  'page_up': '92',
  'page_down': '93',
  'escape': '111',
  'esc': '111',
  'forward_del': '112',
  'move_home': '122',
  'move_end': '123',
  'recents': '187',
  'app_switch': '187',
  'sleep': '223',
  'wakeup': '224',
  'wake': '224',
  'paste': '279',
  'copy': '278',
  'cut': '277'
};

function decodeXmlEntities(raw: string): string {
  if (raw.indexOf('&') < 0) {
    return raw;
  }
  return raw
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&')
    .replace(/&#x([0-9a-fA-F]+);/g, (_m: string, hex: string): string => {
      const cp = parseInt(hex, 16);
      return !Number.isNaN(cp) && cp > 0 && cp <= 0x10ffff ? String.fromCodePoint(cp) : '';
    })
    .replace(/&#(\d+);/g, (_m: string, dec: string): string => {
      const cp = parseInt(dec, 10);
      return !Number.isNaN(cp) && cp > 0 && cp <= 0x10ffff ? String.fromCodePoint(cp) : '';
    });
}

function readXmlAttr(tagBody: string, attrName: string): string {
  const doubleQuotePrefix = `${attrName}="`;
  const dqIdx = tagBody.indexOf(doubleQuotePrefix);
  if (dqIdx >= 0) {
    const start = dqIdx + doubleQuotePrefix.length;
    const end = tagBody.indexOf('"', start);
    if (end >= start) {
      return decodeXmlEntities(tagBody.substring(start, end));
    }
  }
  const singleQuotePrefix = `${attrName}='`;
  const sqIdx = tagBody.indexOf(singleQuotePrefix);
  if (sqIdx >= 0) {
    const start = sqIdx + singleQuotePrefix.length;
    const end = tagBody.indexOf("'", start);
    if (end >= start) {
      return decodeXmlEntities(tagBody.substring(start, end));
    }
  }
  return '';
}

function shortClassName(rawClass: string): string {
  const trimmed = rawClass.trim();
  if (trimmed.length === 0) {
    return 'View';
  }
  const lastDot = trimmed.lastIndexOf('.');
  return lastDot >= 0 && lastDot + 1 < trimmed.length ? trimmed.substring(lastDot + 1) : trimmed;
}

function shortResourceId(rawId: string): string {
  const trimmed = rawId.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const slashIdx = trimmed.indexOf(':id/');
  if (slashIdx >= 0) {
    return trimmed.substring(slashIdx + 4);
  }
  return trimmed;
}

function sanitizeLabel(raw: string, maxLen: number = 80): string {
  const singleLine = raw.replace(/[\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim();
  if (singleLine.length <= maxLen) {
    return singleLine;
  }
  return `${singleLine.substring(0, maxLen - 1)}…`;
}

/**
 * Parses Android `uiautomator dump` XML into a compact list of interactive/labeled nodes
 * with pixel bounds and center coordinates.
 */
export function parseAndroidUiXml(
  xml: string,
  clickableOnly: boolean = false,
  includeAll: boolean = false,
  limit: number = 100
): AndroidUiParseResult {
  const safeLimit = Math.min(Math.max(Math.round(limit), 20), 300);
  const nodes: AndroidUiNode[] = [];
  let totalNodes = 0;
  let truncated = false;

  const nodeRe = /<node\b([^>]*?)\/?>/g;
  const boundsRe = /^\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]$/;
  let match: RegExpExecArray | null = nodeRe.exec(xml);
  while (match !== null) {
    totalNodes += 1;
    const attrs = match[1] ?? '';
    const boundsRaw = readXmlAttr(attrs, 'bounds').trim();
    const bMatch = boundsRe.exec(boundsRaw);
    if (bMatch !== null) {
      const left = parseInt(bMatch[1], 10);
      const top = parseInt(bMatch[2], 10);
      const right = parseInt(bMatch[3], 10);
      const bottom = parseInt(bMatch[4], 10);
      const width = right - left;
      const height = bottom - top;

      if (width > 0 && height > 0) {
        const text = sanitizeLabel(readXmlAttr(attrs, 'text'));
        const desc = sanitizeLabel(readXmlAttr(attrs, 'content-desc'));
        const resourceId = shortResourceId(readXmlAttr(attrs, 'resource-id'));
        const className = shortClassName(readXmlAttr(attrs, 'class'));
        const clickable = readXmlAttr(attrs, 'clickable') === 'true';
        const scrollable = readXmlAttr(attrs, 'scrollable') === 'true';
        const checked = readXmlAttr(attrs, 'checked') === 'true';
        const enabled = readXmlAttr(attrs, 'enabled') !== 'false';
        const focused = readXmlAttr(attrs, 'focused') === 'true';
        const lowerClass = className.toLowerCase();
        const editable = lowerClass.includes('edittext') || lowerClass.includes('autocompletetextview');

        const hasLabel = text.length > 0 || desc.length > 0;
        const isInteractive = clickable || editable || scrollable || checked;
        let keep = false;
        if (clickableOnly) {
          keep = clickable || editable;
        } else if (includeAll) {
          keep = true;
        } else {
          keep = hasLabel || isInteractive;
        }

        if (keep) {
          if (nodes.length < safeLimit) {
            nodes.push({
              ref: nodes.length + 1,
              text: text,
              desc: desc,
              resourceId: resourceId,
              className: className,
              left: left,
              top: top,
              right: right,
              bottom: bottom,
              cx: Math.round((left + right) / 2),
              cy: Math.round((top + bottom) / 2),
              clickable: clickable,
              editable: editable,
              scrollable: scrollable,
              checked: checked,
              enabled: enabled,
              focused: focused
            });
          } else {
            truncated = true;
          }
        }
      }
    }
    match = nodeRe.exec(xml);
  }

  const lines: string[] = [];
  for (let i = 0; i < nodes.length; i++) {
    const n = nodes[i];
    const parts: string[] = [
      `[@${n.ref}]`,
      `(${n.cx},${n.cy})`,
      `[${n.left},${n.top}][${n.right},${n.bottom}]`,
      n.className
    ];
    if (n.text.length > 0) {
      parts.push(`text="${n.text}"`);
    }
    if (n.desc.length > 0 && n.desc !== n.text) {
      parts.push(`desc="${n.desc}"`);
    }
    if (n.resourceId.length > 0) {
      parts.push(`id="${n.resourceId}"`);
    }
    const flags: string[] = [];
    if (n.clickable) flags.push('clickable');
    if (n.editable) flags.push('editable');
    if (n.scrollable) flags.push('scrollable');
    if (n.checked) flags.push('checked');
    if (n.focused) flags.push('focused');
    if (!n.enabled) flags.push('disabled');
    if (flags.length > 0) {
      parts.push(`{${flags.join(',')}}`);
    }
    lines.push(parts.join(' | '));
  }

  return {
    totalNodes: totalNodes,
    shownNodes: nodes.length,
    truncated: truncated,
    nodes: nodes,
    formattedText: lines.join('\n')
  };
}

export class RemoteAdbTool {
  private static customExecRunner: RemoteAdbExecRunner | null = null;
  private static customSyncRunner: RemoteAdbSyncRunner | null = null;
  private static deviceQueues: Map<string, Promise<void>> = new Map();
  private static resolutionCache: Map<string, ScreenResolution> = new Map();

  static setCustomRunners(
    execRunner: RemoteAdbExecRunner | null,
    syncRunner: RemoteAdbSyncRunner | null = null
  ): void {
    RemoteAdbTool.customExecRunner = execRunner;
    RemoteAdbTool.customSyncRunner = syncRunner;
  }

  static getDefinition(): ToolDefinition {
    const props: Record<string, ToolProperty> = {
      'action': new ToolProperty(
        'string',
        'ADB action to perform: "list", "test", "exec", "screenshot", "ui_tree", "tap", "swipe", "input_text", "key", "launch_app", "pull", or "push".'
      ),
      'device': new ToolProperty(
        'string',
        'Optional target Android device selector (id, name, host:port, or host). Omit to use the default enabled device (or probe all enabled devices when action="test").'
      ),
      'command': new ToolProperty(
        'string',
        'Remote adb shell command to execute (required when action="exec").'
      ),
      'output_path': new ToolProperty(
        'string',
        'Optional local workspace destination path for action="screenshot" (default: .tmp/adb_screen_*.png) or raw XML path for action="ui_tree".'
      ),
      'clickable_only': new ToolProperty(
        'boolean',
        'For action="ui_tree": keep only clickable/editable nodes (default: false).'
      ),
      'include_all': new ToolProperty(
        'boolean',
        'For action="ui_tree": include unlabeled container nodes (default: false).'
      ),
      'limit': new ToolProperty(
        'number',
        'For action="ui_tree": max parsed nodes to return in text output (default: 100, range: 20-300).'
      ),
      'x': new ToolProperty('number', 'Target screen X pixel coordinate (required for action="tap").'),
      'y': new ToolProperty('number', 'Target screen Y pixel coordinate (required for action="tap").'),
      'click_mode': new ToolProperty(
        'string',
        'For action="tap": "click" (default), "double", or "long".'
      ),
      'direction': new ToolProperty(
        'string',
        'For action="swipe" when coordinates are omitted: "up", "down", "left", or "right".'
      ),
      'x1': new ToolProperty('number', 'Swipe start X pixel coordinate.'),
      'y1': new ToolProperty('number', 'Swipe start Y pixel coordinate.'),
      'x2': new ToolProperty('number', 'Swipe end X pixel coordinate.'),
      'y2': new ToolProperty('number', 'Swipe end Y pixel coordinate.'),
      'duration_ms': new ToolProperty(
        'number',
        'Duration in ms for swipe or long-press tap (default: 320 for swipe / 600 for long press, range: 100-5000).'
      ),
      'content': new ToolProperty(
        'string',
        'Text content for action="input_text". ASCII uses `input text`; non-ASCII/Chinese tries ADBKeyboard broadcast or clipboard paste fallback.'
      ),
      'clear_first': new ToolProperty(
        'boolean',
        'For action="input_text": best-effort delete existing input text before typing (default: false).'
      ),
      'auto_send': new ToolProperty(
        'boolean',
        'For action="input_text": send KEYCODE_ENTER (66) after typing (default: false).'
      ),
      'key': new ToolProperty(
        'string',
        'For action="key": alias ("back", "home", "recents", "enter", "delete", "power", "wakeup", "volume_up", "volume_down", "tab", "menu") or raw numeric Android KEYCODE.'
      ),
      'package_name': new ToolProperty(
        'string',
        'Android package name for action="launch_app" (e.g. "com.android.settings").'
      ),
      'activity_name': new ToolProperty(
        'string',
        'Optional Activity name for action="launch_app" (uses `am start -n <pkg>/<activity>` when set, otherwise `monkey -p`).'
      ),
      'remote_path': new ToolProperty(
        'string',
        'Absolute path on the Android device (required for action="pull" and action="push", e.g. "/sdcard/Download/a.apk").'
      ),
      'local_path': new ToolProperty(
        'string',
        'Path inside Swai workspace (required for action="push"; optional destination for action="pull", defaults to .tmp/<basename>).'
      ),
      'timeout_seconds': new ToolProperty(
        'number',
        'Optional ADB connect + operation timeout in seconds (3-300, default: 30; 60 recommended for pull/push).'
      )
    };
    const params = new ToolParameters(props, ['action']);
    const func = new ToolFunctionDefinition(
      'remote_adb',
      'Control configured remote Android devices over classic ADB TCP/IP (`adb tcpip 5555`). Supports multi-device routing (`list`/`test`), shell `exec`, `screenshot`, `ui_tree`, `tap`/`swipe`/`input_text`/`key`, `launch_app`, and `pull`/`push` file transfer.',
      params
    );
    return new ToolDefinition(func);
  }

  static clampTimeoutSeconds(raw?: number, defaultValue: number = 30): number {
    if (typeof raw !== 'number' || Number.isNaN(raw) || !Number.isFinite(raw)) {
      return defaultValue;
    }
    const rounded = Math.round(raw);
    if (rounded < 3) return 3;
    if (rounded > 300) return 300;
    return rounded;
  }

  static clampDurationMs(raw?: number, defaultValue: number = 320): number {
    if (typeof raw !== 'number' || Number.isNaN(raw) || !Number.isFinite(raw)) {
      return defaultValue;
    }
    const rounded = Math.round(raw);
    if (rounded < 100) return 100;
    if (rounded > 5000) return 5000;
    return rounded;
  }

  private static getEffectivePort(dev: AdbDeviceConfig): number {
    return dev.port > 0 && dev.port <= 65535 ? Math.round(dev.port) : 5555;
  }

  private static getKeyDir(): string {
    try {
      const ctx = AppStorage.get<common.Context>('abilityContext');
      if (ctx !== undefined && ctx.filesDir && ctx.filesDir.length > 0) {
        return ctx.filesDir;
      }
    } catch (_err) {
      // Headless unit test environment
    }
    return '';
  }

  private static async ensureConfigLoaded(): Promise<void> {
    const store = AgentConfigStore.getInstance();
    if (store.isLoaded()) {
      return;
    }
    try {
      const ctx = AppStorage.get<common.Context>('abilityContext');
      if (ctx !== undefined) {
        await store.ensureLoaded(ctx);
      }
    } catch (_err) {
      // Headless unit test environment
    }
  }

  /**
   * Serializes stateful UI/screen operations per Android device ID while allowing
   * concurrent execution across different Android devices.
   */
  private static async withDeviceLock<T>(deviceId: string, task: () => Promise<T>): Promise<T> {
    const key = deviceId.trim().length > 0 ? deviceId.trim() : '_default';
    const prev = RemoteAdbTool.deviceQueues.get(key) ?? Promise.resolve();
    let release: () => void = (): void => {};
    const gate = new Promise<void>((resolve: () => void) => {
      release = resolve;
    });
    const tail = prev.then(() => gate, () => gate);
    RemoteAdbTool.deviceQueues.set(key, tail);

    await prev;
    try {
      return await task();
    } finally {
      release();
      if (RemoteAdbTool.deviceQueues.get(key) === tail) {
        RemoteAdbTool.deviceQueues.delete(key);
      }
    }
  }

  private static async runExec(req: AdbExecNativeRequest): Promise<AdbExecNativeResult> {
    const runner: RemoteAdbExecRunner = RemoteAdbTool.customExecRunner ?? adbExecNative;
    return await runner(req);
  }

  private static async runSync(req: AdbSyncNativeRequest): Promise<AdbSyncNativeResult> {
    const runner: RemoteAdbSyncRunner = RemoteAdbTool.customSyncRunner ?? adbSyncNative;
    return await runner(req);
  }

  private static formatDeviceTag(dev: AdbDeviceConfig): string {
    return `[ADB ${dev.name} (${dev.host.trim()}:${RemoteAdbTool.getEffectivePort(dev)}) | id: ${dev.id}]`;
  }

  private static ok(toolCallId: string, output: string): ToolResult {
    return {
      toolCallId: toolCallId,
      toolName: 'remote_adb',
      output: output,
      isError: false
    };
  }

  private static fail(toolCallId: string, error: string, output: string = ''): ToolResult {
    return {
      toolCallId: toolCallId,
      toolName: 'remote_adb',
      output: output,
      error: error,
      isError: true
    };
  }

  /**
   * Resolves a local path strictly inside Swai's workspace root to prevent path traversal.
   */
  static resolveWorkspaceFilePath(rawPath: string, defaultRelativePath: string): WorkspacePathCheck {
    const ws = AgentWorkspace.getInstance();
    const root = ws.getWorkspaceRoot().replace(/\/+$/, '');
    const candidate = rawPath.trim().length > 0 ? rawPath.trim() : defaultRelativePath;

    const normalizedRaw = candidate.replace(/\\/g, '/');
    const rawSegs = normalizedRaw.split('/');
    for (let i = 0; i < rawSegs.length; i++) {
      if (rawSegs[i] === '..') {
        return {
          ok: false,
          absPath: '',
          error: `Path traversal ("..") is not allowed in local path: "${candidate}"`
        };
      }
    }

    const resolved = ws.resolvePath(normalizedRaw);
    if (resolved !== root && !resolved.startsWith(`${root}/`)) {
      return {
        ok: false,
        absPath: '',
        error: `Local path "${candidate}" must stay inside Swai workspace (${root}).`
      };
    }

    const lastSlash = resolved.lastIndexOf('/');
    if (lastSlash > 0) {
      ws.ensureDir(resolved.substring(0, lastSlash));
    }
    return {
      ok: true,
      absPath: resolved,
      error: ''
    };
  }

  private static parseProbeOutput(rawOutput: string, fallbackHostPort: string): AdbProbeParsedInfo {
    let model = '';
    let release = '';
    let uidLine = '';
    const lines = (rawOutput ?? '').replace(/\r/g, '').split('\n');
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (line.length === 0) continue;
      if (line.startsWith('model=')) {
        model = line.substring('model='.length).trim();
      } else if (line.startsWith('release=')) {
        release = line.substring('release='.length).trim();
      } else if (line.startsWith('uid=')) {
        uidLine = line;
      }
    }
    let label = '';
    if (model.length > 0 && release.length > 0) {
      label = `${model} (Android ${release})`;
    } else if (model.length > 0) {
      label = model;
    } else if (release.length > 0) {
      label = `Android ${release}`;
    }

    const summaryParts: string[] = [];
    if (label.length > 0) summaryParts.push(label);
    if (uidLine.length > 0) summaryParts.push(uidLine);
    const summary = summaryParts.length > 0 ? summaryParts.join(' · ') : fallbackHostPort;

    return {
      model: model,
      release: release,
      uidLine: uidLine,
      androidModelLabel: label,
      summary: summary
    };
  }

  /**
   * Probes connectivity & device metadata for one Android ADB device.
   * Wired to `RemoteSshPage.ets` via `registerAdbConnectionTester`.
   */
  static async testConnectionForUi(
    device: AdbDeviceConfig,
    timeoutSeconds: number = 20
  ): Promise<AdbConnectionTestResult> {
    const host = (device.host ?? '').trim();
    const port = RemoteAdbTool.getEffectivePort(device);
    if (host.length === 0) {
      return {
        ok: false,
        summary: '',
        reason: 'error',
        error: '缺少 Android 设备 IP / Host'
      };
    }

    const res = await RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: '',
      mode: 'test',
      keyDir: RemoteAdbTool.getKeyDir(),
      timeoutSeconds: RemoteAdbTool.clampTimeoutSeconds(timeoutSeconds, 20)
    });

    if (!res.ok) {
      return {
        ok: false,
        summary: '',
        reason: res.reason || 'error',
        error: res.error || `ADB exit ${res.exitCode}`
      };
    }

    const parsed = RemoteAdbTool.parseProbeOutput(res.output, `${host}:${port}`);
    return {
      ok: true,
      summary: parsed.summary,
      androidModel: parsed.androidModelLabel,
      reason: 'ok'
    };
  }

  private static formatDeviceList(devices: AdbDeviceConfig[], defaultDeviceId: string): string {
    if (devices.length === 0) {
      return 'No remote Android ADB devices configured. Ask the user to add one in 设置 -> 远程设备 · SSH / ADB.';
    }
    const summaries: SanitizedAdbDeviceSummary[] = [];
    for (let i = 0; i < devices.length; i++) {
      const d = devices[i];
      summaries.push({
        id: d.id,
        name: d.name,
        description: d.description,
        host: d.host,
        port: RemoteAdbTool.getEffectivePort(d),
        defaultTmpDir: normalizeAdbTmpDir(d.defaultTmpDir),
        androidModel: d.androidModel,
        enabled: d.enabled,
        isDefault: d.id === defaultDeviceId
      });
    }
    const payload: AdbDeviceListPayload = {
      defaultDeviceId: defaultDeviceId,
      total: summaries.length,
      devices: summaries
    };
    return JSON.stringify(payload, null, 2);
  }

  private static async persistDetectedModelBestEffort(dev: AdbDeviceConfig, modelLabel: string): Promise<void> {
    const cleaned = modelLabel.trim();
    if (cleaned.length === 0 || cleaned === dev.androidModel) {
      return;
    }
    const store = AgentConfigStore.getInstance();
    try {
      const ctx = AppStorage.get<common.Context>('abilityContext');
      if (ctx !== undefined) {
        await store.updateAdbDeviceModel(ctx, dev.id, cleaned);
      } else {
        store.updateAdbDeviceModelMemory(dev.id, cleaned);
      }
    } catch (_err) {
      store.updateAdbDeviceModelMemory(dev.id, cleaned);
    }
  }

  private static async handleTestAction(
    toolCallId: string,
    selector: string,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const store = AgentConfigStore.getInstance();

    if (selector.length > 0) {
      const resolved = store.resolveAdbDevice(selector, true);
      if (resolved.device === null) {
        return RemoteAdbTool.fail(toolCallId, resolved.error);
      }
      const dev = resolved.device;
      const testRes = await RemoteAdbTool.testConnectionForUi(dev, timeoutSeconds);
      const disabledNote = dev.enabled ? '' : 'Note: this device is currently disabled in settings.\n';
      const tag = RemoteAdbTool.formatDeviceTag(dev);
      if (testRes.ok) {
        if (testRes.androidModel) {
          await RemoteAdbTool.persistDetectedModelBestEffort(dev, testRes.androidModel);
        }
        return RemoteAdbTool.ok(toolCallId, `${disabledNote}${tag}\n[OK] ${testRes.summary}`);
      }
      return RemoteAdbTool.fail(
        toolCallId,
        testRes.error || 'ADB connectivity test failed',
        `${disabledNote}${tag}\n[FAIL] ${testRes.error || testRes.reason || 'failed'}`
      );
    }

    const targets = store.getEnabledAdbDevices();
    if (targets.length === 0) {
      return RemoteAdbTool.fail(toolCallId, store.formatAvailableAdbDevicesHint(false));
    }

    const promises: Promise<AdbMultiTestOutcome>[] = [];
    for (let i = 0; i < targets.length; i++) {
      const dev = targets[i];
      const probeOne = async (): Promise<AdbMultiTestOutcome> => {
        try {
          const r = await RemoteAdbTool.testConnectionForUi(dev, timeoutSeconds);
          if (r.ok && r.androidModel) {
            await RemoteAdbTool.persistDetectedModelBestEffort(dev, r.androidModel);
          }
          return { device: dev, res: r };
        } catch (err) {
          return {
            device: dev,
            res: { ok: false, summary: '', reason: 'error', error: `${err}` }
          };
        }
      };
      promises.push(probeOne());
    }

    const outcomes = await Promise.all(promises);
    let okCount = 0;
    const lines: string[] = [];
    for (let i = 0; i < outcomes.length; i++) {
      const item = outcomes[i];
      const d = item.device;
      const r = item.res;
      if (r.ok) {
        okCount += 1;
        lines.push(`[OK] ${d.name} (id: ${d.id}, ${d.host}:${RemoteAdbTool.getEffectivePort(d)}) -> ${r.summary}`);
      } else {
        lines.push(`[FAIL] ${d.name} (id: ${d.id}, ${d.host}:${RemoteAdbTool.getEffectivePort(d)}) -> ${r.error || r.reason || 'failed'}`);
      }
    }
    const body = `ADB connectivity check (${okCount}/${outcomes.length} reachable):\n${lines.join('\n')}`;
    if (okCount === 0) {
      return RemoteAdbTool.fail(toolCallId, `All ${outcomes.length} enabled Android ADB device(s) failed connectivity check.`, body);
    }
    return RemoteAdbTool.ok(toolCallId, body);
  }

  private static verifyPngFile(absPath: string): PngFileCheck {
    try {
      const st = fs.statSync(absPath);
      if (!st || st.size < 8) {
        return { ok: false, bytes: st ? st.size : 0 };
      }
      const f = fs.openSync(absPath, fs.OpenMode.READ_ONLY);
      try {
        const hdr = new ArrayBuffer(8);
        const n = fs.readSync(f.fd, hdr);
        if (n < 8) {
          return { ok: false, bytes: st.size };
        }
        const v = new Uint8Array(hdr);
        const isPng = v[0] === 0x89 && v[1] === 0x50 && v[2] === 0x4e && v[3] === 0x47;
        return { ok: isPng, bytes: st.size };
      } finally {
        fs.closeSync(f);
      }
    } catch (_err) {
      return { ok: false, bytes: 0 };
    }
  }

  private static async handleScreenshot(
    toolCallId: string,
    dev: AdbDeviceConfig,
    rawOutputPath: string,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const defaultRel = `.tmp/adb_screen_${Date.now()}.png`;
    const pathCheck = RemoteAdbTool.resolveWorkspaceFilePath(rawOutputPath, defaultRel);
    if (!pathCheck.ok) {
      return RemoteAdbTool.fail(toolCallId, pathCheck.error);
    }
    const localPath = pathCheck.absPath;
    const host = dev.host.trim();
    const port = RemoteAdbTool.getEffectivePort(dev);
    const keyDir = RemoteAdbTool.getKeyDir();
    const tag = RemoteAdbTool.formatDeviceTag(dev);

    // Strategy 1: binary-safe `exec:` (`exec-out screencap -p`) directly streamed to localPath
    const execOutRes = await RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: 'screencap -p',
      mode: 'exec-out',
      outputFilePath: localPath,
      keyDir: keyDir,
      timeoutSeconds: timeoutSeconds
    });

    if (execOutRes.ok) {
      // In unit tests with custom runners, localPath may not be physically written; check bytesTransferred fallback
      if (RemoteAdbTool.customExecRunner !== null && execOutRes.bytesTransferred > 0) {
        return RemoteAdbTool.ok(
          toolCallId,
          `${tag}\nCaptured Android screenshot to ${localPath} (${execOutRes.bytesTransferred} bytes via exec-out).`
        );
      }
      const check = RemoteAdbTool.verifyPngFile(localPath);
      if (check.ok) {
        return RemoteAdbTool.ok(
          toolCallId,
          `${tag}\nCaptured Android screenshot to ${localPath} (${check.bytes} bytes via exec-out).`
        );
      }
    }

    // Strategy 2: fallback for older Android (e.g. Android 4.x without `exec:`): screencap to remote tmp + sync pull
    const tmpDir = normalizeAdbTmpDir(dev.defaultTmpDir);
    const remoteTmp = `${tmpDir}/_swai_cap_${Date.now()}.png`;
    const quotedRemote = `'${RemoteBashTool.escapeSingleQuotes(remoteTmp)}'`;
    const capRes = await RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: `screencap -p ${quotedRemote}`,
      mode: 'shell',
      keyDir: keyDir,
      timeoutSeconds: timeoutSeconds
    });
    if (!capRes.ok) {
      return RemoteAdbTool.fail(
        toolCallId,
        `Screenshot failed (exec-out: ${execOutRes.error || execOutRes.reason}; fallback screencap: ${capRes.error || capRes.reason})`
      );
    }

    const pullRes = await RemoteAdbTool.runSync({
      host: host,
      port: port,
      direction: 'pull',
      remotePath: remoteTmp,
      localPath: localPath,
      keyDir: keyDir,
      timeoutSeconds: timeoutSeconds
    });

    // Best-effort remote cleanup
    void RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: `rm -f ${quotedRemote}`,
      mode: 'shell',
      keyDir: keyDir,
      timeoutSeconds: 8
    }).catch(() => {});

    if (!pullRes.ok) {
      return RemoteAdbTool.fail(toolCallId, `Screenshot sync pull failed: ${pullRes.error || pullRes.reason}`);
    }

    if (RemoteAdbTool.customSyncRunner === null) {
      const check = RemoteAdbTool.verifyPngFile(localPath);
      if (!check.ok) {
        return RemoteAdbTool.fail(
          toolCallId,
          `Screenshot file at ${localPath} is empty or not a valid PNG (${check.bytes} bytes; target screen may have FLAG_SECURE).`
        );
      }
    }

    return RemoteAdbTool.ok(
      toolCallId,
      `${tag}\nCaptured Android screenshot to ${localPath} (${pullRes.bytesTransferred} bytes via screencap+sync).`
    );
  }

  private static async handleUiTree(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const clickableOnly = args['clickable_only'] === true;
    const includeAll = args['include_all'] === true;
    const rawLimit = typeof args['limit'] === 'number' ? (args['limit'] as number) : 100;
    const rawOutPath = typeof args['output_path'] === 'string' ? (args['output_path'] as string) : '';

    const defaultRel = `.tmp/adb_ui_${Date.now()}.xml`;
    const pathCheck = RemoteAdbTool.resolveWorkspaceFilePath(rawOutPath, defaultRel);
    if (!pathCheck.ok) {
      return RemoteAdbTool.fail(toolCallId, pathCheck.error);
    }
    const localXmlPath = pathCheck.absPath;

    const host = dev.host.trim();
    const port = RemoteAdbTool.getEffectivePort(dev);
    const keyDir = RemoteAdbTool.getKeyDir();
    const tmpDir = normalizeAdbTmpDir(dev.defaultTmpDir);
    const remoteXml = `${tmpDir}/_swai_ui_${Date.now()}.xml`;
    const quotedRemote = `'${RemoteBashTool.escapeSingleQuotes(remoteXml)}'`;
    const tag = RemoteAdbTool.formatDeviceTag(dev);

    const dumpRes = await RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: `rm -f ${quotedRemote} && uiautomator dump ${quotedRemote}`,
      mode: 'shell',
      keyDir: keyDir,
      timeoutSeconds: timeoutSeconds
    });
    if (!dumpRes.ok) {
      return RemoteAdbTool.fail(toolCallId, `uiautomator dump failed: ${dumpRes.error || dumpRes.reason}`);
    }

    let xmlText = '';
    const pullRes = await RemoteAdbTool.runSync({
      host: host,
      port: port,
      direction: 'pull',
      remotePath: remoteXml,
      localPath: localXmlPath,
      keyDir: keyDir,
      timeoutSeconds: timeoutSeconds
    });

    if (pullRes.ok) {
      try {
        xmlText = fs.readTextSync(localXmlPath);
      } catch (_readErr) {
        xmlText = '';
      }
    }

    if (xmlText.trim().length === 0) {
      const catRes = await RemoteAdbTool.runExec({
        host: host,
        port: port,
        command: `cat ${quotedRemote}`,
        mode: 'shell',
        keyDir: keyDir,
        timeoutSeconds: timeoutSeconds
      });
      if (catRes.ok && catRes.output.includes('<hierarchy')) {
        xmlText = catRes.output;
        try {
          const f = fs.openSync(localXmlPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
          try {
            fs.writeSync(f.fd, xmlText);
          } finally {
            fs.closeSync(f);
          }
        } catch (_writeErr) {}
      }
    }

    // Best-effort remote cleanup
    void RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: `rm -f ${quotedRemote}`,
      mode: 'shell',
      keyDir: keyDir,
      timeoutSeconds: 8
    }).catch(() => {});

    if (xmlText.trim().length === 0) {
      return RemoteAdbTool.fail(
        toolCallId,
        `Failed to retrieve UI hierarchy XML from Android device (dump output: ${(dumpRes.output ?? '').trim()}).`
      );
    }

    const parsed = parseAndroidUiXml(xmlText, clickableOnly, includeAll, rawLimit);
    const truncNote = parsed.truncated ? ' (truncated; increase limit or set clickable_only=true)' : '';
    const header =
      `${tag}\n` +
      `UI Tree: ${parsed.shownNodes}/${parsed.totalNodes} nodes${truncNote}\n` +
      `XML: ${localXmlPath}`;
    const body = parsed.formattedText.length > 0
      ? `${header}\n${parsed.formattedText}`
      : `${header}\n(No matching UI nodes found; try include_all=true or action="screenshot")`;
    return RemoteAdbTool.ok(toolCallId, body);
  }

  private static async getScreenResolution(
    dev: AdbDeviceConfig,
    timeoutSeconds: number
  ): Promise<ScreenResolution> {
    const cached = RemoteAdbTool.resolutionCache.get(dev.id);
    if (cached !== undefined) {
      return cached;
    }
    const fallback: ScreenResolution = { width: 1080, height: 1920 };
    try {
      const res = await RemoteAdbTool.runExec({
        host: dev.host.trim(),
        port: RemoteAdbTool.getEffectivePort(dev),
        command: 'wm size',
        mode: 'shell',
        keyDir: RemoteAdbTool.getKeyDir(),
        timeoutSeconds: Math.min(timeoutSeconds, 10)
      });
      if (res.ok) {
        // Prefer "Override size: WxH" if present, else "Physical size: WxH"
        const overrideMatch = /Override size:\s*(\d+)x(\d+)/i.exec(res.output);
        const physMatch = /Physical size:\s*(\d+)x(\d+)/i.exec(res.output);
        const m = overrideMatch ?? physMatch;
        if (m !== null) {
          const w = parseInt(m[1], 10);
          const h = parseInt(m[2], 10);
          if (w > 100 && h > 100) {
            const parsed: ScreenResolution = { width: w, height: h };
            RemoteAdbTool.resolutionCache.set(dev.id, parsed);
            return parsed;
          }
        }
      }
    } catch (_err) {}
    return fallback;
  }

  private static async handleTap(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const rawX = args['x'];
    const rawY = args['y'];
    if (typeof rawX !== 'number' || !Number.isFinite(rawX) ||
      typeof rawY !== 'number' || !Number.isFinite(rawY)) {
      return RemoteAdbTool.fail(toolCallId, 'Parameters "x" and "y" must be finite numbers when action="tap".');
    }
    const x = Math.round(rawX);
    const y = Math.round(rawY);
    const clickMode = typeof args['click_mode'] === 'string'
      ? (args['click_mode'] as string).trim().toLowerCase()
      : 'click';

    let cmd = `input tap ${x} ${y}`;
    let desc = `tap (${x}, ${y})`;
    if (clickMode === 'double') {
      cmd = `input tap ${x} ${y} && input tap ${x} ${y}`;
      desc = `double-tap (${x}, ${y})`;
    } else if (clickMode === 'long') {
      const dur = RemoteAdbTool.clampDurationMs(args['duration_ms'] as number | undefined, 600);
      cmd = `input swipe ${x} ${y} ${x} ${y} ${dur}`;
      desc = `long-press (${x}, ${y}) for ${dur}ms`;
    }

    const res = await RemoteAdbTool.runExec({
      host: dev.host.trim(),
      port: RemoteAdbTool.getEffectivePort(dev),
      command: cmd,
      mode: 'shell',
      keyDir: RemoteAdbTool.getKeyDir(),
      timeoutSeconds: timeoutSeconds
    });
    if (!res.ok) {
      return RemoteAdbTool.fail(toolCallId, `ADB ${desc} failed: ${res.error || res.reason}`);
    }
    return RemoteAdbTool.ok(toolCallId, `${RemoteAdbTool.formatDeviceTag(dev)}\nExecuted ${desc}.`);
  }

  private static async handleSwipe(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const hasCoords =
      typeof args['x1'] === 'number' && Number.isFinite(args['x1'] as number) &&
      typeof args['y1'] === 'number' && Number.isFinite(args['y1'] as number) &&
      typeof args['x2'] === 'number' && Number.isFinite(args['x2'] as number) &&
      typeof args['y2'] === 'number' && Number.isFinite(args['y2'] as number);

    let x1 = 0;
    let y1 = 0;
    let x2 = 0;
    let y2 = 0;
    if (hasCoords) {
      x1 = Math.round(args['x1'] as number);
      y1 = Math.round(args['y1'] as number);
      x2 = Math.round(args['x2'] as number);
      y2 = Math.round(args['y2'] as number);
    } else {
      const dir = typeof args['direction'] === 'string'
        ? (args['direction'] as string).trim().toLowerCase()
        : '';
      if (dir !== 'up' && dir !== 'down' && dir !== 'left' && dir !== 'right') {
        return RemoteAdbTool.fail(
          toolCallId,
          'Provide either "direction" ("up"|"down"|"left"|"right") or all four of "x1", "y1", "x2", "y2" for action="swipe".'
        );
      }
      const screen = await RemoteAdbTool.getScreenResolution(dev, timeoutSeconds);
      const midX = Math.round(screen.width * 0.5);
      const midY = Math.round(screen.height * 0.5);
      if (dir === 'up') {
        x1 = midX; y1 = Math.round(screen.height * 0.78);
        x2 = midX; y2 = Math.round(screen.height * 0.25);
      } else if (dir === 'down') {
        x1 = midX; y1 = Math.round(screen.height * 0.25);
        x2 = midX; y2 = Math.round(screen.height * 0.78);
      } else if (dir === 'left') {
        x1 = Math.round(screen.width * 0.82); y1 = midY;
        x2 = Math.round(screen.width * 0.18); y2 = midY;
      } else {
        x1 = Math.round(screen.width * 0.18); y1 = midY;
        x2 = Math.round(screen.width * 0.82); y2 = midY;
      }
    }

    const durationMs = RemoteAdbTool.clampDurationMs(args['duration_ms'] as number | undefined, 320);
    const cmd = `input swipe ${x1} ${y1} ${x2} ${y2} ${durationMs}`;
    const res = await RemoteAdbTool.runExec({
      host: dev.host.trim(),
      port: RemoteAdbTool.getEffectivePort(dev),
      command: cmd,
      mode: 'shell',
      keyDir: RemoteAdbTool.getKeyDir(),
      timeoutSeconds: timeoutSeconds
    });
    if (!res.ok) {
      return RemoteAdbTool.fail(toolCallId, `ADB swipe failed: ${res.error || res.reason}`);
    }
    return RemoteAdbTool.ok(
      toolCallId,
      `${RemoteAdbTool.formatDeviceTag(dev)}\nSwiped (${x1},${y1}) -> (${x2},${y2}) in ${durationMs}ms.`
    );
  }

  private static encodeAsciiForInputText(text: string): string {
    // Android `input text` treats `%s` as space and passes the rest to the shell.
    const withSpaces = text.replace(/ /g, '%s');
    return `'${RemoteBashTool.escapeSingleQuotes(withSpaces)}'`;
  }

  private static async handleInputText(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    if (typeof args['content'] !== 'string') {
      return RemoteAdbTool.fail(toolCallId, 'Parameter "content" is required when action="input_text".');
    }
    const content = args['content'] as string;
    const clearFirst = args['clear_first'] === true;
    const autoSend = args['auto_send'] === true;
    const host = dev.host.trim();
    const port = RemoteAdbTool.getEffectivePort(dev);
    const keyDir = RemoteAdbTool.getKeyDir();
    const tag = RemoteAdbTool.formatDeviceTag(dev);

    const cmds: string[] = [];
    if (clearFirst) {
      cmds.push('input keyevent 123; i=0; while [ $i -lt 24 ]; do input keyevent 67; i=$((i+1)); done');
    }

    const isPureAscii = /^[\x20-\x7e]*$/.test(content);
    let methodUsed = 'input text';

    if (isPureAscii) {
      if (content.length > 0) {
        cmds.push(`input text ${RemoteAdbTool.encodeAsciiForInputText(content)}`);
      }
      if (autoSend) {
        cmds.push('input keyevent 66');
      }
      const res = await RemoteAdbTool.runExec({
        host: host,
        port: port,
        command: cmds.length > 0 ? cmds.join(' && ') : 'true',
        mode: 'shell',
        keyDir: keyDir,
        timeoutSeconds: timeoutSeconds
      });
      if (!res.ok) {
        return RemoteAdbTool.fail(toolCallId, `ADB input_text failed: ${res.error || res.reason}`);
      }
      return RemoteAdbTool.ok(toolCallId, `${tag}\nTyped ${content.length} ASCII char(s) via ${methodUsed}${autoSend ? ' + Enter' : ''}.`);
    }

    // Non-ASCII (e.g. Chinese): try ADBKeyboard broadcast first, then clipboard paste fallback
    const b64 = RemoteBashTool.encodeUtf8Base64(content);
    const b64Quoted = `'${RemoteBashTool.escapeSingleQuotes(b64)}'`;
    const clearPrefix = clearFirst
      ? 'input keyevent 123; i=0; while [ $i -lt 24 ]; do input keyevent 67; i=$((i+1)); done; '
      : '';
    const sendSuffix = autoSend ? ' && input keyevent 66' : '';

    // Check if ADBKeyboard IME is active / broadcast succeeds (result=0 with receiver handled)
    const adbKbCmd =
      `${clearPrefix}if ime list -s 2>/dev/null | grep -qi adbkeyboard; then ` +
      `am broadcast -a ADB_INPUT_B64 --es msg ${b64Quoted} >/dev/null 2>&1${sendSuffix} && echo '__ADB_KB_OK__'; ` +
      `else echo '__NO_ADB_KB__'; fi`;
    const kbRes = await RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: adbKbCmd,
      mode: 'shell',
      keyDir: keyDir,
      timeoutSeconds: timeoutSeconds
    });

    if (kbRes.ok && kbRes.output.includes('__ADB_KB_OK__')) {
      methodUsed = 'ADBKeyboard (ADB_INPUT_B64)';
      return RemoteAdbTool.ok(
        toolCallId,
        `${tag}\nTyped ${content.length} UTF-8 char(s) via ${methodUsed}${autoSend ? ' + Enter' : ''}.`
      );
    }

    // Clipboard fallback (works on Android 10+ with `cmd clipboard` / service call or compatible ROMs)
    const quotedContent = `'${RemoteBashTool.escapeSingleQuotes(content)}'`;
    const clipCmd =
      `if cmd clipboard set ${quotedContent} >/dev/null 2>&1; then ` +
      `input keyevent 279${sendSuffix} && echo '__CLIP_OK__'; ` +
      `else echo '__CLIP_UNSUPPORTED__'; fi`;
    const clipRes = await RemoteAdbTool.runExec({
      host: host,
      port: port,
      command: clipCmd,
      mode: 'shell',
      keyDir: keyDir,
      timeoutSeconds: timeoutSeconds
    });
    if (clipRes.ok && clipRes.output.includes('__CLIP_OK__')) {
      methodUsed = 'clipboard paste';
      return RemoteAdbTool.ok(
        toolCallId,
        `${tag}\nTyped ${content.length} UTF-8 char(s) via ${methodUsed}${autoSend ? ' + Enter' : ''}.`
      );
    }

    return RemoteAdbTool.fail(
      toolCallId,
      'Classic Android `input text` only supports ASCII, and neither ADBKeyboard IME nor `cmd clipboard` is available on this device. Install and enable ADBKeyboard on the Android phone for Chinese/UTF-8 input.'
    );
  }

  private static async handleKey(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const rawKey = typeof args['key'] === 'string' ? (args['key'] as string).trim() : '';
    if (rawKey.length === 0) {
      return RemoteAdbTool.fail(toolCallId, 'Parameter "key" is required when action="key".');
    }
    const lower = rawKey.toLowerCase();
    let resolvedKey = KEYCODE_ALIASES[lower] ?? '';
    if (resolvedKey.length === 0) {
      if (/^\d{1,4}$/.test(rawKey)) {
        resolvedKey = rawKey;
      } else if (/^KEYCODE_[A-Z0-9_]+$/i.test(rawKey)) {
        resolvedKey = rawKey.toUpperCase();
      } else {
        return RemoteAdbTool.fail(
          toolCallId,
          `Unsupported key "${rawKey}". Use an alias (back/home/recents/enter/delete/power/wakeup/volume_up/volume_down/tab/menu) or numeric Android KEYCODE.`
        );
      }
    }

    const res = await RemoteAdbTool.runExec({
      host: dev.host.trim(),
      port: RemoteAdbTool.getEffectivePort(dev),
      command: `input keyevent ${resolvedKey}`,
      mode: 'shell',
      keyDir: RemoteAdbTool.getKeyDir(),
      timeoutSeconds: timeoutSeconds
    });
    if (!res.ok) {
      return RemoteAdbTool.fail(toolCallId, `ADB keyevent ${resolvedKey} failed: ${res.error || res.reason}`);
    }
    return RemoteAdbTool.ok(
      toolCallId,
      `${RemoteAdbTool.formatDeviceTag(dev)}\nSent keyevent ${resolvedKey} (${rawKey}).`
    );
  }

  private static async handleLaunchApp(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const pkg = typeof args['package_name'] === 'string' ? (args['package_name'] as string).trim() : '';
    const activity = typeof args['activity_name'] === 'string' ? (args['activity_name'] as string).trim() : '';
    if (pkg.length === 0 || !/^[A-Za-z0-9._-]+$/.test(pkg)) {
      return RemoteAdbTool.fail(toolCallId, `Invalid or missing "package_name": "${pkg}".`);
    }
    if (activity.length > 0 && !/^[A-Za-z0-9._$/-]+$/.test(activity)) {
      return RemoteAdbTool.fail(toolCallId, `Invalid "activity_name": "${activity}".`);
    }

    const cmd = activity.length > 0
      ? `am start -n '${pkg}/${activity}'`
      : `monkey -p '${pkg}' -c android.intent.category.LAUNCHER 1`;

    const res = await RemoteAdbTool.runExec({
      host: dev.host.trim(),
      port: RemoteAdbTool.getEffectivePort(dev),
      command: cmd,
      mode: 'shell',
      keyDir: RemoteAdbTool.getKeyDir(),
      timeoutSeconds: timeoutSeconds
    });
    if (!res.ok) {
      return RemoteAdbTool.fail(toolCallId, `ADB launch_app failed: ${res.error || res.reason}`);
    }
    const outTrim = (res.output ?? '').trim();
    return RemoteAdbTool.ok(
      toolCallId,
      `${RemoteAdbTool.formatDeviceTag(dev)}\nLaunched ${activity.length > 0 ? `${pkg}/${activity}` : pkg}.${outTrim.length > 0 ? `\n${outTrim}` : ''}`
    );
  }

  private static async handlePull(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const remotePath = typeof args['remote_path'] === 'string' ? (args['remote_path'] as string).trim() : '';
    if (remotePath.length === 0 || !remotePath.startsWith('/')) {
      return RemoteAdbTool.fail(toolCallId, 'Parameter "remote_path" must be an absolute path on Android (starting with "/").');
    }
    const lastSlash = remotePath.lastIndexOf('/');
    const baseName = lastSlash >= 0 && lastSlash + 1 < remotePath.length
      ? remotePath.substring(lastSlash + 1)
      : `adb_pull_${Date.now()}`;
    const rawLocal = typeof args['local_path'] === 'string' ? (args['local_path'] as string) : '';
    const pathCheck = RemoteAdbTool.resolveWorkspaceFilePath(rawLocal, `.tmp/${baseName}`);
    if (!pathCheck.ok) {
      return RemoteAdbTool.fail(toolCallId, pathCheck.error);
    }

    const res = await RemoteAdbTool.runSync({
      host: dev.host.trim(),
      port: RemoteAdbTool.getEffectivePort(dev),
      direction: 'pull',
      remotePath: remotePath,
      localPath: pathCheck.absPath,
      keyDir: RemoteAdbTool.getKeyDir(),
      timeoutSeconds: timeoutSeconds
    });
    if (!res.ok) {
      return RemoteAdbTool.fail(toolCallId, `ADB pull failed: ${res.error || res.reason}`);
    }
    return RemoteAdbTool.ok(
      toolCallId,
      `${RemoteAdbTool.formatDeviceTag(dev)}\nPulled ${remotePath} -> ${pathCheck.absPath} (${res.bytesTransferred} bytes).\nPath: ${pathCheck.absPath}`
    );
  }

  private static async handlePush(
    toolCallId: string,
    dev: AdbDeviceConfig,
    args: Record<string, Object>,
    timeoutSeconds: number
  ): Promise<ToolResult> {
    const rawLocal = typeof args['local_path'] === 'string' ? (args['local_path'] as string).trim() : '';
    const remotePath = typeof args['remote_path'] === 'string' ? (args['remote_path'] as string).trim() : '';
    if (rawLocal.length === 0) {
      return RemoteAdbTool.fail(toolCallId, 'Parameter "local_path" is required when action="push".');
    }
    if (remotePath.length === 0 || !remotePath.startsWith('/')) {
      return RemoteAdbTool.fail(toolCallId, 'Parameter "remote_path" must be an absolute path on Android (starting with "/").');
    }
    const pathCheck = RemoteAdbTool.resolveWorkspaceFilePath(rawLocal, rawLocal);
    if (!pathCheck.ok) {
      return RemoteAdbTool.fail(toolCallId, pathCheck.error);
    }

    const res = await RemoteAdbTool.runSync({
      host: dev.host.trim(),
      port: RemoteAdbTool.getEffectivePort(dev),
      direction: 'push',
      remotePath: remotePath,
      localPath: pathCheck.absPath,
      mode: 0o644,
      keyDir: RemoteAdbTool.getKeyDir(),
      timeoutSeconds: timeoutSeconds
    });
    if (!res.ok) {
      return RemoteAdbTool.fail(toolCallId, `ADB push failed: ${res.error || res.reason}`);
    }
    return RemoteAdbTool.ok(
      toolCallId,
      `${RemoteAdbTool.formatDeviceTag(dev)}\nPushed ${pathCheck.absPath} -> ${remotePath} (${res.bytesTransferred} bytes).`
    );
  }

  static async execute(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    await RemoteAdbTool.ensureConfigLoaded();

    const rawAction = typeof args['action'] === 'string' ? (args['action'] as string).trim().toLowerCase() : '';
    const selector = typeof args['device'] === 'string' ? (args['device'] as string).trim() : '';
    const store = AgentConfigStore.getInstance();

    if (rawAction.length === 0) {
      return RemoteAdbTool.fail(
        toolCallId,
        'Parameter "action" is required. Supported: "list", "test", "exec", "screenshot", "ui_tree", "tap", "swipe", "input_text", "key", "launch_app", "pull", "push".'
      );
    }

    if (rawAction === 'list') {
      return RemoteAdbTool.ok(
        toolCallId,
        RemoteAdbTool.formatDeviceList(store.getAdbDevices(), store.getDefaultAdbDeviceId())
      );
    }

    if (rawAction === 'test') {
      const testTimeout = RemoteAdbTool.clampTimeoutSeconds(args['timeout_seconds'] as number | undefined, 20);
      return await RemoteAdbTool.handleTestAction(toolCallId, selector, testTimeout);
    }

    const resolved = store.resolveAdbDevice(selector, false);
    if (resolved.device === null) {
      return RemoteAdbTool.fail(toolCallId, resolved.error);
    }
    const dev = resolved.device;
    const defaultTimeout = (rawAction === 'pull' || rawAction === 'push') ? 60 : 30;
    const timeoutSeconds = RemoteAdbTool.clampTimeoutSeconds(args['timeout_seconds'] as number | undefined, defaultTimeout);

    if (rawAction === 'exec') {
      const cmd = typeof args['command'] === 'string' ? (args['command'] as string) : '';
      if (cmd.trim().length === 0) {
        return RemoteAdbTool.fail(toolCallId, 'Parameter "command" cannot be empty when action="exec".');
      }
      const res = await RemoteAdbTool.runExec({
        host: dev.host.trim(),
        port: RemoteAdbTool.getEffectivePort(dev),
        command: cmd,
        mode: 'shell',
        keyDir: RemoteAdbTool.getKeyDir(),
        timeoutSeconds: timeoutSeconds
      });
      const header = `${RemoteAdbTool.formatDeviceTag(dev)} | Exit: ${res.exitCode}`;
      const body = res.output.length > 0 ? `${header}\n${res.output}` : header;
      if (!res.ok) {
        return RemoteAdbTool.fail(toolCallId, res.error || `ADB exec failed (${res.reason})`, body);
      }
      return RemoteAdbTool.ok(toolCallId, body);
    }

    if (rawAction === 'pull') {
      return await RemoteAdbTool.handlePull(toolCallId, dev, args, timeoutSeconds);
    }
    if (rawAction === 'push') {
      return await RemoteAdbTool.handlePush(toolCallId, dev, args, timeoutSeconds);
    }

    // Serialize UI/screen-touching operations per device ID
    if (rawAction === 'screenshot') {
      const rawOut = typeof args['output_path'] === 'string' ? (args['output_path'] as string) : '';
      return await RemoteAdbTool.withDeviceLock(dev.id, (): Promise<ToolResult> =>
        RemoteAdbTool.handleScreenshot(toolCallId, dev, rawOut, timeoutSeconds)
      );
    }
    if (rawAction === 'ui_tree') {
      return await RemoteAdbTool.withDeviceLock(dev.id, (): Promise<ToolResult> =>
        RemoteAdbTool.handleUiTree(toolCallId, dev, args, timeoutSeconds)
      );
    }
    if (rawAction === 'tap') {
      return await RemoteAdbTool.withDeviceLock(dev.id, (): Promise<ToolResult> =>
        RemoteAdbTool.handleTap(toolCallId, dev, args, timeoutSeconds)
      );
    }
    if (rawAction === 'swipe') {
      return await RemoteAdbTool.withDeviceLock(dev.id, (): Promise<ToolResult> =>
        RemoteAdbTool.handleSwipe(toolCallId, dev, args, timeoutSeconds)
      );
    }
    if (rawAction === 'input_text') {
      return await RemoteAdbTool.withDeviceLock(dev.id, (): Promise<ToolResult> =>
        RemoteAdbTool.handleInputText(toolCallId, dev, args, timeoutSeconds)
      );
    }
    if (rawAction === 'key') {
      return await RemoteAdbTool.withDeviceLock(dev.id, (): Promise<ToolResult> =>
        RemoteAdbTool.handleKey(toolCallId, dev, args, timeoutSeconds)
      );
    }
    if (rawAction === 'launch_app') {
      return await RemoteAdbTool.withDeviceLock(dev.id, (): Promise<ToolResult> =>
        RemoteAdbTool.handleLaunchApp(toolCallId, dev, args, timeoutSeconds)
      );
    }

    return RemoteAdbTool.fail(
      toolCallId,
      `Unsupported remote_adb action "${rawAction}". Supported: "list", "test", "exec", "screenshot", "ui_tree", "tap", "swipe", "input_text", "key", "launch_app", "pull", "push".`
    );
  }
}

// Register native ADB connection tester with RemoteSshPage UI on module load
registerAdbConnectionTester(
  (device: AdbDeviceConfig, timeoutSeconds?: number): Promise<AdbConnectionTestResult> =>
    RemoteAdbTool.testConnectionForUi(device, timeoutSeconds)
);
