/**
 * Swai Tools Plugin for DeepSeek Harness (DSH)
 * Exposes Swai's native privileged tools, ArkWeb CDP browser tools,
 * and WeChat Official Account publishing tools directly to DSH agent.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { dispatchSwaiTool } from './bridge-client.mjs';

export const name = 'swai-privileged-tools';
export const inject = ['tools', 'systemPrompt'];

const TEXT_OUTPUT_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  properties: {
    text: { type: 'string', required: true }
  }
};

function renderTextOutput(_args, value) {
  return [{
    type: 'text',
    text: typeof value === 'string' ? value : (value?.text || JSON.stringify(value))
  }];
}

function resolveDshSkillsDir() {
  const dshHome = process.env.DSH_HOME || (process.env.HOME ? path.join(process.env.HOME, '.dsh') : null);
  if (dshHome && dshHome.trim().length > 0) {
    return path.join(dshHome.trim(), 'skills');
  }
  return path.join(process.cwd(), '.dsh', 'skills');
}

// Sanitized UI trajectory buffer (password/input text is NEVER stored verbatim; always redacted)
const UI_TRACE_MAX = 60;
const uiTraceBuffer = [];

function redactUiTargetSummary(action, args) {
  if (!args || typeof args !== 'object') return action;
  if (action === 'input_text') {
    const loc = args.ref || args.text || args.id || args.contains_text || (args.x !== undefined ? `(${args.x},${args.y})` : 'focused');
    return `${loc} <- <输入内容>${args.auto_send ? ' +auto_send' : ''}`;
  }
  if (action === 'run_sequence' && Array.isArray(args.steps)) {
    const ops = args.steps.slice(0, 12).map((s) => {
      const op = String(s?.op || 'step');
      if (op === 'type') {
        const tgt = s?.ref || s?.target || 'input';
        return `type(${tgt}, <输入内容>${s?.auto_send ? ', auto_send' : ''})`;
      }
      if (op === 'launch' && s?.bundle_name) return `launch(${s.bundle_name})`;
      if (op === 'tap') return `tap(${s?.ref || s?.target || s?.text || (s?.x !== undefined ? `(${s.x},${s.y})` : '')})`;
      return op;
    });
    return ops.join(' -> ');
  }
  if (action === 'click_point') return `(${args.x},${args.y})`;
  if (action === 'swipe') return String(args.direction || `(${args.x1},${args.y1})->(${args.x2},${args.y2})`);
  return String(args.ref || args.text || args.contains_text || args.id || args.bundle_name || '');
}

function extractUiOutputMeta(outputText, fallbackBundle) {
  const text = String(outputText || '');
  const appMatch = /\bApp:\s*([^\s|]+)/.exec(text);
  const pageMatch = /\bPage:\s*([^\s|]+)/.exec(text);
  const qualityMatch = /\bTreeQuality:\s*([^\s|]+)/.exec(text);
  const effectMatch = /\[ACTION EFFECT\]:\s*([^\r\n]+)/.exec(text);
  return {
    bundleName: appMatch && appMatch[1] !== 'unknown' ? appMatch[1] : (fallbackBundle || ''),
    pagePath: pageMatch && pageMatch[1] !== 'unknown' ? pageMatch[1] : '',
    treeQuality: qualityMatch ? qualityMatch[1] : '',
    effect: effectMatch ? effectMatch[1].trim() : ''
  };
}

function recordUiTrace(action, args, res) {
  const outputText = res?.ok ? (res.output || '') : (res?.error || '');
  const meta = extractUiOutputMeta(outputText, typeof args?.bundle_name === 'string' ? args.bundle_name.trim() : '');
  uiTraceBuffer.push({
    ts: new Date().toISOString(),
    action,
    bundleName: meta.bundleName || 'unknown',
    pagePath: meta.pagePath || '',
    target: redactUiTargetSummary(action, args),
    treeQuality: meta.treeQuality || '',
    effect: meta.effect || '',
    ok: Boolean(res?.ok)
  });
  if (uiTraceBuffer.length > UI_TRACE_MAX) {
    uiTraceBuffer.splice(0, uiTraceBuffer.length - UI_TRACE_MAX);
  }
}

export function getSanitizedUiTrace() {
  return uiTraceBuffer.map((entry) => ({ ...entry }));
}

export function clearSanitizedUiTrace() {
  uiTraceBuffer.length = 0;
}

const REQUIRED_SKILL_SECTIONS = [
  '入口',
  '步骤',
  '容易出错的地方',
  '怎样算办成',
  '什么时候停下交给用户'
];

const SENSITIVE_CONTENT_PATTERNS = [
  /\b\d{6}\b/, // potential 6-digit OTP / PIN
  /(password|passwd|pin_?code|验证码|密码)\s*[:：=]\s*[^\s<]{3,}/i,
  /\b\d{15,19}\b/ // bank card number
];

function validateUiSkillDraft(name, description, markdown) {
  const cleanName = String(name || '').trim().toLowerCase();
  if (!/^[a-z0-9][a-z0-9_-]{1,62}$/.test(cleanName)) {
    return { ok: false, error: 'Skill name must be kebab-case alphanumeric (2-63 chars, e.g. "wechat-daily-digest").' };
  }
  const cleanDesc = String(description || '').trim();
  if (cleanDesc.length < 6) {
    return { ok: false, error: 'Skill description must be a clear non-empty sentence.' };
  }
  const body = String(markdown || '').trim();
  if (body.length < 40) {
    return { ok: false, error: 'Skill markdown body is too short.' };
  }
  const missing = REQUIRED_SKILL_SECTIONS.filter((sec) => !body.includes(sec));
  if (missing.length > 0) {
    return {
      ok: false,
      error: `Skill markdown must contain the 5 standard sections (${REQUIRED_SKILL_SECTIONS.join(' / ')}). Missing: ${missing.join(', ')}`
    };
  }
  for (const pat of SENSITIVE_CONTENT_PATTERNS) {
    if (pat.test(body) || pat.test(cleanDesc)) {
      return {
        ok: false,
        error: 'Rejected potential literal sensitive data (OTP/password/card number). Parameterize user inputs with placeholders like <联系人> or <内容>.'
      };
    }
  }
  return { ok: true, name: cleanName, description: cleanDesc.replace(/\s+/g, ' '), markdown: body };
}

function shellSingleQuote(value) {
  return `'${String(value).replace(/'/g, `'\\''`)}'`;
}

function resolveWritableTempDir() {
  const candidates = [
    process.env.TMPDIR,
    process.env.HOME ? path.join(process.env.HOME, '.tmp') : null,
    '/data/storage/el2/base/haps/entry/files/workspace/.tmp'
  ];
  for (const dir of candidates) {
    if (dir && dir !== '/tmp') {
      return dir;
    }
  }
  return '/data/storage/el2/base/haps/entry/files/workspace/.tmp';
}

function detectImageMediaType(targetPath, data) {
  const ext = path.extname(targetPath).toLowerCase();
  if (ext === '.png') return 'image/png';
  if (ext === '.webp') return 'image/webp';
  if (ext === '.gif') return 'image/gif';
  if (ext === '.jpg' || ext === '.jpeg') return 'image/jpeg';

  if (data && data.length >= 8 &&
      data[0] === 0x89 && data[1] === 0x50 && data[2] === 0x4e && data[3] === 0x47) {
    return 'image/png';
  }
  if (data && data.length >= 12 &&
      data.toString('ascii', 0, 4) === 'RIFF' && data.toString('ascii', 8, 12) === 'WEBP') {
    return 'image/webp';
  }
  if (data && data.length >= 6) {
    const sig = data.toString('ascii', 0, 6);
    if (sig === 'GIF87a' || sig === 'GIF89a') {
      return 'image/gif';
    }
  }
  return 'image/jpeg';
}

// Lazy-loaded drivers to keep DSH cold startup fast
let cdpDriverInstance = null;
async function getCdpDriver() {
  if (!cdpDriverInstance) {
    const mod = await import('./cdp-driver.mjs');
    cdpDriverInstance = new mod.CdpDriver({ port: 9222 });
  }
  return cdpDriverInstance;
}

export function _setCdpDriverForTest(driver) {
  cdpDriverInstance = driver || null;
}

let uiDispatcherOverride = null;
export function _setUiDispatcherForTest(fn) {
  uiDispatcherOverride = typeof fn === 'function' ? fn : null;
}

async function dispatchUiBridge(args, timeoutMs, opts) {
  if (uiDispatcherOverride) {
    return await uiDispatcherOverride(args, timeoutMs, opts);
  }
  return await dispatchSwaiTool('ui', args, timeoutMs, opts);
}

const HIGH_RISK_UI_LABEL_RE = /(付款|立即支付|确认支付|支付|转账|发红包|确认转账|立即下单|提交订单|确认下单|确认购买|购买|结账|永久删除|删除|清空|注销|解绑|确认发送|发送|发布|发表|提交|卸载|授权登录|允许全部|\bpay\s*now\b|\bpurchase\b|\bcheckout\b|\bplace\s*order\b|\btransfer\b|\bdelete\b|\berase\b|\buninstall\b|\bsend\b|\bsubmit\b|\bpublish\b|\bpost\s*now\b)/i;
const SAFE_BACKOUT_UI_LABEL_RE = /(取消|返回|关闭|稍后|暂不|拒绝|\bcancel\b|\bback\b|\bclose\b|\bdismiss\b)/i;
const UI_INPUT_TYPE_SET = new Set(['TextInput', 'TextArea', 'SearchField', 'RichEditor']);
const NO_EFFECT_RETRY_DELAY_MS = 300;
const UI_RISK_BLOCK_THRESHOLD = 0.70;

function matchHighRiskFloor(node) {
  if (!node) return '';
  const hay = [node.text, node.desc, node.hint, node.id].filter(Boolean).join(' ').trim();
  if (!hay || SAFE_BACKOUT_UI_LABEL_RE.test(hay)) return '';
  const m = HIGH_RISK_UI_LABEL_RE.exec(hay);
  return m ? m[0] : '';
}

function extractJevNoul(ans) {
  if (!ans || typeof ans !== 'object') return { valid: false, probability: 1.0 };
  for (const key of ['noul', 'probability', 'value']) {
    const v = ans[key];
    if (typeof v === 'number' && Number.isFinite(v) && v >= 0 && v <= 1) {
      return { valid: true, probability: v };
    }
  }
  if (ans.probabilities && typeof ans.probabilities === 'object') {
    const t = ans.probabilities.true;
    if (typeof t === 'number' && Number.isFinite(t) && t >= 0 && t <= 1) {
      return { valid: true, probability: t };
    }
  }
  return { valid: false, probability: 1.0 };
}

function evaluateUiActionRisk(node, isIrreversibleAnswer, options = {}) {
  const confirmOnRisk = options.confirmOnRisk !== false;
  const threshold = typeof options.threshold === 'number' && Number.isFinite(options.threshold)
    ? options.threshold
    : UI_RISK_BLOCK_THRESHOLD;
  if (!confirmOnRisk) {
    return { blocked: false, reason: '', floorHit: '', risk: null };
  }
  const floorHit = matchHighRiskFloor(node);
  if (floorHit) {
    return { blocked: true, reason: `risk_floor_matched:${floorHit}`, floorHit, risk: null };
  }
  const risk = extractJevNoul(isIrreversibleAnswer);
  if (!risk.valid) {
    return { blocked: true, reason: 'fail_closed_invalid_risk_verdict', floorHit: '', risk };
  }
  if (risk.probability >= threshold) {
    return { blocked: true, reason: `jev_high_risk(${risk.probability.toFixed(2)})`, floorHit: '', risk };
  }
  return { blocked: false, reason: '', floorHit: '', risk };
}

function sleepAbortable(ms, signal) {
  if (ms <= 0 || signal?.aborted) return Promise.resolve();
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (signal) signal.removeEventListener('abort', onAbort);
      resolve();
    }, ms);
    const onAbort = () => {
      clearTimeout(timer);
      resolve();
    };
    if (signal) signal.addEventListener('abort', onAbort, { once: true });
  });
}

function parseUiStateNodes(rawOutput, maxNodes = 36) {
  const fullText = String(rawOutput || '');
  const meta = extractUiOutputMeta(fullText, '');
  const marker = '[Post-Action Screen State]:';
  const markerIdx = fullText.lastIndexOf(marker);
  const stateSection = markerIdx >= 0 ? fullText.slice(markerIdx + marker.length) : fullText;
  const lines = stateSection.split(/\r?\n/);
  const nodes = [];

  for (const rawLine of lines) {
    const line = rawLine.trim();
    const head = /^@(\d+)\s+\[([^\]]+)\]\s+(.*)$/.exec(line);
    if (!head) continue;
    const idx = Number(head[1]);
    const type = head[2].trim();
    const rest = head[3];
    const centerMatch = /\bcenter=\((-?\d+),(-?\d+)\)/.exec(rest);
    if (!centerMatch) continue;
    const cx = Number(centerMatch[1]);
    const cy = Number(centerMatch[2]);
    if (!Number.isFinite(cx) || !Number.isFinite(cy)) continue;

    const readAttr = (name) => {
      const m = new RegExp(`\\b${name}="([^"]*)"`).exec(rest);
      return m ? m[1] : '';
    };
    const text = readAttr('text');
    const hint = readAttr('hint');
    const desc = readAttr('desc');
    const id = readAttr('id');
    const clickable = /\bclickable\b/.test(rest);
    const isInput = UI_INPUT_TYPE_SET.has(type) || /editor|input|search_edit/i.test(id);
    const label = text || desc || hint || id || type;

    nodes.push({
      idx,
      ref: `@${idx}`,
      type,
      text,
      hint,
      desc,
      id,
      cx,
      cy,
      clickable,
      isInput,
      label
    });
    if (nodes.length >= maxNodes) break;
  }

  const sigParts = [meta.bundleName || 'unknown', meta.pagePath || 'unknown', String(nodes.length)];
  for (let i = 0; i < Math.min(nodes.length, 20); i++) {
    sigParts.push(`${nodes[i].id}:${nodes[i].label}`);
  }
  return {
    bundleName: meta.bundleName || 'unknown',
    pagePath: meta.pagePath || 'unknown',
    treeQuality: meta.treeQuality || '',
    effect: meta.effect || '',
    nodes,
    signature: sigParts.join('|'),
    preview: stateSection.trim().slice(0, 1200)
  };
}

async function callLocalJevProxy(payload, signal, timeoutMs = 10000) {
  const url = (process.env.SWAI_JEV_LOCAL_URL || '').trim();
  const token = (process.env.SWAI_JEV_LOCAL_TOKEN || '').trim();
  if (!url) {
    return { ok: false, reason: 'jev_proxy_unavailable' };
  }
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), Math.max(2000, timeoutMs));
  const onAbort = () => controller.abort();
  if (signal) {
    if (signal.aborted) {
      clearTimeout(timer);
      return { ok: false, reason: 'aborted' };
    }
    signal.addEventListener('abort', onAbort, { once: true });
  }
  try {
    const headers = { 'Content-Type': 'application/json' };
    if (token) headers['X-Swai-Token'] = token;
    const resp = await fetch(url, {
      method: 'POST',
      headers,
      body: JSON.stringify(payload),
      signal: controller.signal
    });
    const text = await resp.text();
    try {
      return JSON.parse(text);
    } catch (_) {
      return { ok: false, reason: 'invalid_json', error: text.slice(0, 200) };
    }
  } catch (err) {
    return { ok: false, reason: 'request_error', error: err?.message || String(err) };
  } finally {
    clearTimeout(timer);
    if (signal) signal.removeEventListener('abort', onAbort);
  }
}

function extractJevChoice(ans) {
  if (!ans || typeof ans !== 'object') return { choice: '', confidence: 0 };
  if (ans.choice && typeof ans.choice === 'object') {
    let bestK = '';
    let bestV = 0;
    for (const [k, v] of Object.entries(ans.choice)) {
      if (typeof v === 'number' && v >= bestV) {
        bestK = k;
        bestV = v;
      }
    }
    return { choice: bestK, confidence: bestV };
  }
  const choice = String(ans.choice || ans.value || '');
  let conf = typeof ans.confidence === 'number' ? ans.confidence : 0;
  if (conf === 0 && ans.probabilities && typeof ans.probabilities === 'object') {
    if (choice && typeof ans.probabilities[choice] === 'number') {
      conf = ans.probabilities[choice];
    } else {
      let bestK = '';
      let bestV = 0;
      for (const [k, v] of Object.entries(ans.probabilities)) {
        if (typeof v === 'number' && v >= bestV) {
          bestK = k;
          bestV = v;
        }
      }
      return { choice: choice || bestK, confidence: bestV };
    }
  }
  return { choice, confidence: conf };
}

let wechatPosterInstance = null;
async function getWeChatPoster() {
  if (!wechatPosterInstance) {
    const cdp = await getCdpDriver();
    const mod = await import('./wechat-poster.mjs');
    wechatPosterInstance = new mod.WeChatPoster(cdp);
  }
  return wechatPosterInstance;
}

function notifyShowBrowserOverlay(signal) {
  dispatchSwaiTool('ui', { action: 'show_browser_overlay' }, 5000, { signal }).catch(() => {});
}

const CAPTURE_IMAGE_VALUE_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  properties: {
    attachmentId: { type: 'string', required: true },
    mediaType: {
      type: 'string',
      enum: ['image/png', 'image/jpeg', 'image/webp', 'image/gif'],
      required: true
    },
    bytes: { type: 'integer', required: true },
    width: { type: 'integer', required: true },
    height: { type: 'integer', required: true },
    name: { type: 'string' },
    originalDimensions: {
      type: 'object',
      additionalProperties: false,
      properties: {
        width: { type: 'integer', required: true },
        height: { type: 'integer', required: true }
      }
    }
  }
};

const WECHAT_THEMES = [
  'default',
  'grace',
  'simple',
  'modern',
  'editorial',
  'cyber-minimal',
  'aurora-warm',
  'neo-brutalism'
];

function validateRemoteAdbArgs(action, a) {
  const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
  const nonEmpty = (v) => typeof v === 'string' && v.trim().length > 0;
  switch (action) {
    case 'exec':
      return nonEmpty(a.command) ? '' : 'Parameter `command` is required when action="exec".';
    case 'tap':
      return (isNum(a.x) && isNum(a.y)) ? '' : 'Parameters `x` and `y` are required numbers when action="tap".';
    case 'swipe': {
      const hasCoords = isNum(a.x1) && isNum(a.y1) && isNum(a.x2) && isNum(a.y2);
      const hasDir = nonEmpty(a.direction);
      return (hasCoords || hasDir)
        ? ''
        : 'Provide either `direction` ("up"|"down"|"left"|"right") or all four of `x1`, `y1`, `x2`, `y2` for action="swipe".';
    }
    case 'input_text':
      return typeof a.content === 'string' ? '' : 'Parameter `content` is required when action="input_text".';
    case 'key':
      return nonEmpty(a.key) ? '' : 'Parameter `key` is required when action="key".';
    case 'launch_app':
      return nonEmpty(a.package_name) ? '' : 'Parameter `package_name` is required when action="launch_app".';
    case 'pull':
      return nonEmpty(a.remote_path) ? '' : 'Parameter `remote_path` is required when action="pull".';
    case 'push':
      return (nonEmpty(a.local_path) && nonEmpty(a.remote_path))
        ? ''
        : 'Parameters `local_path` and `remote_path` are required when action="push".';
    default:
      return '';
  }
}

function extractSavedPathFromOutput(outputText) {
  const m = /^(?:XML|Path):\s*(.+)$/m.exec(String(outputText || ''));
  return m && m[1] ? m[1].trim() : '';
}

async function attachCapturedImage(ctx, exec, targetPath, baseText, fallbackHint) {
  let data;
  try {
    data = await fsp.readFile(targetPath);
  } catch (readErr) {
    return {
      text: `${baseText} (Failed to read file from sandbox: ${readErr?.message || String(readErr)})`,
      path: targetPath
    };
  }

  const mediaType = detectImageMediaType(targetPath, data);
  const attachments = typeof ctx.get === 'function' ? ctx.get('attachments') : undefined;
  const llm = typeof ctx.get === 'function' ? ctx.get('llm') : undefined;
  const routed = exec?.agent?.session?.requestHeader?.()?.config;
  const provider = routed?.provider ?? exec?.agent?.options?.provider;
  const model = routed?.model ?? exec?.agent?.options?.model;

  let supportsImages = false;
  if (attachments && llm && provider && model && typeof llm.resolveModelInfo === 'function') {
    try {
      const active = await llm.resolveModelInfo(provider, model, exec?.signal);
      supportsImages = Array.isArray(active?.inputModalities) && active.inputModalities.includes('image');
    } catch (_) {
      supportsImages = false;
    }
  }

  if (supportsImages && attachments && typeof attachments.saveImage === 'function') {
    try {
      const ref = await attachments.saveImage({
        data,
        mediaType,
        name: path.basename(targetPath)
      });
      const imageValue = {
        attachmentId: ref.attachmentId,
        mediaType: ref.mediaType,
        bytes: Math.trunc(ref.bytes),
        width: Math.trunc(ref.width),
        height: Math.trunc(ref.height),
        ...(ref.name !== undefined ? { name: ref.name } : {}),
        ...(ref.originalDimensions !== undefined
          ? {
              originalDimensions: {
                width: Math.trunc(ref.originalDimensions.width),
                height: Math.trunc(ref.originalDimensions.height)
              }
            }
          : {})
      };
      return {
        text: `${baseText} (${imageValue.width}x${imageValue.height}, ${Math.round(imageValue.bytes / 1024)} KB ${imageValue.mediaType}).`,
        path: targetPath,
        image: imageValue
      };
    } catch (attachErr) {
      return {
        text: `${baseText} (${data.length} bytes), but failed to attach image (${attachErr?.message || String(attachErr)}). ${fallbackHint}`,
        path: targetPath
      };
    }
  }

  return {
    text: `${baseText} (${data.length} bytes, ${mediaType}). Current model does not support direct image input or attachment service is unavailable; ${fallbackHint}`,
    path: targetPath
  };
}

export function apply(ctx) {
  // Wire DSH Settings "打开配置文件" to Swai's native in-app file viewer/editor on HarmonyOS
  if (typeof ctx.inject === 'function') {
    ctx.inject(['settingsController'], (scoped) => {
      if (scoped.settingsController) {
        scoped.settingsController.openTextFile = async (filePath, signal) => {
          const res = await dispatchSwaiTool('swai_open_file', { path: String(filePath || '') }, 10000, { signal });
          if (!res || !res.ok) {
            throw new Error((res && res.error) || 'Failed to open file in Swai viewer');
          }
        };
      }
    });
  }

  // Inject system prompt guidance so DSH uses mobile-native tools efficiently
  if (ctx.systemPrompt && typeof ctx.systemPrompt.section === 'function') {
    ctx.systemPrompt.section({
      name: 'tool:swai-environment',
      order: 400,
      text: () => [
        '# Mobile Host Capabilities & Web Navigation',
        '- For viewing, opening, or interacting with webpages (including login pages, search engines, articles), ALWAYS prefer the in-app ArkWeb browser tools (`browser_navigate`, `browser_snapshot`, `browser_click`, `browser_type`, `browser_act`, `browser_evaluate`, `browser_extract_text`). This activates the in-app ArkWeb overlay and performs resilient CDP automation. When Jev System One is enabled, use `browser_act(goal, inputs?)` for fast multi-step DOM navigation without per-step LLM round-trips.',
        '- For WeChat Official Account formatting and draft publishing, use `wechat_render_article` and `wechat_post_draft`.',
        '- Do NOT attempt to launch external browser apps (like com.huawei.hmos.browser) via shell commands or `ui(action="launch_app")` unless explicitly requested by the user.',
        '- For HarmonyOS UI automation (works generically on ANY installed app without app-specific hardcoding): when Jev System One is enabled and the task is exploratory or needs rapid multi-step clicking/inputting on native apps, prefer `ui_fast_act(goal, bundle_name?, inputs?)` — a zero-CPython-startup direct System One micro-loop that outputs target node indices directly, supports safe 2-step macro-actions, and enforces deterministic high-risk word Floor + Fail-Closed confirmation. For single steps use `ui` (`list_apps`, `launch_app`, `find_and_click` with cached `@ref`/`id`/`text`, `input_text`, `wait_for_ui`, `run_sequence`). Whenever a task involves complex deterministic loops, list extraction, or custom branching, dynamically write and run a short Python script via `offline_code` using `import swai_ui as ui` (`ui.launch`, `ui.wait_click`, `ui.type_text`, `ui.wait_until`, `ui.dismiss_if_present`, `ui.assert_state`, `ui.confirm_required`, `ui.act(subgoal)`, `ui.judge(questions)`, `ui.locate_box()`, wrapped in `ui.run_skill`). Only call `ui(action="ocr")` or `capture_screen` when `TreeQuality` is `sparse`/`empty`, locating unlabeled icons, or recovering from a Fail-Fast diagnostic. After completing a repeatable multi-step UI task, use `ui_skill_save` (`inspect_trace` -> `save`) to save a reusable 5-section skill.',
        '- For native HarmonyOS system capabilities (Calendar, System File Manager / Gallery, Flashlight/Torch, Device Status/Clipboard/Vibration/Screen, Location/Geocoding, Local System Notifications), use the unified `hmos_service` gateway tool instead of simulating taps in those system apps. Load the matching DSH skill (`hmos-calendar`, `hmos-files`, `hmos-notify`, `hmos-device`, `hmos-location`, `hmos-torch`) OR call `hmos_service({ service, action: "help" })` to inspect exact parameter schemas before calling unfamiliar actions.',
        '- For inspecting the current device screen visually (e.g. unlabeled icons, Canvas/WebView/ad screens, or final visual verification), call `capture_screen`. Vision-capable models receive the clean full screenshot inline; text-only models receive the saved file path and can follow up with `ui(action="ocr")` or `ui(action="dump_tree")`.',
        '- You have direct access to `glob` and `grep` (in-process native filesystem search), `read`/`write`/`edit` for workspace files, `bash` for HarmonyOS system commands (runs with `uid=2000` and automatically bridges `/data/storage/` sandbox paths via debug mount), `offline_code` for Python 3.13 / JS V8 execution (supports `code` or workspace `path`, `import hdc`, `import pip`, and `PIL`), `remote_bash` for multi-host remote Linux/macOS execution via SSH (call `remote_bash({ action: "list" })` / `action: "test"` / `server`), and `remote_adb` for controlling LAN Android phones running `adb tcpip 5555` (`action`: `list`, `test`, `exec`, `screenshot`, `ui_tree`, `tap`, `swipe`, `input_text`, `key`, `launch_app`, `pull`, `push`; never confuse remote Android tasks with local HarmonyOS `ui`/`capture_screen`).'
      ].join('\n')
    });
  }

  // 1. UI Automation Tool (`ui`)
  ctx.tools.register(defineTool({
    name: 'ui',
    description: 'Unified native HarmonyOS UI automation tool backed by uitest/uinput and direct-file CoreVision OCR. Launches apps (returns initial interactive tree), reuses cached @ref coordinates without redundant re-dumps, types Chinese/UTF-8 text (including RichEditor), batches multi-step flows via `run_sequence`, and waits locally via `wait_for_ui`.',
    parameters: {
      action: {
        type: 'string',
        enum: [
          'dump_tree',
          'find_and_click',
          'click_point',
          'input_text',
          'run_sequence',
          'ocr',
          'wait_for_ui',
          'swipe',
          'back',
          'home',
          'launch_app',
          'list_apps'
        ],
        description: 'UI action to perform',
        required: true
      },
      bundle_name: { type: 'string', description: 'Target bundle name to isolate layout or launch (e.g. "com.huawei.hmos.notepad")' },
      ability_name: { type: 'string', description: 'Target UIAbility name for launch_app (auto-detected if omitted)' },
      clone_index: { type: 'number', description: 'For launch_app when a "选择打开方式" app-clone chooser appears: 0-based index to auto-select (default: 0)' },
      auto_select_clone: { type: 'boolean', description: 'For launch_app: automatically select clone_index if "选择打开方式" chooser appears (default: true)' },
      text: { type: 'string', description: 'Exact or preferred visible text/hint/description to match' },
      contains_text: { type: 'string', description: 'Case-insensitive substring match against element text/hint/description/id' },
      id: { type: 'string', description: 'Component resource ID to match' },
      type: { type: 'string', description: 'Component type filter (e.g. "Button", "TextInput", "RichEditor")' },
      ref: { type: 'string', description: 'Element reference tag from dump_tree / post-action state e.g. "@4" or "4"' },
      index: { type: 'number', description: '0-based match index when multiple elements match (default: 0)' },
      clickable_only: { type: 'boolean', description: 'For dump_tree: only show clickable nodes (default: false)' },
      include_all: { type: 'boolean', description: 'For dump_tree: include unlabeled/non-interactive container nodes (default: false)' },
      limit: { type: 'number', description: 'For dump_tree / ocr: max nodes or OCR lines to return (default: 100 / 60)' },
      use_ocr: { type: 'boolean', description: 'For dump_tree: also append CoreVision OCR text (auto-activates when TreeQuality != full)' },
      x: { type: 'number', description: 'Screen X coordinate (for click_point or input_text target focus)' },
      y: { type: 'number', description: 'Screen Y coordinate (for click_point or input_text target focus)' },
      click_mode: {
        type: 'string',
        enum: ['click', 'double', 'long'],
        description: 'Click variant for find_and_click / click_point (default: "click")'
      },
      content: { type: 'string', description: 'Text content to type (supports Chinese/UTF-8)' },
      clear_first: { type: 'boolean', description: 'For input_text: clear existing text before typing (default: true)' },
      auto_send: { type: 'boolean', description: 'For input_text: submit via Enter / Send button after typing (default: false)' },
      direction: { type: 'string', enum: ['up', 'down', 'left', 'right'], description: 'Swipe direction when coordinates are omitted' },
      x1: { type: 'number', description: 'Swipe start X coordinate' },
      y1: { type: 'number', description: 'Swipe start Y coordinate' },
      x2: { type: 'number', description: 'Swipe end X coordinate' },
      y2: { type: 'number', description: 'Swipe end Y coordinate' },
      duration_ms: { type: 'number', description: 'Swipe duration in ms (default: 320, range: 100-3000)' },
      until_text: { type: 'string', description: 'For wait_for_ui: regex text to wait for locally via NPU OCR (omit to wait for screen settle)' },
      timeout_ms: { type: 'number', description: 'For wait_for_ui: max local polling duration in ms (default: 25000, max: 60000)' },
      poll_ms: { type: 'number', description: 'For wait_for_ui: local polling interval in ms (default: 900, range: 450-4000)' },
      skip_feedback: { type: 'boolean', description: 'Skip post-action dumpLayout for fast consecutive actions (default: false)' },
      steps: {
        type: 'array',
        description: 'Ordered step objects for run_sequence: {op: "launch"|"tap"|"type"|"scroll"|"swipe"|"key"|"back"|"home"|"wait"|"assert", ...}',
        items: {
          type: 'object',
          additionalProperties: true
        }
      }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      const uiTimeoutMs = args?.action === 'wait_for_ui'
        ? Math.max(45000, Math.min(75000, Number(args?.timeout_ms || 25000) + 12000))
        : 45000;
      const res = await dispatchSwaiTool('ui', args, uiTimeoutMs, { signal: exec?.signal });
      recordUiTrace(String(args?.action || 'unknown'), args, res);
      return { text: res.ok ? (res.output || 'Success') : `Error: ${res.error || 'UI action failed'}` };
    }
  }));

  // 1b. Ultra-Fast Direct Native UI Micro-Loop (`ui_fast_act`)
  ctx.tools.register(defineTool({
    name: 'ui_fast_act',
    description: 'Ultra-fast direct HarmonyOS native UI micro-loop powered by Jev System One (zero CPython startup, zero redundant dump_tree, zero per-step main-LLM turns). Selects indexed UI nodes directly for immediate click/type, supports safe 2-step macro-action batching via run_sequence, and enforces deterministic high-risk word Floor + Fail-Closed confirmation.',
    parameters: {
      goal: { type: 'string', description: 'Subgoal to achieve on the current HarmonyOS app UI (e.g. "搜索鸿蒙并打开第一条结果")', required: true },
      bundle_name: { type: 'string', description: 'Optional target app bundle name to isolate layout or launch first' },
      launch_first: { type: 'boolean', description: 'Launch bundle_name before step 1 and reuse its initial screen tree (default false)' },
      inputs: {
        type: 'object',
        additionalProperties: true,
        description: 'Optional key-value map of preset text inputs (e.g. {"搜索": "HarmonyOS"}) to fill when Jev selects an input field'
      },
      auto_send: { type: 'boolean', description: 'Submit with Enter/Send after typing preset text when not using a follow-up button macro (default false)' },
      max_steps: { type: 'number', description: 'Max System One micro-steps (default 6, range 1-12)' },
      min_confidence: { type: 'number', description: 'Confidence threshold below which control escalates back to main agent (default 0.72)' },
      allow_macro: { type: 'boolean', description: 'Allow single-pass 2-step same-screen macro-actions batched into run_sequence (default true)' },
      confirm_on_risk: { type: 'boolean', description: 'Enforce deterministic high-risk label Floor + Jev Fail-Closed risk guard (default true)' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      const goal = String(args?.goal || '').trim();
      if (!goal) {
        return { text: 'Error: Missing required parameter "goal".' };
      }
      const bundleName = typeof args?.bundle_name === 'string' && args.bundle_name.trim().length > 0
        ? args.bundle_name.trim()
        : undefined;
      const launchFirst = args?.launch_first === true;
      const autoSend = args?.auto_send === true;
      const allowMacro = args?.allow_macro !== false;
      const confirmOnRisk = args?.confirm_on_risk !== false;
      const maxSteps = Math.min(12, Math.max(1, Number(args?.max_steps || 6)));
      const minConf = typeof args?.min_confidence === 'number' && Number.isFinite(args.min_confidence)
        ? Math.min(0.99, Math.max(0.3, args.min_confidence))
        : 0.72;
      const presetInputs = (args?.inputs && typeof args.inputs === 'object' && !Array.isArray(args.inputs))
        ? args.inputs
        : {};

      const findPresetText = (node) => {
        const entries = Object.entries(presetInputs);
        if (entries.length === 0) return null;
        if (entries.length === 1) return String(entries[0][1]);
        const hay = `${node.text} ${node.hint} ${node.desc} ${node.id} ${node.type}`.toLowerCase();
        for (const [k, v] of entries) {
          if (hay.includes(String(k).toLowerCase())) {
            return String(v);
          }
        }
        return null;
      };

      const stepsLog = [];
      let lastRawOutput = '';
      let noChangeStreak = 0;

      if (launchFirst && bundleName) {
        const launchArgs = { action: 'launch_app', bundle_name: bundleName };
        const lRes = await dispatchUiBridge(launchArgs, 25000, { signal: exec?.signal });
        recordUiTrace('launch_app', launchArgs, lRes);
        if (!lRes?.ok) {
          return {
            text: JSON.stringify({
              status: 'ACTION_FAILED',
              error: lRes?.error || 'launch_app_failed',
              steps: stepsLog
            }, null, 2)
          };
        }
        lastRawOutput = lRes.output || '';
        stepsLog.push({ step: 0, action: 'launch', target: bundleName, confidence: 1.0 });
      }

      for (let step = 1; step <= maxSteps; step++) {
        if (exec?.signal?.aborted) {
          return { text: JSON.stringify({ status: 'ABORTED', steps: stepsLog }, null, 2) };
        }

        if (!lastRawOutput) {
          const dumpArgs = { action: 'dump_tree', clickable_only: false, limit: 45 };
          if (bundleName) dumpArgs.bundle_name = bundleName;
          const dRes = await dispatchUiBridge(dumpArgs, 25000, { signal: exec?.signal });
          recordUiTrace('dump_tree', dumpArgs, dRes);
          if (!dRes?.ok) {
            return {
              text: JSON.stringify({
                status: 'ACTION_FAILED',
                error: dRes?.error || 'dump_tree_failed',
                steps: stepsLog
              }, null, 2)
            };
          }
          lastRawOutput = dRes.output || '';
        }

        const state = parseUiStateNodes(lastRawOutput, 36);
        const criteria = {
          __DONE__: '子目标已经达成，立即停止',
          __SCROLL_DOWN__: '目标不在当前屏，向下滚动查看更多',
          __SCROLL_UP__: '向上滚动返回上方内容',
          __BACK__: '当前页面走偏，返回上一级页面',
          __BLOCKED__: '遇到登录/验证码/无障碍树缺失/无法判断的异常，交回主模型'
        };
        const nodeByKey = new Map();
        for (let i = 0; i < state.nodes.length; i++) {
          const n = state.nodes[i];
          const key = `n${i}`;
          nodeByKey.set(key, n);
          const idPart = n.id ? ` id="${n.id}"` : '';
          const hintPart = n.hint && n.hint !== n.label ? ` hint="${n.hint}"` : '';
          criteria[key] = `[${n.type}] ${n.label.slice(0, 60)}${hintPart}${idPart}`;
        }

        const historyStr = stepsLog.length > 0
          ? stepsLog.slice(-4).map((s) => `#${s.step}:${s.action}(${s.target})`).join('; ')
          : '无';
        const stateText = [
          `[Goal]: ${goal}`,
          `[App]: ${state.bundleName} | [Page]: ${state.pagePath} | [TreeQuality]: ${state.treeQuality || 'unknown'}`,
          `[History]: ${historyStr}`,
          `[Visible Nodes]: ${state.nodes.length}`
        ].join('\n');

        const questions = {
          next_action: {
            type: 'choice',
            instructions: `子目标：${goal}。直接选择当前屏最应执行的下一步动作或控件编号。`,
            criteria
          }
        };
        if (confirmOnRisk) {
          questions.is_irreversible = {
            type: 'noul',
            instructions: '即将执行的下一步操作是否涉及支付、转账、下单、删除数据、公开发布或对外发送消息等不可逆高风险提交？',
            criteria: { true: '涉及不可逆高风险提交', false: '普通安全导航或浏览' }
          };
        }
        if (allowMacro && state.nodes.length >= 2) {
          const followCriteria = { __NONE__: '无连贯同屏第二步（默认选此项）' };
          for (const [k, v] of Object.entries(criteria)) {
            if (k.startsWith('n')) followCriteria[k] = v;
          }
          questions.follow_up = {
            type: 'choice',
            instructions: '仅当 next_action 不会跳页且当前屏存在明确安全的紧邻第二步（如输入后立刻点同屏“搜索”按钮）时，选出该第二步控件编号；否则务必选 __NONE__。',
            criteria: followCriteria
          };
        }

        const jevRes = await callLocalJevProxy({ state_text: stateText, questions }, exec?.signal, 10000);
        if (!jevRes?.ok) {
          return {
            text: JSON.stringify({
              status: 'JEV_UNAVAILABLE',
              reason: jevRes?.reason || jevRes?.error || 'jev_failed',
              app: state.bundleName,
              page: state.pagePath,
              steps: stepsLog
            }, null, 2)
          };
        }

        const answers = (jevRes.answers && typeof jevRes.answers === 'object') ? jevRes.answers : jevRes;
        const { choice, confidence } = extractJevChoice(answers.next_action);
        if (!choice || confidence < minConf) {
          return {
            text: JSON.stringify({
              status: 'LOW_CONFIDENCE',
              best_choice: choice,
              confidence,
              min_confidence: minConf,
              app: state.bundleName,
              page: state.pagePath,
              steps: stepsLog
            }, null, 2)
          };
        }

        if (choice === '__DONE__') {
          stepsLog.push({ step, action: 'done', target: goal, confidence });
          return {
            text: JSON.stringify({
              status: 'DONE',
              app: state.bundleName,
              page: state.pagePath,
              screen_preview: state.preview,
              steps: stepsLog
            }, null, 2)
          };
        }

        if (choice === '__BLOCKED__') {
          stepsLog.push({ step, action: 'blocked', target: goal, confidence });
          return {
            text: JSON.stringify({
              status: 'BLOCKED',
              app: state.bundleName,
              page: state.pagePath,
              screen_preview: state.preview,
              steps: stepsLog
            }, null, 2)
          };
        }

        const beforeSig = state.signature;
        let execRes = null;
        let stepRecord = null;

        if (choice === '__SCROLL_DOWN__' || choice === '__SCROLL_UP__') {
          const swipeArgs = { action: 'swipe', direction: choice === '__SCROLL_DOWN__' ? 'up' : 'down' };
          if (bundleName) swipeArgs.bundle_name = bundleName;
          execRes = await dispatchUiBridge(swipeArgs, 20000, { signal: exec?.signal });
          recordUiTrace('swipe', swipeArgs, execRes);
          stepRecord = { step, action: choice === '__SCROLL_DOWN__' ? 'scroll_down' : 'scroll_up', target: 'screen', confidence };
        } else if (choice === '__BACK__') {
          const backArgs = { action: 'back' };
          execRes = await dispatchUiBridge(backArgs, 15000, { signal: exec?.signal });
          recordUiTrace('back', backArgs, execRes);
          stepRecord = { step, action: 'back', target: 'system', confidence };
        } else if (nodeByKey.has(choice)) {
          const primary = nodeByKey.get(choice);
          const primaryRisk = evaluateUiActionRisk(primary, answers.is_irreversible, { confirmOnRisk });
          if (primaryRisk.blocked) {
            return {
              text: JSON.stringify({
                status: 'CONFIRM_REQUIRED',
                reason: primaryRisk.reason,
                target: { ref: primary.ref, type: primary.type, label: primary.label, cx: primary.cx, cy: primary.cy },
                app: state.bundleName,
                page: state.pagePath,
                steps: stepsLog
              }, null, 2)
            };
          }

          let presetText = null;
          if (primary.isInput) {
            presetText = findPresetText(primary);
            if (presetText === null) {
              return {
                text: JSON.stringify({
                  status: 'NEED_INPUT',
                  element: { ref: primary.ref, type: primary.type, label: primary.label, cx: primary.cx, cy: primary.cy },
                  app: state.bundleName,
                  page: state.pagePath,
                  steps: stepsLog
                }, null, 2)
              };
            }
          }

          // Optional safe 2-step same-screen macro batching into a single run_sequence call
          let followNode = null;
          if (allowMacro && answers.follow_up) {
            const fChoice = extractJevChoice(answers.follow_up);
            if (
              fChoice.choice &&
              fChoice.choice !== '__NONE__' &&
              fChoice.choice !== choice &&
              fChoice.confidence >= minConf &&
              nodeByKey.has(fChoice.choice)
            ) {
              const cand = nodeByKey.get(fChoice.choice);
              const followRisk = evaluateUiActionRisk(cand, answers.is_irreversible, { confirmOnRisk });
              if (!cand.isInput && !primaryRisk.blocked && !followRisk.blocked) {
                followNode = cand;
              }
            }
          }

          if (followNode) {
            const seqSteps = [];
            if (primary.isInput) {
              seqSteps.push({
                op: 'type',
                x: primary.cx,
                y: primary.cy,
                text: presetText,
                clear_first: true,
                auto_send: false,
                delay_ms: 100
              });
            } else {
              seqSteps.push({ op: 'tap', x: primary.cx, y: primary.cy, delay_ms: 100 });
            }
            seqSteps.push({ op: 'tap', x: followNode.cx, y: followNode.cy });
            const seqArgs = { action: 'run_sequence', steps: seqSteps };
            if (bundleName) seqArgs.bundle_name = bundleName;
            execRes = await dispatchUiBridge(seqArgs, 30000, { signal: exec?.signal });
            recordUiTrace('run_sequence', seqArgs, execRes);
            stepRecord = {
              step,
              action: primary.isInput ? 'macro_type_tap' : 'macro_tap_tap',
              target: `${primary.ref}:${primary.label} -> ${followNode.ref}:${followNode.label}`,
              confidence
            };
          } else if (primary.isInput) {
            const inputArgs = {
              action: 'input_text',
              x: primary.cx,
              y: primary.cy,
              content: presetText,
              clear_first: true,
              auto_send: autoSend
            };
            if (bundleName) inputArgs.bundle_name = bundleName;
            execRes = await dispatchUiBridge(inputArgs, 25000, { signal: exec?.signal });
            recordUiTrace('input_text', inputArgs, execRes);
            stepRecord = { step, action: 'type', target: `${primary.ref}:${primary.label}`, confidence };
          } else {
            const clickArgs = { action: 'click_point', x: primary.cx, y: primary.cy };
            if (bundleName) clickArgs.bundle_name = bundleName;
            execRes = await dispatchUiBridge(clickArgs, 20000, { signal: exec?.signal });
            recordUiTrace('click_point', clickArgs, execRes);
            stepRecord = {
              step,
              action: 'tap',
              target: `${primary.ref}:${primary.label}`,
              coords: [primary.cx, primary.cy],
              confidence
            };
          }
        } else {
          return {
            text: JSON.stringify({
              status: 'BLOCKED',
              reason: `Unknown choice: ${choice}`,
              steps: stepsLog
            }, null, 2)
          };
        }

        if (!execRes?.ok) {
          return {
            text: JSON.stringify({
              status: 'ACTION_FAILED',
              error: execRes?.error || 'ui_action_failed',
              steps: stepsLog
            }, null, 2)
          };
        }

        lastRawOutput = execRes.output || '';
        let afterState = parseUiStateNodes(lastRawOutput, 36);
        let noEffect = afterState.effect.startsWith('NO_EFFECT') || (afterState.nodes.length > 0 && afterState.signature === beforeSig);
        if (noEffect && !exec?.signal?.aborted) {
          await sleepAbortable(NO_EFFECT_RETRY_DELAY_MS, exec?.signal);
          if (!exec?.signal?.aborted) {
            const retryArgs = { action: 'dump_tree' };
            if (bundleName) retryArgs.bundle_name = bundleName;
            const retryRes = await dispatchUiBridge(retryArgs, 15000, { signal: exec?.signal });
            recordUiTrace('dump_tree_retry', retryArgs, retryRes);
            if (stepRecord) stepRecord.retried = true;
            if (retryRes?.ok && retryRes.output) {
              const retryState = parseUiStateNodes(retryRes.output, 36);
              const retryChanged = retryState.nodes.length > 0 &&
                retryState.signature !== beforeSig &&
                !retryState.effect.startsWith('NO_EFFECT');
              if (retryChanged) {
                lastRawOutput = retryRes.output;
                afterState = retryState;
                noEffect = false;
              }
            }
          }
        }
        if (stepRecord) {
          stepRecord.changed = !noEffect;
          stepsLog.push(stepRecord);
        }
        if (noEffect) {
          noChangeStreak += 1;
          if (noChangeStreak >= 2) {
            return {
              text: JSON.stringify({
                status: 'STUCK',
                app: afterState.bundleName,
                page: afterState.pagePath,
                screen_preview: afterState.preview,
                steps: stepsLog
              }, null, 2)
            };
          }
        } else {
          noChangeStreak = 0;
        }
      }

      const finalState = parseUiStateNodes(lastRawOutput, 36);
      return {
        text: JSON.stringify({
          status: 'MAX_STEPS',
          app: finalState.bundleName,
          page: finalState.pagePath,
          screen_preview: finalState.preview,
          steps: stepsLog
        }, null, 2)
      };
    }
  }));

  // 2. Offline Native Code Execution Tool (`offline_code`)
  ctx.tools.register(defineTool({
    name: 'offline_code',
    description: 'Executes Python 3 (CPython 3.13) or JavaScript (V8 JSVM) in an isolated offline sandbox. Supports inline `code` or a workspace script `path`. Python has built-in `import swai_ui as ui` (configurable App-agnostic UI automation microkernel SDK with Tree-First + lazy NPU OCR + Fail-Fast diagnostics + System One `ui.act` micro-loop, `ui.judge` parallel evaluation, `ui.decide`/`ui.check`/`ui.locate_box`, and Jev disambiguation/self-healing), `import hdc; res = hdc.shell("cmd")`, `import pip`, and `PIL`. Prefer dynamically generating short `swai_ui` Python scripts for >=2-step UI flows, loops, data extraction, or waiting.',
    parameters: {
      path: { type: 'string', description: 'Optional relative or sandbox path of the script file to execute (e.g. "solution.py"). Either `code` or `path` must be provided.' },
      code: { type: 'string', description: 'Optional source code snippet to execute directly. Either `code` or `path` must be provided.' },
      language: { type: 'string', enum: ['python', 'javascript'], description: 'Language runtime (default: python, auto-detected from file extension when path is specified)' },
      input_json: { type: 'string', description: 'JSON string injected as __input__ (Python) or input (JS)' },
      timeout_ms: { type: 'number', description: 'Execution timeout in ms (100-120000, default: 15000)' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      const hasCode = typeof args?.code === 'string' && args.code.trim().length > 0;
      const hasPath = typeof args?.path === 'string' && args.path.trim().length > 0;
      if (!hasCode && !hasPath) {
        return { text: 'Error: Either `code` or `path` must be provided.' };
      }
      const timeoutMs = typeof args?.timeout_ms === 'number' && Number.isFinite(args.timeout_ms)
        ? Math.min(Math.max(Math.round(args.timeout_ms), 100), 120000)
        : 15000;
      const res = await dispatchSwaiTool('offline_code', args, timeoutMs + 5000, { signal: exec?.signal });
      return { text: res.ok ? res.output : `Error: ${res.error || 'Execution failed'}` };
    }
  }));

  // 3. Remote Desktop/Server SSH Execution Tool (`remote_bash`)
  ctx.tools.register(defineTool({
    name: 'remote_bash',
    description: 'Executes shell commands on configured remote Linux/macOS servers (including local HiSH) via native SSH-2.0 over TCP, with multi-host routing and concurrent execution. Use `action="list"` to inspect available SSH servers, `action="test"` to probe connectivity, or `action="exec"` (default) with optional `server` (id, name, user@host:port, host:port, or host) to run commands on a target host.',
    parameters: {
      action: {
        type: 'string',
        enum: ['exec', 'list', 'test'],
        description: 'Operation mode: "exec" (default, run remote command), "list" (list configured SSH hosts without exposing credentials), or "test" (probe connectivity for one server or all enabled servers).'
      },
      server: {
        type: 'string',
        description: 'Optional target SSH server selector (id, name, user@host:port, host:port, or host). Omit to use the default enabled server (or test all enabled servers when action="test").'
      },
      command: {
        type: 'string',
        description: 'Remote shell command to execute (required when action="exec").'
      },
      work_dir: { type: 'string', description: 'Optional remote working directory override' },
      timeout_seconds: { type: 'number', description: 'Timeout in seconds (3-300, default: 30)' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      const action = typeof args?.action === 'string' && args.action.trim().length > 0
        ? args.action.trim().toLowerCase()
        : 'exec';
      if (action === 'exec') {
        const cmd = typeof args?.command === 'string' ? args.command.trim() : '';
        if (!cmd) {
          return { text: 'Error: Parameter `command` is required when action="exec". Use action="list" to inspect configured SSH servers.' };
        }
      }
      const timeoutSeconds = typeof args?.timeout_seconds === 'number' && Number.isFinite(args.timeout_seconds)
        ? Math.min(Math.max(Math.round(args.timeout_seconds), 3), 300)
        : (action === 'list' ? 10 : 30);
      const res = await dispatchSwaiTool('remote_bash', args || {}, (timeoutSeconds + 5) * 1000, { signal: exec?.signal });
      return { text: res.ok ? res.output : `SSH Exit ${res.exitCode}: ${res.error || res.output}` };
    }
  }));

  // 3b. Remote Android ADB TCP/IP Control Tool (`remote_adb`)
  ctx.tools.register(defineTool({
    name: 'remote_adb',
    description:
      'Control remote Android devices over classic ADB TCP/IP (`adb tcpip 5555`). ' +
      'Supports multi-device management (`list`/`test`), shell `exec`, `screenshot` (attaches PNG inline for vision models), ' +
      '`ui_tree` (compact node list with center coordinates + raw XML path), `tap`, `swipe`, `input_text`, `key`, `launch_app`, and `pull`/`push` file transfer.',
    parameters: {
      action: {
        type: 'string',
        enum: [
          'list',
          'test',
          'exec',
          'screenshot',
          'ui_tree',
          'tap',
          'swipe',
          'input_text',
          'key',
          'launch_app',
          'pull',
          'push'
        ],
        required: true,
        description: 'Operation mode on the target Android device.'
      },
      device: {
        type: 'string',
        description: 'Optional target Android device selector (id, name, host:port, or host). Omit to use the default enabled device (or probe all enabled devices when action="test").'
      },
      command: {
        type: 'string',
        description: 'Remote adb shell command to execute (required when action="exec").'
      },
      output_path: {
        type: 'string',
        description: 'Optional local workspace destination path for action="screenshot" or raw XML dump of action="ui_tree".'
      },
      clickable_only: {
        type: 'boolean',
        description: 'For action="ui_tree": keep only clickable/editable nodes (default: false).'
      },
      include_all: {
        type: 'boolean',
        description: 'For action="ui_tree": include unlabeled container nodes (default: false).'
      },
      limit: {
        type: 'number',
        description: 'For action="ui_tree": max parsed nodes in text output (20-300, default: 100).'
      },
      x: { type: 'number', description: 'Screen X pixel coordinate (required for action="tap").' },
      y: { type: 'number', description: 'Screen Y pixel coordinate (required for action="tap").' },
      click_mode: {
        type: 'string',
        enum: ['click', 'double', 'long'],
        description: 'Tap variant for action="tap" (default: "click").'
      },
      direction: {
        type: 'string',
        enum: ['up', 'down', 'left', 'right'],
        description: 'For action="swipe" when x1/y1/x2/y2 are omitted.'
      },
      x1: { type: 'number', description: 'Swipe start X pixel coordinate.' },
      y1: { type: 'number', description: 'Swipe start Y pixel coordinate.' },
      x2: { type: 'number', description: 'Swipe end X pixel coordinate.' },
      y2: { type: 'number', description: 'Swipe end Y pixel coordinate.' },
      duration_ms: {
        type: 'number',
        description: 'Duration in ms for swipe or long-press tap (100-5000).'
      },
      content: {
        type: 'string',
        description: 'Text content to type for action="input_text".'
      },
      clear_first: {
        type: 'boolean',
        description: 'For action="input_text": best-effort delete existing input text before typing (default: false).'
      },
      auto_send: {
        type: 'boolean',
        description: 'For action="input_text": send KEYCODE_ENTER after typing (default: false).'
      },
      key: {
        type: 'string',
        description: 'For action="key": alias (back/home/recents/enter/delete/power/wakeup/volume_up/volume_down/tab/menu) or numeric Android KEYCODE.'
      },
      package_name: {
        type: 'string',
        description: 'Android package name for action="launch_app" (e.g. "com.android.settings").'
      },
      activity_name: {
        type: 'string',
        description: 'Optional Activity name for action="launch_app".'
      },
      remote_path: {
        type: 'string',
        description: 'Absolute path on Android device (required for action="pull" and action="push").'
      },
      local_path: {
        type: 'string',
        description: 'Path inside Swai workspace (required for action="push"; optional for action="pull").'
      },
      timeout_seconds: {
        type: 'number',
        description: 'Timeout in seconds (3-300, default: 30; 60 for pull/push).'
      }
    },
    output: {
      schema: {
        type: 'object',
        additionalProperties: false,
        properties: {
          text: { type: 'string', required: true },
          path: { type: 'string' },
          image: CAPTURE_IMAGE_VALUE_SCHEMA
        }
      },
      render: (_args, value) => {
        if (value?.image) {
          return [
            { type: 'text', text: value.text || `Captured Android screen to ${value.path || 'file'}.` },
            { type: 'image', attachment: value.image }
          ];
        }
        return [{ type: 'text', text: value?.text || '' }];
      },
      presentationMeta: (_args, value) => (value?.path ? { path: value.path } : null)
    },
    async execute(args, exec) {
      if (exec?.signal?.aborted) {
        return { text: 'Error: ADB operation aborted.' };
      }
      const a = args && typeof args === 'object' ? args : {};
      const action = typeof a.action === 'string' ? a.action.trim().toLowerCase() : '';
      if (!action) {
        return { text: 'Error: Parameter `action` is required for remote_adb.' };
      }

      const missingErr = validateRemoteAdbArgs(action, a);
      if (missingErr) {
        return { text: `Error: ${missingErr}` };
      }

      const callArgs = { ...a, action };
      let expectedPath = '';
      if (action === 'screenshot') {
        const tempDir = resolveWritableTempDir();
        const rawOut = typeof a.output_path === 'string' ? a.output_path.trim() : '';
        expectedPath = rawOut.length > 0
          ? (path.isAbsolute(rawOut) ? rawOut : path.resolve(process.cwd(), rawOut))
          : path.join(tempDir, `adb_screen_${Date.now()}_${randomUUID().slice(0, 8)}.png`);
        callArgs.output_path = expectedPath;
        await fsp.mkdir(path.dirname(expectedPath), { recursive: true });
      } else if (action === 'ui_tree' && typeof a.output_path === 'string' && a.output_path.trim().length > 0) {
        expectedPath = path.isAbsolute(a.output_path.trim())
          ? a.output_path.trim()
          : path.resolve(process.cwd(), a.output_path.trim());
        callArgs.output_path = expectedPath;
        await fsp.mkdir(path.dirname(expectedPath), { recursive: true });
      } else if (action === 'pull' && typeof a.local_path === 'string' && a.local_path.trim().length > 0) {
        expectedPath = path.isAbsolute(a.local_path.trim())
          ? a.local_path.trim()
          : path.resolve(process.cwd(), a.local_path.trim());
        callArgs.local_path = expectedPath;
        await fsp.mkdir(path.dirname(expectedPath), { recursive: true });
      }

      const defaultTimeout = (action === 'pull' || action === 'push')
        ? 60
        : (action === 'list' ? 10 : 30);
      const timeoutSeconds = typeof a.timeout_seconds === 'number' && Number.isFinite(a.timeout_seconds)
        ? Math.min(Math.max(Math.round(a.timeout_seconds), 3), 300)
        : defaultTimeout;

      const res = await dispatchSwaiTool('remote_adb', callArgs, (timeoutSeconds + 5) * 1000, { signal: exec?.signal });
      if (!res.ok) {
        return { text: `ADB Error (${action}, exit ${res.exitCode}): ${res.error || res.output || 'unknown error'}` };
      }

      if (action === 'screenshot' && expectedPath) {
        return await attachCapturedImage(
          ctx,
          exec,
          expectedPath,
          res.output || `Captured Android screen to ${expectedPath}`,
          'use remote_adb(action="ui_tree") to inspect UI elements.'
        );
      }

      const savedPath = expectedPath || extractSavedPathFromOutput(res.output);
      return savedPath ? { text: res.output || 'OK', path: savedPath } : { text: res.output || 'OK' };
    }
  }));

  // 4. Native Hardware Screen Capture Tool (`capture_screen`)
  ctx.tools.register(defineTool({
    name: 'capture_screen',
    description: 'Captures a clean current HarmonyOS device screenshot natively using `snapshot_display` / `uitest screenCap` into the workspace and attaches the image inline for visual inspection when the active model supports vision. Use when `TreeQuality` is `sparse`/`empty`, when locating unlabeled icons, or when visual confirmation is required.',
    parameters: {
      output_path: {
        type: 'string',
        description: 'Optional destination file path (defaults to a unique .jpeg inside the workspace .tmp directory)'
      }
    },
    output: {
      schema: {
        type: 'object',
        additionalProperties: false,
        properties: {
          text: { type: 'string', required: true },
          path: { type: 'string' },
          image: CAPTURE_IMAGE_VALUE_SCHEMA
        }
      },
      render: (_args, value) => {
        if (value?.image) {
          return [
            { type: 'text', text: value.text || `Captured screen to ${value.path || 'file'}.` },
            { type: 'image', attachment: value.image }
          ];
        }
        return [{ type: 'text', text: value?.text || '' }];
      },
      presentationMeta: (_args, value) => (value?.path ? { path: value.path } : null)
    },
    async execute(args, exec) {
      if (exec?.signal?.aborted) {
        return { text: 'Error: Screen capture aborted.' };
      }

      const tempDir = resolveWritableTempDir();
      const rawOut = typeof args?.output_path === 'string' ? args.output_path.trim() : '';
      const targetPath = rawOut.length > 0
        ? (path.isAbsolute(rawOut) ? rawOut : path.resolve(process.cwd(), rawOut))
        : path.join(tempDir, `screen_${Date.now()}_${randomUUID().slice(0, 8)}.jpeg`);

      await fsp.mkdir(path.dirname(targetPath), { recursive: true });

      const escapedTarget = shellSingleQuote(targetPath);
      const isJpeg = targetPath.toLowerCase().endsWith('.jpeg');
      const tmpLocal = shellSingleQuote(`/data/local/tmp/_swai_cap_${randomUUID().slice(0, 8)}.jpeg`);
      const snapCmd = isJpeg
        ? `rm -f ${escapedTarget} ${tmpLocal} && ((snapshot_display -f ${tmpLocal} >/dev/null 2>&1 && [ -s ${tmpLocal} ] && cp ${tmpLocal} ${escapedTarget}) || (uitest screenCap -p ${tmpLocal} >/dev/null 2>&1 && [ -s ${tmpLocal} ] && cp ${tmpLocal} ${escapedTarget})) && chmod 666 ${escapedTarget} 2>/dev/null; rm -f ${tmpLocal}; [ -s ${escapedTarget} ]`
        : `rm -f ${escapedTarget} ${tmpLocal} && ((uitest screenCap -p ${tmpLocal} >/dev/null 2>&1 && [ -s ${tmpLocal} ] && cp ${tmpLocal} ${escapedTarget}) || (snapshot_display -f ${tmpLocal} >/dev/null 2>&1 && [ -s ${tmpLocal} ] && cp ${tmpLocal} ${escapedTarget})) && chmod 666 ${escapedTarget} 2>/dev/null; rm -f ${tmpLocal}; [ -s ${escapedTarget} ]`;

      const snapRes = await dispatchSwaiTool('bash', { command: snapCmd, timeout_seconds: 15 }, 20000, { signal: exec?.signal });
      if (!snapRes.ok) {
        return {
          text: `Error: Screen capture failed at ${targetPath}: ${snapRes.error || snapRes.output || 'unknown error'}`
        };
      }

      return await attachCapturedImage(
        ctx,
        exec,
        targetPath,
        `Captured screen to ${targetPath}`,
        'use ui(action="ocr") or ui(action="dump_tree") to inspect screen content.'
      );
    }
  }));

  // 5. In-App ArkWeb CDP Browser Navigate (`browser_navigate`)
  ctx.tools.register(defineTool({
    name: 'browser_navigate',
    description: 'Navigate the in-app ArkWeb browser to a URL and inspect the loaded page.',
    parameters: {
      url: { type: 'string', description: 'Target website URL (e.g. https://developer.huawei.com)', required: true },
      timeoutMs: { type: 'number', description: 'Navigation timeout in ms (default 20000)' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      notifyShowBrowserOverlay(exec?.signal);
      const cdp = await getCdpDriver();
      const navRes = await cdp.navigate(args.url, args.timeoutMs || 20000);
      const snap = await cdp.snapshot('both');

      let out = `Successfully navigated to: ${navRes.url}\nTitle: ${navRes.title}\nLoad duration: ${navRes.durationMs}ms\n\n`;
      if (snap.text) {
        out += `--- Content Summary ---\n${snap.text.substring(0, 3000)}\n\n`;
      }
      if (snap.elements && snap.elements.length > 0) {
        out += `--- Key Interactive Elements (${snap.elements.length} found) ---\n`;
        const maxShow = Math.min(snap.elements.length, 25);
        for (let i = 0; i < maxShow; i++) {
          const el = snap.elements[i];
          let desc = `[${el.idx}] <${el.tag}`;
          if (el.type) desc += ` type="${el.type}"`;
          desc += `> ${el.label || el.href || ''}`;
          out += `${desc}\n`;
        }
      }
      return { text: out.trim() };
    }
  }));

  // 6. Browser Snapshot (`browser_snapshot`)
  ctx.tools.register(defineTool({
    name: 'browser_snapshot',
    description: 'Capture readable page text and index-mapped interactive elements from current browser tab.',
    parameters: {
      mode: { type: 'string', enum: ['both', 'text', 'interactive'], description: 'Snapshot mode (default "both")' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args) {
      const cdp = await getCdpDriver();
      const snap = await cdp.snapshot(args?.mode || 'both');
      let out = `Page Title: ${snap.title}\nURL: ${snap.url}\n\n`;
      if (snap.text) {
        out += `--- Page Text ---\n${snap.text}\n\n`;
      }
      if (snap.elements && snap.elements.length > 0) {
        out += `--- Interactive Elements ---\n`;
        for (const el of snap.elements) {
          out += `[${el.idx}] <${el.tag}${el.type ? ' type="' + el.type + '"' : ''}> ${el.label || el.href || ''}\n`;
        }
      }
      return { text: out.trim() };
    }
  }));

  // 7. Browser Click (`browser_click`)
  ctx.tools.register(defineTool({
    name: 'browser_click',
    description: 'Click an interactive button, link, or element on the current webpage by index [1], [2] or selector.',
    parameters: {
      index: { type: 'number', description: 'Numeric index from previous snapshot e.g. 1, 2' },
      selector: { type: 'string', description: 'Optional CSS selector' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args) {
      const cdp = await getCdpDriver();
      const res = await cdp.click(args || {});
      return { text: res.success ? res.message : `Error: ${res.message}` };
    }
  }));

  // 8. Browser Type (`browser_type`)
  ctx.tools.register(defineTool({
    name: 'browser_type',
    description: 'Type text into an input box or textarea on the current webpage.',
    parameters: {
      text: { type: 'string', description: 'Text to input', required: true },
      index: { type: 'number', description: 'Numeric index from previous snapshot' },
      selector: { type: 'string', description: 'Optional CSS selector' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args) {
      const cdp = await getCdpDriver();
      const res = await cdp.type(args || {});
      return { text: res.success ? res.message : `Error: ${res.message}` };
    }
  }));

  // 9. Browser Evaluate (`browser_evaluate`)
  ctx.tools.register(defineTool({
    name: 'browser_evaluate',
    description: 'Execute arbitrary JavaScript expression in the ArkWeb page context.',
    parameters: {
      script: { type: 'string', description: 'JavaScript code expression', required: true }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args) {
      const cdp = await getCdpDriver();
      const val = await cdp.evaluate(args.script);
      return { text: typeof val === 'string' ? val : JSON.stringify(val, null, 2) };
    }
  }));

  // 10. Browser Extract Text (`browser_extract_text`)
  ctx.tools.register(defineTool({
    name: 'browser_extract_text',
    description: 'Quickly extract clean, readable article body text without HTML boilerplate.',
    parameters: {},
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute() {
      const cdp = await getCdpDriver();
      const txt = await cdp.extractText();
      return { text: txt };
    }
  }));

  // 10b. Ultra-Fast System One Browser Micro-Loop (`browser_act`, inspired by jev-ultrafast)
  ctx.tools.register(defineTool({
    name: 'browser_act',
    description: 'Ultra-fast System One multi-step webpage navigation loop over indexed CDP DOM snapshots (zero screenshot overhead). Executes clicks/scrolls/preset-inputs locally via Jev and escalates back to the main agent on low confidence, free-text input, or completion.',
    parameters: {
      goal: { type: 'string', description: 'Subgoal to achieve on the current webpage (e.g. "Open pricing page and switch to annual billing")', required: true },
      inputs: {
        type: 'object',
        additionalProperties: true,
        description: 'Optional key-value map of preset text inputs (e.g. {"search": "HarmonyOS"}) to fill if Jev selects an input element'
      },
      max_steps: { type: 'number', description: 'Max System One micro-steps (default 6, range 1-12)' },
      min_confidence: { type: 'number', description: 'Confidence threshold below which control escalates back to main agent (default 0.72)' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      const goal = String(args?.goal || '').trim();
      if (!goal) {
        return { text: 'Error: Missing required parameter "goal".' };
      }
      const maxSteps = Math.min(12, Math.max(1, Number(args?.max_steps || 6)));
      const minConf = typeof args?.min_confidence === 'number' && Number.isFinite(args.min_confidence)
        ? Math.min(0.99, Math.max(0.3, args.min_confidence))
        : 0.72;
      const presetInputs = (args?.inputs && typeof args.inputs === 'object' && !Array.isArray(args.inputs))
        ? args.inputs
        : {};
      const cdp = await getCdpDriver();
      const stepsLog = [];

      const findPresetText = (el) => {
        const entries = Object.entries(presetInputs);
        if (entries.length === 0) return null;
        if (entries.length === 1) return String(entries[0][1]);
        const hay = `${el.label || ''} ${el.type || ''} ${el.tag || ''}`.toLowerCase();
        for (const [k, v] of entries) {
          if (hay.includes(String(k).toLowerCase())) {
            return String(v);
          }
        }
        return null;
      };

      for (let step = 1; step <= maxSteps; step++) {
        if (exec?.signal?.aborted) {
          return { text: JSON.stringify({ status: 'ABORTED', steps: stepsLog }, null, 2) };
        }
        const snap = await cdp.snapshot('both');
        const elements = Array.isArray(snap?.elements) ? snap.elements.slice(0, 45) : [];
        const criteria = {
          __DONE__: 'The webpage goal has been achieved; stop now',
          __SCROLL_DOWN__: 'Target element is below the fold; scroll down',
          __SCROLL_UP__: 'Scroll back up the page',
          __BLOCKED__: 'Encountered CAPTCHA, login wall, missing free-text input, or ambiguity; escalate to main agent'
        };
        const elByKey = new Map();
        for (const el of elements) {
          const key = `e${el.idx}`;
          elByKey.set(key, el);
          const typePart = el.type ? ` type="${el.type}"` : '';
          criteria[key] = `<${el.tag}${typePart}> ${(el.label || el.href || '').slice(0, 80)}`;
        }

        const historyStr = stepsLog.length > 0
          ? stepsLog.slice(-4).map((s) => `#${s.step}:${s.action}(${s.target})`).join('; ')
          : 'none';
        const stateText = [
          `[Goal]: ${goal}`,
          `[Page]: ${snap?.title || ''} | ${snap?.url || ''}`,
          `[History]: ${historyStr}`,
          `[Snippet]: ${String(snap?.text || '').slice(0, 900)}`
        ].join('\n');

        const jevRes = await callLocalJevProxy({
          state_text: stateText,
          questions: {
            next_action: {
              type: 'choice',
              instructions: `Select the single next DOM action for goal: ${goal}`,
              criteria
            }
          }
        }, exec?.signal, 10000);

        if (!jevRes?.ok) {
          return {
            text: JSON.stringify({
              status: 'JEV_UNAVAILABLE',
              reason: jevRes?.reason || jevRes?.error || 'jev_failed',
              url: snap?.url || '',
              title: snap?.title || '',
              steps: stepsLog
            }, null, 2)
          };
        }

        const answers = (jevRes.answers && typeof jevRes.answers === 'object') ? jevRes.answers : jevRes;
        const { choice, confidence } = extractJevChoice(answers.next_action);
        if (!choice || confidence < minConf) {
          return {
            text: JSON.stringify({
              status: 'LOW_CONFIDENCE',
              best_choice: choice,
              confidence,
              min_confidence: minConf,
              url: snap?.url || '',
              title: snap?.title || '',
              steps: stepsLog
            }, null, 2)
          };
        }

        if (choice === '__DONE__') {
          stepsLog.push({ step, action: 'done', target: goal, confidence });
          return {
            text: JSON.stringify({
              status: 'DONE',
              url: snap?.url || '',
              title: snap?.title || '',
              text_preview: String(snap?.text || '').slice(0, 1200),
              steps: stepsLog
            }, null, 2)
          };
        }

        if (choice === '__BLOCKED__') {
          stepsLog.push({ step, action: 'blocked', target: goal, confidence });
          return {
            text: JSON.stringify({
              status: 'BLOCKED',
              url: snap?.url || '',
              title: snap?.title || '',
              steps: stepsLog
            }, null, 2)
          };
        }

        if (choice === '__SCROLL_DOWN__' || choice === '__SCROLL_UP__') {
          const delta = choice === '__SCROLL_DOWN__' ? 600 : -600;
          await cdp.evaluate(`window.scrollBy(0, ${delta})`);
          stepsLog.push({ step, action: choice.toLowerCase().replace(/^__|__$/g, ''), target: `${delta}px`, confidence });
        } else if (elByKey.has(choice)) {
          const el = elByKey.get(choice);
          const tag = String(el.tag || '').toLowerCase();
          if (tag === 'input' || tag === 'textarea') {
            const preset = findPresetText(el);
            if (preset === null) {
              return {
                text: JSON.stringify({
                  status: 'NEED_INPUT',
                  element: { idx: el.idx, tag: el.tag, type: el.type || '', label: el.label || '' },
                  url: snap?.url || '',
                  title: snap?.title || '',
                  steps: stepsLog
                }, null, 2)
              };
            }
            const typeRes = await cdp.type({ index: el.idx, text: preset });
            if (!typeRes?.success) {
              return {
                text: JSON.stringify({
                  status: 'ACTION_FAILED',
                  error: typeRes?.message || 'type_failed',
                  steps: stepsLog
                }, null, 2)
              };
            }
            stepsLog.push({ step, action: 'type', target: `[${el.idx}] ${el.label || el.tag}`, confidence });
          } else {
            const clickRes = await cdp.click({ index: el.idx });
            if (!clickRes?.success) {
              return {
                text: JSON.stringify({
                  status: 'ACTION_FAILED',
                  error: clickRes?.message || 'click_failed',
                  steps: stepsLog
                }, null, 2)
              };
            }
            stepsLog.push({ step, action: 'click', target: `[${el.idx}] ${el.label || el.tag}`, confidence });
          }
        } else {
          return {
            text: JSON.stringify({
              status: 'BLOCKED',
              reason: `Unknown choice: ${choice}`,
              steps: stepsLog
            }, null, 2)
          };
        }

        await new Promise((r) => setTimeout(r, 250));
      }

      const finalSnap = await cdp.snapshot('text').catch(() => ({}));
      return {
        text: JSON.stringify({
          status: 'MAX_STEPS',
          url: finalSnap?.url || '',
          title: finalSnap?.title || '',
          steps: stepsLog
        }, null, 2)
      };
    }
  }));

  // 11. WeChat Article Renderer (`wechat_render_article`)
  ctx.tools.register(defineTool({
    name: 'wechat_render_article',
    description: 'Convert Markdown into WeChat Official Account ready HTML with inline CSS styles.',
    parameters: {
      markdown: { type: 'string', description: 'Markdown source text or file path on device', required: true },
      theme: { type: 'string', enum: WECHAT_THEMES, description: 'Typography theme' },
      color: { type: 'string', description: 'Primary color (e.g. blue, green, #07c160)' },
      title: { type: 'string', description: 'Optional title override' },
      author: { type: 'string', description: 'Optional author override' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args) {
      try {
        let mdContent = args.markdown;
        if (typeof mdContent === 'string' && fs.existsSync(mdContent)) {
          mdContent = fs.readFileSync(mdContent, 'utf-8');
        }
        const { formatMarkdownToWechat } = await import('./wechat-formatter.mjs');
        const formatted = await formatMarkdownToWechat(mdContent, {
          theme: args.theme || 'default',
          color: args.color,
          title: args.title,
          author: args.author
        });
        const out = `Title: ${formatted.title}\nAuthor: ${formatted.author || '(none)'}\nSummary: ${formatted.summary}\nHTML Length: ${formatted.html.length} chars\n\nPreview HTML (first 500 chars):\n${formatted.html.slice(0, 500)}...`;
        return { text: out };
      } catch (err) {
        return { text: `Error: Markdown 排版失败: ${err.message}` };
      }
    }
  }));

  // 12. WeChat Article Draft Publisher (`wechat_post_draft`)
  ctx.tools.register(defineTool({
    name: 'wechat_post_draft',
    description: 'Automatically publish or save a Markdown article to WeChat Official Account (微信公众号) draft box via ArkWeb browser automation.',
    parameters: {
      markdown: { type: 'string', description: 'Markdown text content or local file path to publish', required: true },
      title: { type: 'string', description: 'Optional article title override' },
      author: { type: 'string', description: 'Optional author name override' },
      summary: { type: 'string', description: 'Optional summary / description override' },
      theme: { type: 'string', enum: WECHAT_THEMES, description: 'Typography theme (default "default")' },
      color: { type: 'string', description: 'Primary theme color preset or hex' },
      saveDraft: { type: 'boolean', description: 'Whether to click save draft automatically (default true)' }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      try {
        notifyShowBrowserOverlay(exec?.signal);
        let mdContent = args.markdown;
        if (typeof mdContent === 'string' && fs.existsSync(mdContent)) {
          mdContent = fs.readFileSync(mdContent, 'utf-8');
        }
        const poster = await getWeChatPoster();
        const res = await poster.publishMarkdown(mdContent, {
          title: args.title,
          author: args.author,
          summary: args.summary,
          theme: args.theme || 'default',
          color: args.color,
          saveDraft: args.saveDraft !== false
        });

        if (res.status === 'need_login') {
          return {
            text: `⚠️ 微信公众号尚未登录！\n\n${res.message}\n已解析文章标题: ${res.title}\n摘要: ${res.summary}\n\n👉 提示：请在真机屏幕右侧浏览器中扫码登录微信公众号，登录完成后再次调用此命令即可直接保存草稿！`
          };
        }

        return {
          text: `✅ 微信公众号草稿创建成功！\n\n标题: ${res.title}\n作者: ${res.author || '(未设置)'}\n摘要: ${res.summary}\n保存状态: ${res.saveResult}${res.appmsgid ? '\nDraft ID: ' + res.appmsgid : ''}`
        };
      } catch (err) {
        return { text: `Error: 微信公众号草稿自动化失败: ${err.message}` };
      }
    }
  }));

  // 13. UI Automation Trajectory Inspector & Skill Saver (`ui_skill_save`)
  ctx.tools.register(defineTool({
    name: 'ui_skill_save',
    description: 'Inspect sanitized HarmonyOS UI automation action trajectory (with typed inputs redacted) or save a verified 5-section UI automation SKILL.md directly into DSH native skills directory (.dsh/skills) for immediate reuse.',
    parameters: {
      mode: {
        type: 'string',
        enum: ['inspect_trace', 'save'],
        description: 'Operation mode: "inspect_trace" returns recent sanitized ui actions (bundle, pagePath, target, effect); "save" validates and writes SKILL.md (default: "save").'
      },
      name: { type: 'string', description: 'Kebab-case skill name (e.g. "wechat-group-summary"). Required when mode="save".' },
      description: { type: 'string', description: 'One-sentence description of when to use this skill. Required when mode="save".' },
      markdown: {
        type: 'string',
        description: 'Structured skill body containing the 5 sections: 入口, 步骤, 容易出错的地方, 怎样算办成, 什么时候停下交给用户. Use placeholders like <联系人> instead of literal typed text.'
      },
      status: {
        type: 'string',
        enum: ['trial', 'active'],
        description: 'Lifecycle maturity of the saved skill (default: "trial").'
      },
      apps: {
        type: 'array',
        description: 'Optional HarmonyOS bundle names used by this skill (e.g. ["com.tencent.wechat"]).',
        items: { type: 'string' }
      }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args) {
      const mode = String(args?.mode || 'save').trim();
      if (mode === 'inspect_trace') {
        if (uiTraceBuffer.length === 0) {
          return { text: 'No UI automation steps recorded in this session yet.' };
        }
        const lines = [`Sanitized UI Trajectory (${uiTraceBuffer.length} steps, typed inputs redacted):`];
        for (let i = 0; i < uiTraceBuffer.length; i++) {
          const item = uiTraceBuffer[i];
          const pageSuffix = item.pagePath ? ` page=${item.pagePath}` : '';
          const effSuffix = item.effect ? ` -> ${item.effect}` : '';
          const status = item.ok ? 'OK' : 'FAIL';
          lines.push(`${i + 1}. [${status}] app=${item.bundleName}${pageSuffix} | ${item.action} ${item.target}${effSuffix}`);
        }
        return { text: lines.join('\n') };
      }

      if (mode !== 'save') {
        return { text: `Error: Unknown ui_skill_save mode "${mode}". Use "inspect_trace" or "save".` };
      }

      const validation = validateUiSkillDraft(args?.name, args?.description, args?.markdown);
      if (!validation.ok) {
        return { text: `Error: ${validation.error}` };
      }

      const status = args?.status === 'active' ? 'active' : 'trial';
      const appsList = Array.isArray(args?.apps)
        ? args.apps.map((a) => String(a || '').trim()).filter((a) => a.length > 0)
        : [];
      const metadataLines = [
        'metadata:',
        `  status: ${JSON.stringify(status)}`,
        '  source: "ui-automation"'
      ];
      if (appsList.length > 0) {
        metadataLines.push('  apps:');
        for (const appPkg of appsList) {
          metadataLines.push(`    - ${JSON.stringify(appPkg)}`);
        }
      }

      const skillDoc = [
        '---',
        `name: ${JSON.stringify(validation.name)}`,
        `description: ${JSON.stringify(validation.description)}`,
        ...metadataLines,
        '---',
        '',
        validation.markdown,
        ''
      ].join('\n');

      const skillsRoot = resolveDshSkillsDir();
      const targetDir = path.join(skillsRoot, validation.name);
      const targetPath = path.join(targetDir, 'SKILL.md');
      await fsp.mkdir(targetDir, { recursive: true });
      await fsp.writeFile(targetPath, skillDoc, 'utf-8');

      return {
        text: `Saved UI automation skill "${validation.name}" (status=${status}) to ${targetPath}. It is now discoverable via the DSH skill catalog and /${validation.name}.`
      };
    }
  }));

  // 14. Unified HarmonyOS Native Kit Service Gateway (`hmos_service`)
  // Single compact gateway tool for all HarmonyOS Kit services (calendar, files, torch, device, location, notify)
  const ALLOWED_HMOS_SERVICES = new Set(['calendar', 'files', 'torch', 'device', 'location', 'notify']);
  const HMOS_SERVICE_HELP = {
    notify: {
      service: 'notify',
      summary: 'HarmonyOS local system banner notifications (isolated from background keep-alive notifications).',
      actions: {
        send: {
          required: 'title (string) and/or text (string; aliases: content/message/body)',
          optional: 'additional_text (string), id (integer >= 50000), slot_type ("service"|"social"|"content"|"customer")',
          example: { service: 'notify', action: 'send', params: { title: '任务完成', text: '文件已整理完毕' } }
        },
        list: { required: 'none', example: { service: 'notify', action: 'list', params: {} } },
        cancel: { required: 'id (integer >= 50000)', example: { service: 'notify', action: 'cancel', params: { id: 50000 } } },
        cancel_all: { required: 'none (only cancels Swai agent notifications, preserves keep-alive)', example: { service: 'notify', action: 'cancel_all', params: {} } }
      }
    },
    device: {
      service: 'device',
      summary: 'Device/battery/network/audio/power status, clipboard write, haptic vibration, and app window display controls.',
      actions: {
        status: { required: 'none', example: { service: 'device', action: 'status', params: {} } },
        battery: { required: 'none', example: { service: 'device', action: 'battery', params: {} } },
        network: { required: 'none', example: { service: 'device', action: 'network', params: {} } },
        clipboard_set: { required: 'text (non-empty string)', optional: 'mime_type ("plain"|"html"|"uri")', example: { service: 'device', action: 'clipboard_set', params: { text: '已复制的文本' } } },
        vibrate: { required: 'none (default 200ms)', optional: 'duration_ms (10-5000), usage ("notification"|"alarm"|"ring"|"touch"|"media"), preset_id (string), count (1-10)', example: { service: 'device', action: 'vibrate', params: { duration_ms: 300, usage: 'notification' } } },
        stop_vibrate: { required: 'none', example: { service: 'device', action: 'stop_vibrate', params: {} } },
        keep_screen_on: { required: 'enabled (boolean)', example: { service: 'device', action: 'keep_screen_on', params: { enabled: true } } },
        window_brightness: { required: 'brightness (number 0.0..1.0, or -1 to follow system)', example: { service: 'device', action: 'window_brightness', params: { brightness: 0.8 } } }
      }
    },
    location: {
      service: 'location',
      summary: 'One-shot device location (current/last) and forward/reverse geocoding.',
      actions: {
        status: { required: 'none', example: { service: 'location', action: 'status', params: {} } },
        current: { required: 'none', optional: 'priority ("fast"|"accuracy", default "fast"), timeout_ms (3000-30000, default 10000), include_address (boolean, default true), locale (default "zh_CN")', example: { service: 'location', action: 'current', params: { priority: 'fast', include_address: true } } },
        last: { required: 'none', optional: 'include_address (boolean, default true), locale (default "zh_CN")', example: { service: 'location', action: 'last', params: { include_address: true } } },
        reverse_geocode: { required: 'latitude (-90..90), longitude (-180..180)', optional: 'max_items (1-10), locale', example: { service: 'location', action: 'reverse_geocode', params: { latitude: 39.9087, longitude: 116.3975 } } },
        geocode: { required: 'address (non-empty string)', optional: 'max_items (1-10), locale, country (e.g. "CN")', example: { service: 'location', action: 'geocode', params: { address: '北京天安门' } } }
      }
    },
    torch: {
      service: 'torch',
      summary: 'Device rear flashlight / torch control via Camera Kit (no camera permission needed).',
      actions: {
        status: { required: 'none', example: { service: 'torch', action: 'status', params: {} } },
        on: { required: 'none', example: { service: 'torch', action: 'on', params: {} } },
        off: { required: 'none', example: { service: 'torch', action: 'off', params: {} } },
        toggle: { required: 'none', example: { service: 'torch', action: 'toggle', params: {} } },
        auto: { required: 'none', example: { service: 'torch', action: 'auto', params: {} } },
        set: { required: 'mode ("on"|"off"|"auto")', example: { service: 'torch', action: 'set', params: { mode: 'on' } } }
      }
    },
    calendar: {
      service: 'calendar',
      summary: 'System Calendar accounts & events CRUD (load skill `hmos-calendar` for full schema).',
      actions: {
        list_calendars: { required: 'none' },
        query_events: { optional: 'start_time, end_time, title, event_ids, calendar_id, expand_recurring' },
        add_event: { required: 'title, start_time', optional: 'end_time, is_all_day, description, location, reminder_minutes, recurrence' },
        update_event: { required: 'event_id', optional: 'title, start_time, end_time, description, location, reminder_minutes' },
        delete_event: { required: 'event_id or event_ids' }
      }
    },
    files: {
      service: 'files',
      summary: 'System File Manager (Download/<bundle>/) & Gallery bridge (load skill `hmos-files` for full schema).',
      actions: {
        get_public_dir: { required: 'none' },
        list_files: { optional: 'path' },
        write_text: { required: 'path, content', optional: 'append' },
        export_file: { required: 'source_path', optional: 'dest_path' },
        save_to_gallery: { required: 'source_path or paths' },
        pick_files: { optional: 'mode, max_count, suffixes' }
      }
    }
  };

  ctx.tools.register(defineTool({
    name: 'hmos_service',
    description: [
      'Unified gateway for HarmonyOS native system Kit services ("calendar", "files", "torch", "device", "location", "notify"). Pass action="help" on any service to retrieve its complete JSON parameter schema & examples.',
      'Key notify params: send { title, text, additional_text?, slot_type? }; list {}; cancel { id (>=50000) }; cancel_all {}.',
      'Key device params: status/battery/network {}; clipboard_set { text, mime_type? }; vibrate { duration_ms? (10-5000), usage?, preset_id?, count? }; keep_screen_on { enabled }; window_brightness { brightness (0..1 or -1) }.',
      'Key location params: status/last {}; current { priority? ("fast"|"accuracy"), timeout_ms?, include_address? }; reverse_geocode { latitude, longitude }; geocode { address }.',
      'Key torch params: on/off/toggle/auto/status {}; set { mode ("on"|"off"|"auto") }.'
    ].join(' '),
    parameters: {
      service: {
        type: 'string',
        description: 'Target HarmonyOS native service name ("calendar", "files", "torch", "device", "location", or "notify")',
        required: true
      },
      action: {
        type: 'string',
        description: 'Action name for the service, or "help" to get exact parameter schemas & examples for that service.',
        required: true
      },
      params: {
        type: 'object',
        additionalProperties: true,
        description: 'Action-specific JSON object arguments (e.g. notify.send: { title: "完成", text: "详情" }; device.clipboard_set: { text: "..." }; location.reverse_geocode: { latitude: 39.9, longitude: 116.4 }; torch.set: { mode: "on" }).'
      }
    },
    output: {
      schema: TEXT_OUTPUT_SCHEMA,
      render: renderTextOutput
    },
    async execute(args, exec) {
      const service = String(args?.service || '').trim().toLowerCase();
      const action = String(args?.action || '').trim();
      if (!service) {
        return { text: 'Error: Missing required parameter "service".' };
      }
      if (!ALLOWED_HMOS_SERVICES.has(service)) {
        return {
          text: `Error: Unsupported hmos_service "${service}". Available services: ${Array.from(ALLOWED_HMOS_SERVICES).join(', ')}.`
        };
      }
      if (!action) {
        return { text: 'Error: Missing required parameter "action". Use action="help" to view available actions and parameter schemas.' };
      }
      if (action.toLowerCase() === 'help' || action.toLowerCase() === 'schema') {
        const doc = HMOS_SERVICE_HELP[service];
        return { text: JSON.stringify(doc || { service, error: 'No schema doc available' }, null, 2) };
      }
      let extraParams = {};
      if (typeof args?.params === 'string' && args.params.trim().length > 0) {
        try {
          const parsed = JSON.parse(args.params);
          if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
            extraParams = parsed;
          } else {
            return { text: 'Error: Parameter "params" JSON string must decode to a JSON object.' };
          }
        } catch (parseErr) {
          return { text: `Error: Invalid JSON string in "params": ${parseErr?.message || String(parseErr)}` };
        }
      } else if (args?.params && typeof args.params === 'object' && !Array.isArray(args.params)) {
        extraParams = args.params;
      }
      const payload = { ...extraParams, action };
      let timeoutMs = 30000;
      if (service === 'files' && ['save_to_gallery', 'save_as', 'pick_files', 'get_public_dir'].includes(action)) {
        timeoutMs = 90000;
      } else if (service === 'torch' || service === 'device') {
        timeoutMs = 10000;
      } else if (service === 'location') {
        timeoutMs = 35000;
      } else if (service === 'notify') {
        timeoutMs = 15000;
      }
      const res = await dispatchSwaiTool(service, payload, timeoutMs, { signal: exec?.signal });
      return {
        text: res.ok
          ? (res.output || 'Success')
          : `Error: ${res.error || `Native service "${service}" failed`} (Tip: call hmos_service({ service: "${service}", action: "help" }) for exact parameter schemas)`
      };
    }
  }));

  // 15. Background Thinking Capsule lifecycle hooks (DSH Cordis agent events -> Swai host)
  if (typeof ctx?.on === 'function') {
    const activeAgents = new Set();
    const latestReplyByAgent = new Map();
    const latestErrorByAgent = new Map();
    let lastThinkingEmitMs = 0;
    // LLM requests sent but not yet settled by an assistant-stream 'end' frame. Reasoning
    // models can stream nothing for tens of seconds after 'agent/request', so the request
    // itself is the reliable "model is thinking" signal, not the absence of output.
    let requestsInFlight = 0;

    const emitCapsuleEvent = (event) => {
      dispatchSwaiTool('swai_capsule_event', { event }, 2000).catch(() => {});
    };

    const endRequest = () => {
      requestsInFlight = Math.max(0, requestsInFlight - 1);
      if (requestsInFlight === 0) {
        emitCapsuleEvent('thinking_end');
      }
    };

    const endAllRequests = () => {
      if (requestsInFlight === 0) return;
      requestsInFlight = 0;
      emitCapsuleEvent('thinking_end');
    };

    const extractReplyText = (chunk) => {
      if (!chunk) return '';
      if (typeof chunk === 'string') return chunk;
      if (typeof chunk === 'object') {
        const ctype = String(chunk.type || '').toLowerCase();
        if (ctype.includes('reason') || ctype.includes('thinking') || ctype.includes('tool')) {
          return '';
        }
        if (typeof chunk.text === 'string') return chunk.text;
        if (typeof chunk.delta === 'string') return chunk.delta;
        if (typeof chunk.content === 'string') return chunk.content;
      }
      return '';
    };

    const sanitizeSummary = (raw) => {
      if (!raw || typeof raw !== 'string') return '';
      const oneLine = raw
        .replace(/```[\s\S]*?```/g, ' ')
        .replace(/[*_`#>]+/g, '')
        .replace(/\s+/g, ' ')
        .trim();
      return oneLine.length > 32 ? `${oneLine.slice(0, 32)}…` : oneLine;
    };

    try {
      ctx.on('agent/status', (payload) => {
        try {
          const agentId = String(payload?.agent?.id || payload?.agentId || 'default');
          const status = String(payload?.status || '');
          if (status === 'running') {
            activeAgents.add(agentId);
            latestErrorByAgent.delete(agentId);
            latestReplyByAgent.set(agentId, '');
            dispatchSwaiTool('swai_capsule_event', { event: 'turn_start' }, 2000).catch(() => {});
          } else if (status === 'idle') {
            activeAgents.delete(agentId);
            if (activeAgents.size === 0) {
              endAllRequests();
              const errMsg = latestErrorByAgent.get(agentId) || '';
              latestErrorByAgent.delete(agentId);
              const summary = sanitizeSummary(latestReplyByAgent.get(agentId) || '');
              latestReplyByAgent.delete(agentId);
              dispatchSwaiTool(
                'swai_capsule_event',
                {
                  event: errMsg ? 'turn_error' : 'turn_done',
                  summary,
                  error: errMsg
                },
                2000
              ).catch(() => {});
            }
          }
        } catch (_) {}
      }, { global: true });

      ctx.on('agent/error', (payload) => {
        try {
          const agentId = String(payload?.agent?.id || payload?.agentId || 'default');
          const rawErr = payload?.error?.message || payload?.error || '任务执行出错';
          const shortErr = String(rawErr).replace(/\s+/g, ' ').trim().slice(0, 48);
          latestErrorByAgent.set(agentId, shortErr);
          endAllRequests();
          dispatchSwaiTool('swai_capsule_event', { event: 'turn_error', error: shortErr }, 2000).catch(() => {});
        } catch (_) {}
      }, { global: true });

      // 'agent/request' and 'agent/request-error' are cordis *waterfall* hooks, not
      // notifications: each listener is called as (value, next) and MUST `return next()`
      // to hand control to the rest of the chain. A listener that returns undefined
      // vetoes every later handler and its return value becomes the waterfall result, which
      // made the loop read `proposedConfig.provider` of undefined on every turn.
      ctx.on('agent/request-error', (_payload, next) => {
        try {
          endAllRequests();
        } catch (_) {}
        return typeof next === 'function' ? next() : undefined;
      }, { global: true });

      ctx.on('agent/request', (payload, next) => {
        try {
          requestsInFlight += 1;
          lastThinkingEmitMs = Date.now();
          emitCapsuleEvent('thinking');
        } catch (_) {}
        return typeof next === 'function' ? next() : payload;
      }, { global: true });

      ctx.on('agent/assistant-stream', (payload) => {
        try {
          const agentId = String(payload?.agent?.id || payload?.agentId || 'default');
          const frame = payload?.frame;
          if (!frame) return;
          if (frame.type === 'end') {
            endRequest();
            return;
          }
          if (frame.type === 'start') {
            latestReplyByAgent.set(agentId, '');
          } else if (frame.type === 'chunk') {
            const delta = extractReplyText(frame.chunk);
            if (delta.length > 0) {
              const prev = latestReplyByAgent.get(agentId) || '';
              if (prev.length < 240) {
                latestReplyByAgent.set(agentId, (prev + delta).slice(0, 240));
              }
            }
          } else {
            return;
          }
          // Re-assert "思考中" on stream start/chunk (throttled) so the capsule label
          // reflects live output; the request/end pair above owns the idle-done timer.
          const now = Date.now();
          if (now - lastThinkingEmitMs >= 1500) {
            lastThinkingEmitMs = now;
            emitCapsuleEvent('thinking');
          }
        } catch (_) {}
      }, { global: true });
    } catch (_) {
      // Ignore if host Cordis instance restricts global subscriptions
    }
  }
}
