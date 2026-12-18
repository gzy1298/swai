#!/usr/bin/env node
/**
 * Contract, integration, and startup-benchmark tests for DSH bridge tools:
 * - swai-tools.mjs (schema validation via real @deepseek-ai/dsh-tools, 14 tools incl. hmos_service gateway, capture_screen, lazy loading)
 * - bridge-client.mjs (AbortController -> POST /v1/tool/cancel)
 * - removal of deprecated local swai-mcp-server.mjs / piha-mcp-server.mjs from runtime bundle
 * - Real `node --jitless @deepseek-ai/dsh web` boot benchmark:
 *   baseline (unoptimized plugins, no compile cache) vs optimized cold vs optimized warm NODE_COMPILE_CACHE
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');
const ZIP_PATH = path.join(REPO_ROOT, 'entry/src/main/resources/rawfile/dsh-runtime.zip');
const BRIDGE_DIR = path.join(REPO_ROOT, 'entry/src/main/resources/rawfile/dsh_bridge');

// 1x1 valid JPEG bytes for mock capture_screen
const TINY_JPEG = Buffer.from([
  0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01,
  0x01, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00, 0xff, 0xdb, 0x00, 0x43,
  0x00, 0x03, 0x02, 0x02, 0x03, 0x02, 0x02, 0x03, 0x03, 0x03, 0x03, 0x04,
  0x03, 0x03, 0x04, 0x05, 0x08, 0x05, 0x05, 0x04, 0x04, 0x05, 0x0a, 0x07,
  0x07, 0x06, 0x08, 0x0c, 0x0a, 0x0c, 0x0c, 0x0b, 0x0a, 0x0b, 0x0b, 0x0d,
  0x0e, 0x12, 0x10, 0x0d, 0x0e, 0x11, 0x0e, 0x0b, 0x0b, 0x10, 0x16, 0x10,
  0x11, 0x13, 0x14, 0x15, 0x15, 0x15, 0x0c, 0x0f, 0x17, 0x18, 0x16, 0x14,
  0x18, 0x12, 0x14, 0x15, 0x14, 0xff, 0xc0, 0x00, 0x0b, 0x08, 0x00, 0x01,
  0x00, 0x01, 0x01, 0x01, 0x11, 0x00, 0xff, 0xc4, 0x00, 0x14, 0x00, 0x01,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x09, 0xff, 0xc4, 0x00, 0x14, 0x10, 0x01, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3f, 0x00,
  0xd2, 0xcf, 0x20, 0xff, 0xd9
]);

async function bootRealDshWeb({ staging, dshHome, compileCacheDir, patchContent, label }) {
  fs.mkdirSync(dshHome, { recursive: true });
  fs.writeFileSync(path.join(dshHome, 'cordis.patch.yml'), patchContent, 'utf8');
  if (compileCacheDir) {
    fs.mkdirSync(compileCacheDir, { recursive: true });
  }

  const preloadPath = path.join(staging, 'test-preload.cjs');
  if (!fs.existsSync(preloadPath)) {
    fs.writeFileSync(preloadPath, `
const Module = require('module');
const origRequire = Module.prototype.require;
Module.prototype.require = function(id) {
  if (id === 'node-addon-require-builtin') {
    return {
      requireBuiltin(mid) {
        try { return origRequire.call(this, mid); } catch (e) {
          return origRequire.call(this, mid.startsWith('internal/') ? mid : 'internal/' + mid);
        }
      },
      isAllowedInternalId() { return true; },
      getBindingInfo() { return { backend: 'native-internal', abi: 'v24' }; }
    };
  }
  return origRequire.apply(this, arguments);
};
const origOut = process.stdout.write.bind(process.stdout);
let flushed = false;
process.stdout.write = function(chunk, ...rest) {
  const s = typeof chunk === 'string' ? chunk : chunk.toString();
  if (!flushed && /http:\\/\\/127\\.0\\.0\\.1:\\d+\\/\\?token=/.test(s)) {
    flushed = true;
    if (process.env.NODE_COMPILE_CACHE && typeof Module.flushCompileCache === 'function') {
      try { Module.flushCompileCache(); } catch (_e) {}
    }
  }
  return origOut(chunk, ...rest);
};
`, 'utf8');
  }

  const binJs = path.join(staging, 'node_modules/@deepseek-ai/dsh/lib/bin.js');
  const env = {
    ...process.env,
    HOME: path.dirname(dshHome),
    DSH_HOME: dshHome,
    NODE_PATH: path.join(staging, 'node_modules')
  };
  if (compileCacheDir) {
    env.NODE_COMPILE_CACHE = compileCacheDir;
  } else {
    delete env.NODE_COMPILE_CACHE;
  }

  const startMs = Date.now();
  const child = spawn(
    process.execPath,
    ['--jitless', '--expose-internals', '-r', preloadPath, binJs, 'web', '--host', '127.0.0.1', '--port', '0', '--no-open'],
    { cwd: staging, env, stdio: ['ignore', 'pipe', 'pipe'] }
  );

  let stdout = '';
  let stderr = '';
  const url = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(new Error(`[${label}] DSH web boot timed out after 30s.\nstdout:\n${stdout}\nstderr:\n${stderr}`));
    }, 30000);

    const checkReady = () => {
      const m = /http:\/\/127\.0\.0\.1:(\d+)\/\?token=([A-Za-z0-9_-]+)/.exec(stdout);
      if (m) {
        clearTimeout(timer);
        resolve({ baseUrl: `http://127.0.0.1:${m[1]}`, fullUrl: m[0] });
      }
    };

    child.stdout.on('data', (chunk) => {
      stdout += chunk.toString();
      checkReady();
    });
    child.stderr.on('data', (chunk) => {
      stderr += chunk.toString();
    });
    child.on('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`[${label}] DSH exited early with code ${code}.\nstdout:\n${stdout}\nstderr:\n${stderr}`));
    });
  });

  const bootMs = Date.now() - startMs;

  // Verify direct GET / returns HTTP 200 (SWAI_AUTH_BYPASS applied)
  const statusCode = await new Promise((resolve, reject) => {
    const req = http.get(`${url.baseUrl}/`, (res) => {
      res.resume();
      resolve(res.statusCode);
    });
    req.on('error', reject);
  });

  child.kill('SIGTERM');
  await new Promise((resolve) => {
    const t = setTimeout(() => {
      child.kill('SIGKILL');
      resolve();
    }, 3000);
    child.on('exit', () => {
      clearTimeout(t);
      resolve();
    });
  });

  return { bootMs, statusCode, stderr, stdout, url };
}

async function runTests() {
  const staging = fs.mkdtempSync(path.join(os.tmpdir(), 'swai-dsh-test-'));
  let mockServer = null;

  try {
    // Extract full runtime zip for contract tests + real DSH boot test
    execFileSync('unzip', ['-q', ZIP_PATH, '-d', staging], { stdio: 'inherit' });

    // Start mock tool bridge HTTP server
    const receivedExecute = [];
    const receivedCancel = [];
    let holdExecuteResolve = null;

    mockServer = http.createServer((req, res) => {
      let body = '';
      req.on('data', (c) => { body += c; });
      req.on('end', () => {
        const parsed = body ? JSON.parse(body) : {};
        if (req.url === '/v1/tool/cancel') {
          receivedCancel.push(parsed);
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: true, cancelled: true }));
          if (holdExecuteResolve) {
            holdExecuteResolve();
            holdExecuteResolve = null;
          }
          return;
        }
        if (req.url === '/v1/tool/execute') {
          receivedExecute.push(parsed);
          if (parsed.tool === 'ui' && parsed.args?.action === 'hang_test') {
            new Promise((resolve) => {
              holdExecuteResolve = resolve;
            }).then(() => {
              if (!res.writableEnded) {
                res.writeHead(200, { 'Content-Type': 'application/json' });
                res.end(JSON.stringify({ ok: false, output: '', error: 'cancelled', exitCode: -1 }));
              }
            });
            return;
          }
          if (parsed.tool === 'bash' && typeof parsed.args?.command === 'string' && parsed.args.command.includes('snapshot_display')) {
            const m = /cp '[^']+' '([^']+)'/.exec(parsed.args.command) ||
              /snapshot_display -f '([^']+)'/.exec(parsed.args.command);
            if (m && m[1]) {
              fs.mkdirSync(path.dirname(m[1]), { recursive: true });
              fs.writeFileSync(m[1], TINY_JPEG);
            }
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ ok: true, output: '', exitCode: 0 }));
            return;
          }
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: true, output: `mock-ok:${parsed.tool}`, exitCode: 0 }));
          return;
        }
        res.writeHead(404);
        res.end();
      });
    });

    await new Promise((resolve) => mockServer.listen(0, '127.0.0.1', resolve));
    const port = mockServer.address().port;
    process.env.SWAI_TOOL_BRIDGE_PORT = String(port);
    process.env.TMPDIR = path.join(staging, 'tmp');
    fs.mkdirSync(process.env.TMPDIR, { recursive: true });

    // 1. Load bridge/swai-tools.mjs (which imports real @deepseek-ai/dsh-tools defineTool)
    const swaiToolsMod = await import(pathToFileURL(path.join(staging, 'bridge/swai-tools.mjs')).href);

    // Verify swai-jev.mjs matches zipped bridge, registers only jev_decide (no ui_auto hijack)
    assert.equal(
      fs.readFileSync(path.join(BRIDGE_DIR, 'swai-jev.mjs'), 'utf8'),
      fs.readFileSync(path.join(staging, 'bridge/swai-jev.mjs'), 'utf8'),
      'dsh-runtime.zip bridge/swai-jev.mjs should match source'
    );
    const swaiJevMod = await import(pathToFileURL(path.join(staging, 'bridge/swai-jev.mjs')).href);
    const jevTools = new Map();
    const disposeHooks = [];
    swaiJevMod.apply({
      tools: {
        register(def) {
          jevTools.set(def.name, def);
          return () => jevTools.delete(def.name);
        }
      },
      on(evt, cb) {
        if (evt === 'dispose') disposeHooks.push(cb);
      }
    }, { enabled: false });
    assert.deepEqual([...jevTools.keys()], ['jev_decide'], 'swai-jev should only register jev_decide helper (no ui_auto)');
    assert.equal(globalThis.__SWAI_JEV_ACTIVE__, false, 'swai-jev must not hijack main UI routing');

    // Verify local fast-judge proxy binds on 127.0.0.1 with ephemeral token auth
    await new Promise((r) => setTimeout(r, 40));
    assert.ok(process.env.SWAI_JEV_LOCAL_URL?.startsWith('http://127.0.0.1:'), 'swai-jev should expose loopback proxy URL');
    assert.ok(process.env.SWAI_JEV_LOCAL_TOKEN?.length >= 16, 'swai-jev should set ephemeral proxy token');
    const badTokResp = await fetch(process.env.SWAI_JEV_LOCAL_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Swai-Token': 'wrong' },
      body: '{}'
    });
    assert.equal(badTokResp.status, 403, 'fast-judge proxy must reject invalid token');
    const disabledResp = await fetch(process.env.SWAI_JEV_LOCAL_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Swai-Token': process.env.SWAI_JEV_LOCAL_TOKEN },
      body: JSON.stringify({ state_text: 'test', questions: {} })
    });
    const disabledJson = await disabledResp.json();
    assert.equal(disabledJson.ok, false);
    assert.equal(disabledJson.reason, 'jev_disabled');
    for (const cb of disposeHooks) cb();

    // Verify OpenRouter /v1/decisions support & explicit LTSafe jev-1.16.0 version pinning
    assert.equal(swaiJevMod.detectProvider('auto', 'https://openrouter.ai/api/v1/decisions'), 'openrouter');
    assert.equal(swaiJevMod.detectProvider('auto', 'https://api.typesafe.ai/v1/decisions'), 'typesafe');
    const prevSwaiJevProvider = process.env.SWAI_JEV_PROVIDER;
    const prevOrKey = process.env.OPENROUTER_API_KEY;
    try {
      process.env.SWAI_JEV_PROVIDER = 'openrouter';
      process.env.OPENROUTER_API_KEY = 'sk-or-test-key';
      const orCfg = swaiJevMod.resolveRuntimeConfig({ enabled: true, model: 'jev-latest' });
      assert.equal(orCfg.provider, 'openrouter');
      assert.equal(orCfg.baseUrl, 'https://openrouter.ai/api/v1/decisions');
      assert.equal(orCfg.model, 'typesafe/jev-1.16.0', 'must pin jev-latest to LTSafe jev-1.16.0');
      assert.equal(orCfg.apiKey, 'sk-or-test-key');

      const orReq = swaiJevMod.buildSystemOneRequest({
        baseUrl: '',
        provider: 'openrouter',
        apiKey: 'sk-or-test-key',
        model: 'jev-latest',
        stateText: 'Home screen',
        questions: { q: { type: 'noul', instructions: 'risk?' } }
      });
      assert.equal(orReq.url, 'https://openrouter.ai/api/v1/decisions');
      assert.equal(orReq.body.model, 'typesafe/jev-1.16.0');
      assert.equal(orReq.headers.Authorization, 'Bearer sk-or-test-key');
      assert.equal(orReq.headers['ark-beta-systemone-api'], undefined);
      assert.equal(orReq.headers['TypeSafe-Danger-Zone-Images'], undefined);

      const tsCfg = swaiJevMod.resolveRuntimeConfig({
        enabled: true,
        provider: 'typesafe',
        baseUrl: 'https://api.typesafe.ai/v1/decisions',
        model: 'jev-latest'
      });
      assert.equal(tsCfg.model, 'jev-1.16.0', 'typesafe must pin jev-latest to LTSafe jev-1.16.0');
    } finally {
      if (prevSwaiJevProvider === undefined) delete process.env.SWAI_JEV_PROVIDER;
      else process.env.SWAI_JEV_PROVIDER = prevSwaiJevProvider;
      if (prevOrKey === undefined) delete process.env.OPENROUTER_API_KEY;
      else process.env.OPENROUTER_API_KEY = prevOrKey;
    }

    // Verify source bridge matches zipped bridge
    assert.equal(
      fs.readFileSync(path.join(BRIDGE_DIR, 'swai-tools.mjs'), 'utf8'),
      fs.readFileSync(path.join(staging, 'bridge/swai-tools.mjs'), 'utf8'),
      'dsh-runtime.zip bridge/swai-tools.mjs should match source'
    );
    assert.equal(
      fs.readFileSync(path.join(BRIDGE_DIR, 'swai-host.patch.json'), 'utf8'),
      fs.readFileSync(path.join(staging, 'bridge/swai-host.patch.json'), 'utf8'),
      'dsh-runtime.zip bridge/swai-host.patch.json should match source'
    );
    assert.equal(
      fs.existsSync(path.join(staging, 'bridge/swai-subprocess.mjs')),
      false,
      'swai-subprocess.mjs should be removed from zip'
    );
    assert.equal(
      fs.existsSync(path.join(staging, 'bridge/swai-mcp-server.mjs')),
      false,
      'deprecated swai-mcp-server.mjs should be removed from zip'
    );
    assert.equal(
      fs.existsSync(path.join(staging, 'bridge/piha-mcp-server.mjs')),
      false,
      'deprecated piha-mcp-server.mjs should be removed from zip'
    );

    const registered = new Map();
    const promptSections = [];
    let currentModalities = ['text', 'image'];

    const mockCtx = {
      tools: {
        register(def) {
          assert.equal(def.parameters.type, 'object');
          assert.equal(typeof def.output.render, 'function');
          registered.set(def.name, def);
          return () => registered.delete(def.name);
        }
      },
      systemPrompt: {
        section(sec) {
          promptSections.push(sec);
        }
      },
      get(serviceName) {
        if (serviceName === 'llm') {
          return {
            async resolveModelInfo() {
              return { inputModalities: currentModalities };
            }
          };
        }
        if (serviceName === 'attachments') {
          return {
            async saveImage({ data, mediaType, name }) {
              return {
                attachmentId: 'att-mock-1',
                mediaType,
                bytes: data.length,
                width: 1,
                height: 1,
                name
              };
            }
          };
        }
        return undefined;
      }
    };

    swaiToolsMod.apply(mockCtx);

    // Verify exact 16 registered tools (5 native incl. ui_fast_act + 7 browser_* incl. browser_act + 2 wechat_* + ui_skill_save + hmos_service)
    assert.deepEqual(
      [...registered.keys()].sort(),
      [
        'browser_act',
        'browser_click',
        'browser_evaluate',
        'browser_extract_text',
        'browser_navigate',
        'browser_snapshot',
        'browser_type',
        'capture_screen',
        'hmos_service',
        'offline_code',
        'remote_bash',
        'ui',
        'ui_fast_act',
        'ui_skill_save',
        'wechat_post_draft',
        'wechat_render_article'
      ],
      'swai-tools should register exactly 16 unified tools'
    );
    assert.equal(promptSections.length, 1);
    assert.ok(promptSections[0].text().includes('browser_navigate'));
    assert.ok(promptSections[0].text().includes('browser_act'));
    assert.ok(promptSections[0].text().includes('ui_fast_act'));
    assert.ok(promptSections[0].text().includes('ui.act('));
    assert.ok(!promptSections[0].text().includes('mcp__swai__'));
    assert.ok(promptSections[0].text().includes('capture_screen'));
    assert.ok(promptSections[0].text().includes('run_sequence'));
    assert.ok(promptSections[0].text().includes('ui_skill_save'));
    assert.ok(promptSections[0].text().includes('hmos_service'));
    assert.ok(promptSections[0].text().includes('hmos-calendar'));
    assert.ok(promptSections[0].text().includes('hmos-files'));
    assert.ok(promptSections[0].text().includes('torch'));
    assert.ok(promptSections[0].text().includes('device'));
    assert.ok(promptSections[0].text().includes('location'));
    assert.ok(promptSections[0].text().includes('notify'));
    assert.ok(!promptSections[0].text().includes('hmos-reminder'));
    assert.ok(promptSections[0].text().includes('remote_bash({ action: "list" })'));

    // Verify ui schema updates
    const uiTool = registered.get('ui');
    for (const key of [
      'use_ocr', 'auto_send', 'clear_first', 'ability_name',
      'clone_index', 'auto_select_clone',
      'contains_text', 'clickable_only', 'include_all', 'limit', 'click_mode',
      'x1', 'y1', 'x2', 'y2', 'duration_ms', 'type',
      'until_text', 'timeout_ms', 'poll_ms', 'skip_feedback'
    ]) {
      assert.ok(key in uiTool.parameters.properties, `ui tool missing parameter: ${key}`);
    }
    assert.ok(!('anchor' in uiTool.parameters.properties), 'obsolete blind anchor parameter should be removed');
    for (const act of ['run_sequence', 'wait_for_ui', 'ocr', 'list_apps']) {
      assert.ok(uiTool.parameters.properties.action.enum.includes(act), `ui tool missing action: ${act}`);
    }
    assert.ok(!uiTool.parameters.properties.action.enum.includes('click_anchor'), 'obsolete click_anchor action should be removed');

    // Verify UI trajectory recording + strict input redaction + ui_skill_save validation/save
    process.env.DSH_HOME = path.join(staging, 'home-opt/.dsh');
    swaiToolsMod.clearSanitizedUiTrace();
    await uiTool.execute({ action: 'launch_app', bundle_name: 'com.tencent.wechat' }, {});
    await uiTool.execute({ action: 'input_text', text: 'SearchBox', content: 'MY_SECRET_MSG_12345', auto_send: true }, {});
    await uiTool.execute({
      action: 'run_sequence',
      bundle_name: 'com.tencent.wechat',
      steps: [
        { op: 'tap', target: '发现' },
        { op: 'type', target: '搜索', text: 'ANOTHER_SECRET_XYZ', auto_send: false }
      ]
    }, {});

    const trace = swaiToolsMod.getSanitizedUiTrace();
    assert.equal(trace.length, 3);
    assert.equal(trace[1].bundleName, 'unknown'); // mock server returned mock-ok:ui without Screen header
    assert.ok(trace[1].target.includes('<输入内容>'));
    assert.ok(!trace[1].target.includes('MY_SECRET_MSG_12345'), 'raw typed input must never appear in trace');
    assert.ok(trace[2].target.includes('type(搜索, <输入内容>)'));
    assert.ok(!trace[2].target.includes('ANOTHER_SECRET_XYZ'), 'raw run_sequence typed input must never appear in trace');

    const skillSaveTool = registered.get('ui_skill_save');
    const traceOut = await skillSaveTool.execute({ mode: 'inspect_trace' }, {});
    assert.ok(traceOut.text.includes('Sanitized UI Trajectory (3 steps'));
    assert.ok(!traceOut.text.includes('MY_SECRET_MSG_12345'));

    // Reject missing 5 sections
    const badSections = await skillSaveTool.execute({
      mode: 'save',
      name: 'wechat-bad-skill',
      description: 'Missing sections test skill',
      markdown: '## 入口\n只有一节是不够的，应该被校验逻辑拒绝。'
    }, {});
    assert.ok(badSections.text.startsWith('Error:'), 'missing required 5 sections should fail validation');

    // Reject literal 6-digit OTP / secrets
    const badSecret = await skillSaveTool.execute({
      mode: 'save',
      name: 'wechat-secret-skill',
      description: 'Contains sensitive code test',
      markdown: '## 入口\n微信\n## 步骤\n输入 123456\n## 容易出错的地方\n无\n## 怎样算办成\n完成\n## 什么时候停下交给用户\n付款前停下'
    }, {});
    assert.ok(badSecret.text.startsWith('Error:'), '6-digit numeric secret should be rejected');

    // Valid 5-section skill save into $DSH_HOME/skills/<name>/SKILL.md
    const validSave = await skillSaveTool.execute({
      mode: 'save',
      name: 'wechat-smoke-check',
      description: '打开微信并进入发现页的基础核查技能',
      status: 'trial',
      apps: ['com.tencent.wechat'],
      markdown: [
        '## 入口',
        '- 包名 com.tencent.wechat，页面 pages/WechatAppPage。',
        '## 步骤',
        '1. 调用 ui(action="launch_app", bundle_name="com.tencent.wechat")。',
        '2. 若出现「选择打开方式」，点击主体微信行。',
        '## 容易出错的地方',
        '- 未聚焦输入框需使用 anchor="chat_input"。',
        '## 怎样算办成',
        '- 顶部标题显示目标页面名称且树节点匹配成功。',
        '## 什么时候停下交给用户',
        '- 任何支付、转账或发送敏感消息前必须停下确认。'
      ].join('\n')
    }, {});
    assert.ok(validSave.text.includes('Saved UI automation skill "wechat-smoke-check"'), validSave.text);
    const savedSkillPath = path.join(staging, 'home-opt/.dsh/skills/wechat-smoke-check/SKILL.md');
    assert.ok(fs.existsSync(savedSkillPath), 'SKILL.md should exist on disk');

    // Verify offline_code supports path without requiring code
    const codeTool = registered.get('offline_code');
    assert.equal(codeTool.parameters.required, undefined);
    assert.ok('path' in codeTool.parameters.properties);
    const missingBoth = await codeTool.execute({}, {});
    assert.ok(missingBoth.text.startsWith('Error:'));
    const pathExec = await codeTool.execute({ path: 'demo.py' }, {});
    assert.equal(pathExec.text, 'mock-ok:offline_code');

    // Verify remote_bash supports multi-host action/server routing without forcing command on list/test
    const remoteTool = registered.get('remote_bash');
    for (const key of ['action', 'server', 'command', 'work_dir', 'timeout_seconds']) {
      assert.ok(key in remoteTool.parameters.properties, `remote_bash missing parameter: ${key}`);
    }
    for (const act of ['exec', 'list', 'test']) {
      assert.ok(remoteTool.parameters.properties.action.enum.includes(act), `remote_bash missing action: ${act}`);
    }
    assert.ok(
      !(remoteTool.parameters.required || []).includes('command'),
      'remote_bash should not unconditionally require command in schema so action="list" works'
    );
    const missingCmd = await remoteTool.execute({ action: 'exec' }, {});
    assert.ok(missingCmd.text.startsWith('Error:'), 'remote_bash exec without command should fail fast');
    const listSsh = await remoteTool.execute({ action: 'list' }, {});
    assert.equal(listSsh.text, 'mock-ok:remote_bash');
    const testSsh = await remoteTool.execute({ action: 'test', server: 'HiSH' }, {});
    assert.equal(testSsh.text, 'mock-ok:remote_bash');
    const execSsh = await remoteTool.execute({ server: 'GPU-L20', command: 'nvidia-smi' }, {});
    assert.equal(execSsh.text, 'mock-ok:remote_bash');

    // Verify wechat_render_article lazy-loads formatter cleanly
    const wechatRenderTool = registered.get('wechat_render_article');
    const renderedWechat = await wechatRenderTool.execute({ markdown: '# Hello\n\nTest body.' }, {});
    assert.ok(renderedWechat.text.includes('Title: Hello'));

    // Verify capture_screen with vision model
    const capTool = registered.get('capture_screen');
    const outPathVision = path.join(staging, 'tmp', 'screen-vision.jpeg');
    const capVision = await capTool.execute(
      { output_path: outPathVision },
      { agent: { options: { provider: 'mock', model: 'vision-model' } } }
    );
    assert.ok(capVision.image, 'capture_screen should attach image for vision model');
    assert.equal(capVision.image.attachmentId, 'att-mock-1');
    const renderedVision = capTool.output.render({}, capVision);
    assert.equal(renderedVision.length, 2);
    assert.equal(renderedVision[1].type, 'image');

    // Verify capture_screen graceful fallback for text-only model
    currentModalities = ['text'];
    const outPathText = path.join(staging, 'tmp', 'screen-text.jpeg');
    const capText = await capTool.execute(
      { output_path: outPathText },
      { agent: { options: { provider: 'deepseek', model: 'deepseek-chat' } } }
    );
    assert.equal(capText.image, undefined);
    assert.ok(capText.text.includes('does not support direct image input'));
    const renderedText = capTool.output.render({}, capText);
    assert.equal(renderedText.length, 1);
    assert.equal(renderedText[0].type, 'text');
    assert.deepEqual(capTool.output.presentationMeta({}, capText), { path: outPathText });

    // Verify capture_screen failure path returns lossless JSON presentationMeta (null, not undefined)
    const abortedCap = await capTool.execute({}, { signal: AbortSignal.abort() });
    assert.ok(abortedCap.text.includes('aborted'));
    const failedMeta = capTool.output.presentationMeta({}, abortedCap);
    assert.equal(failedMeta, null, 'capture_screen presentationMeta must return null (lossless JSON) when path is absent');
    assert.equal(JSON.stringify(failedMeta), 'null');

    // Verify AbortSignal propagates to POST /v1/tool/cancel
    const bridgeMod = await import(pathToFileURL(path.join(staging, 'bridge/bridge-client.mjs')).href);
    const ac = new AbortController();
    const pendingPromise = bridgeMod.dispatchSwaiTool('ui', { action: 'hang_test' }, 10000, { signal: ac.signal });
    setTimeout(() => ac.abort(), 50);
    const abortRes = await pendingPromise;
    assert.equal(abortRes.ok, false);
    assert.ok(abortRes.error.includes('aborted'));
    await new Promise((r) => setTimeout(r, 50));
    assert.ok(receivedCancel.length >= 1, 'AbortController should trigger POST /v1/tool/cancel');

    // Verify unified hmos_service gateway dispatches calendar calls cleanly and rejects unknown services
    const hmosServiceTool = registered.get('hmos_service');
    assert.ok(hmosServiceTool, 'hmos_service gateway tool should be registered');
    const badSvcRes = await hmosServiceTool.execute({ service: 'unknown_kit', action: 'ping' }, {});
    assert.ok(badSvcRes.text.startsWith('Error: Unsupported hmos_service'), badSvcRes.text);

    const beforeCount = receivedExecute.length;
    const calAddRes = await hmosServiceTool.execute({
      service: 'calendar',
      action: 'add_event',
      params: {
        title: '架构评审会',
        start_time: '2026-12-04T15:00:00+08:00',
        reminder_minutes: [15]
      }
    }, {});
    assert.equal(calAddRes.text, 'mock-ok:calendar');
    assert.equal(receivedExecute.length, beforeCount + 1);
    const lastCalReq = receivedExecute[receivedExecute.length - 1];
    assert.equal(lastCalReq.tool, 'calendar');
    assert.equal(lastCalReq.args.action, 'add_event');
    assert.equal(lastCalReq.args.title, '架构评审会');
    assert.deepEqual(lastCalReq.args.reminder_minutes, [15]);

    const filesWriteRes = await hmosServiceTool.execute({
      service: 'files',
      action: 'write_text',
      params: {
        path: 'notes/summary.md',
        content: '# 公共目录测试'
      }
    }, {});
    assert.equal(filesWriteRes.text, 'mock-ok:files');
    const lastFilesReq = receivedExecute[receivedExecute.length - 1];
    assert.equal(lastFilesReq.tool, 'files');
    assert.equal(lastFilesReq.args.action, 'write_text');
    assert.equal(lastFilesReq.args.path, 'notes/summary.md');
    assert.equal(lastFilesReq.args.content, '# 公共目录测试');

    const torchOnRes = await hmosServiceTool.execute({
      service: 'torch',
      action: 'on'
    }, {});
    assert.equal(torchOnRes.text, 'mock-ok:torch');
    const lastTorchReq = receivedExecute[receivedExecute.length - 1];
    assert.equal(lastTorchReq.tool, 'torch');
    assert.equal(lastTorchReq.args.action, 'on');

    const torchSetRes = await hmosServiceTool.execute({
      service: 'torch',
      action: 'set',
      params: { mode: 'off' }
    }, {});
    assert.equal(torchSetRes.text, 'mock-ok:torch');
    const lastTorchSetReq = receivedExecute[receivedExecute.length - 1];
    assert.equal(lastTorchSetReq.tool, 'torch');
    assert.equal(lastTorchSetReq.args.action, 'set');
    assert.equal(lastTorchSetReq.args.mode, 'off');

    const deviceClipRes = await hmosServiceTool.execute({
      service: 'device',
      action: 'clipboard_set',
      params: { text: 'copied by dsh' }
    }, {});
    assert.equal(deviceClipRes.text, 'mock-ok:device');
    const lastDeviceReq = receivedExecute[receivedExecute.length - 1];
    assert.equal(lastDeviceReq.tool, 'device');
    assert.equal(lastDeviceReq.args.action, 'clipboard_set');
    assert.equal(lastDeviceReq.args.text, 'copied by dsh');

    const locCurRes = await hmosServiceTool.execute({
      service: 'location',
      action: 'current',
      params: { priority: 'fast', include_address: true }
    }, {});
    assert.equal(locCurRes.text, 'mock-ok:location');
    const lastLocReq = receivedExecute[receivedExecute.length - 1];
    assert.equal(lastLocReq.tool, 'location');
    assert.equal(lastLocReq.args.action, 'current');
    assert.equal(lastLocReq.args.priority, 'fast');

    // Verify removed reminder service is rejected cleanly
    const removedRemRes = await hmosServiceTool.execute({
      service: 'reminder',
      action: 'add_timer',
      params: { minutes: 10 }
    }, {});
    assert.ok(removedRemRes.text.startsWith('Error: Unsupported hmos_service'), removedRemRes.text);

    // Verify notify service dispatch
    const notifySendRes = await hmosServiceTool.execute({
      service: 'notify',
      action: 'send',
      params: { title: '完成', text: '报告已生成' }
    }, {});
    assert.equal(notifySendRes.text, 'mock-ok:notify');
    const lastNotifyReq = receivedExecute[receivedExecute.length - 1];
    assert.equal(lastNotifyReq.tool, 'notify');
    assert.equal(lastNotifyReq.args.action, 'send');
    assert.equal(lastNotifyReq.args.title, '完成');
    assert.equal(lastNotifyReq.args.text, '报告已生成');

    // Verify hmos_service built-in action="help" returns schema docs without crossing bridge
    const beforeHelpCount = receivedExecute.length;
    const notifyHelpRes = await hmosServiceTool.execute({ service: 'notify', action: 'help' }, {});
    assert.equal(receivedExecute.length, beforeHelpCount, 'action="help" should resolve locally without bridge IPC');
    const notifyHelpDoc = JSON.parse(notifyHelpRes.text);
    assert.equal(notifyHelpDoc.service, 'notify');
    assert.ok(notifyHelpDoc.actions.send && notifyHelpDoc.actions.list && notifyHelpDoc.actions.cancel_all);

    // 2. Patch auth token in staging to simulate SWAI_AUTH_BYPASS & verify real `dsh web` boot
    const authPath = path.join(staging, 'node_modules/@deepseek-ai/dsh-host-authentication-token/lib/index.js');
    const authSrc = fs.readFileSync(authPath, 'utf8');
    const authTargetV3 = '\tverifiedBrowser(request, secure) {\n\t\tconst payload = this.authenticate(request, secure);\n\t\tif (payload?.version !== COOKIE_PAYLOAD_VERSION) return void 0;';
    const authReplacementV3 = '\tverifiedBrowser(request, secure) {\n\t\tconst payload = this.authenticate(request, secure);\n\t\t/* SWAI_AUTH_BYPASS */\n\t\tif (payload?.version !== COOKIE_PAYLOAD_VERSION) {\n\t\t\tconst _swaiCred = this.credential({ version: COOKIE_PAYLOAD_VERSION, deviceKind: "mobile", nonce: "swai-local-arkweb", authority: requestAudience(request.headers, secure) ?? "127.0.0.1", issuedAt: 0, expiresAt: Number.MAX_SAFE_INTEGER });\n\t\t\treturn { state: "allowed", nonce: "swai-local-arkweb", credential: _swaiCred };\n\t\t}';
    if (authSrc.includes(authTargetV3)) {
      fs.writeFileSync(authPath, authSrc.replace(authTargetV3, authReplacementV3));
    } else {
      fs.writeFileSync(
        authPath,
        authSrc.replace('isAuthenticated(request, secure = false) {', 'isAuthenticated(request, secure = false) { /* SWAI_AUTH_BYPASS */ return true;')
      );
    }

    const toolsMjsPath = path.join(staging, 'bridge/swai-tools.mjs');
    const baselinePatch = `- insert:\n    - id: swai-tools\n      name: "${toolsMjsPath}"\n`;
    const optimizedPatch = [
      '- insert:',
      '    - id: swai-tools',
      `      name: "${toolsMjsPath}"`,
      '- id: otel',
      '  disabled: true',
      '- id: session-telemetry-otel',
      '  disabled: true',
      '- id: desktop-product-telemetry',
      '  disabled: true',
      '- id: product-analytics',
      '  disabled: true',
      '- id: hmr',
      '  disabled: true',
      '- id: client-hmr',
      '  disabled: true',
      '- id: office-kit',
      '  disabled: true',
      '- id: skill-office',
      '  disabled: true',
      '- id: action-cards',
      '  disabled: true',
      '- id: client-ui-action-cards',
      '  disabled: true',
      '- id: creation-recommendations',
      '  disabled: true',
      '- id: client-ui-creation-recommendations',
      '  disabled: true',
      '- id: plugin-recommendations',
      '  disabled: true',
      '- id: client-ui-plugin-recommendations',
      '  disabled: true',
      '- id: open-in-app',
      '  disabled: true',
      '- id: ui-open-in-app',
      '  disabled: true',
      '- id: pwsh-sandbox',
      '  disabled: true',
      '- id: tool-pwsh',
      '  disabled: true',
      '- id: plugin-inventory',
      '  disabled: true',
      '- id: plugin-package-inventory-deepseek',
      '  disabled: true',
      '- id: message-feedback',
      '  disabled: true',
      '- id: ui-message-feedback',
      '  disabled: true',
      '- id: directory-picker',
      '  disabled: true',
      '- id: ui-shortcuts',
      '  disabled: true',
      '- id: ui-sidebar-terminal',
      '  disabled: true',
      '- id: terminal-controller',
      '  disabled: true',
      '- id: ui-plugin-manager',
      '  disabled: true',
      '- id: harness-dev-context',
      '  disabled: true',
      '- id: ui-cordis',
      '  disabled: true',
      '- id: session-log-download',
      '  disabled: true',
      '- id: ui-trajectory',
      '  disabled: true',
      '- id: cli-account',
      '  disabled: true',
      '- id: remote-connection',
      '  disabled: true',
      '- id: ui-settings-shell',
      '  disabled: true',
      '- id: ui-settings-session-log',
      '  disabled: true',
      '- id: entry-customization',
      '  disabled: true',
      '- id: ui-workflow-run',
      '  disabled: true',
      '- id: agent-team',
      '  disabled: true',
      '- id: tool-agent-team',
      '  disabled: true',
      '- id: ui-agent-team',
      '  disabled: true',
      '- id: ui-account-notifications',
      '  disabled: true',
      '- id: session-turn-outline',
      '  disabled: true',
      '- id: ui-session-panel',
      '  disabled: true',
      ''
    ].join('\n');

    const baselineRes = await bootRealDshWeb({
      staging,
      dshHome: path.join(staging, 'home-baseline/.dsh'),
      compileCacheDir: null,
      patchContent: baselinePatch,
      label: 'baseline-no-cache'
    });
    assert.equal(baselineRes.statusCode, 200);

    const compileCacheDir = path.join(staging, '.compile-cache');
    const optColdRes = await bootRealDshWeb({
      staging,
      dshHome: path.join(staging, 'home-opt/.dsh'),
      compileCacheDir,
      patchContent: optimizedPatch,
      label: 'optimized-cold-cache'
    });
    assert.equal(optColdRes.statusCode, 200);
    assert.ok(!optColdRes.stderr.includes('did not activate'), `Unexpected Cordis plugin warning:\n${optColdRes.stderr}`);
    assert.ok(!optColdRes.stderr.includes('ignored:') && !optColdRes.stderr.includes('skill entry'), `Unexpected skill parse warning:\n${optColdRes.stderr}`);

    const optWarmRes = await bootRealDshWeb({
      staging,
      dshHome: path.join(staging, 'home-opt/.dsh'),
      compileCacheDir,
      patchContent: optimizedPatch,
      label: 'optimized-warm-cache'
    });
    assert.equal(optWarmRes.statusCode, 200);
    assert.ok(!optWarmRes.stderr.includes('did not activate'), `Unexpected Cordis plugin warning:\n${optWarmRes.stderr}`);

    // Guard: ensure no disabled client plugin breaks an enabled browser plugin's injected services
    const disabledIds = new Set(
      [...optimizedPatch.matchAll(/^- id:\s*(\S+)\s*\n\s*disabled:\s*true/gm)].map((m) => m[1])
    );
    const idToPkg = new Map();
    for (const bundle of ['dsh-base', 'dsh-web-app']) {
      const ymlPath = path.join(staging, `node_modules/@deepseek-ai/${bundle}/cordis.patch.yml`);
      if (!fs.existsSync(ymlPath)) continue;
      let curId = null;
      for (const line of fs.readFileSync(ymlPath, 'utf8').split('\n')) {
        const mId = line.match(/^\s*-\s*id:\s*(\S+)/);
        if (mId) curId = mId[1];
        const mName = line.match(/^\s*name:\s*["']?([^"'\s]+)["']?/);
        if (mName && curId) idToPkg.set(curId, mName[1]);
      }
    }
    const requiredClientServices = new Map();
    for (const [id, pkg] of idToPkg.entries()) {
      if (disabledIds.has(id)) continue;
      const pkgDir = path.join(staging, 'node_modules', pkg.split('/').slice(0, 2).join('/'));
      const pjPath = path.join(pkgDir, 'package.json');
      if (!fs.existsSync(pjPath)) continue;
      const pj = JSON.parse(fs.readFileSync(pjPath, 'utf8'));
      for (const svc of pj.dsh?.client?.inject || []) {
        if (!requiredClientServices.has(svc)) requiredClientServices.set(svc, []);
        requiredClientServices.get(svc).push(id);
      }
    }
    for (const id of disabledIds) {
      const pkg = idToPkg.get(id);
      if (!pkg) continue;
      const cjs = path.join(staging, 'node_modules', pkg.split('/').slice(0, 2).join('/'), 'lib/client.js');
      if (!fs.existsSync(cjs)) continue;
      const src = fs.readFileSync(cjs, 'utf8');
      const provided = [
        ...[...src.matchAll(/provide\(["'`]([a-zA-Z0-9_.-]+)["'`]/g)].map((m) => m[1]),
        ...[...src.matchAll(/super\([^,]+,\s*["'`]([a-zA-Z0-9_.-]+)["'`]/g)].map((m) => m[1])
      ];
      for (const svc of provided) {
        const consumers = requiredClientServices.get(svc);
        assert.equal(
          consumers,
          undefined,
          `Disabled plugin "${id}" provides client service "${svc}" required by enabled plugins: ${(consumers || []).join(', ')}`
        );
      }
    }

    // Guard: ensure no host-plane provider required by standard agent preset is disabled
    for (const requiredHostId of ['plugin-manager', 'ptc-runtime', 'cordis-inspect-providers']) {
      assert.equal(
        disabledIds.has(requiredHostId),
        false,
        `Host plugin "${requiredHostId}" must remain enabled for standard agent preset sessions`
      );
    }
    const standardPresetYml = path.join(staging, 'node_modules/@deepseek-ai/dsh-web-app/presets/standard.patch.yml');
    if (fs.existsSync(standardPresetYml)) {
      const presetText = fs.readFileSync(standardPresetYml, 'utf8');
      if (presetText.includes('@deepseek-ai/dsh-plugin-manager/tools')) {
        assert.equal(disabledIds.has('plugin-manager'), false);
      }
      if (presetText.includes('@deepseek-ai/dsh-workflow-ptc')) {
        assert.equal(disabledIds.has('ptc-runtime'), false);
      }
      if (presetText.includes('@deepseek-ai/dsh-tool-cordis')) {
        assert.equal(disabledIds.has('cordis-inspect-providers'), false);
      }
    }

    // Verify browser_act System One micro-loop (click -> preset type -> done, plus NEED_INPUT & LOW_CONFIDENCE escalation)
    const browserActTool = registered.get('browser_act');
    assert.ok(browserActTool, 'browser_act tool should be registered');
    let jevReqIdx = 0;
    const mockJevServer = http.createServer((req, res) => {
      let raw = '';
      req.on('data', (c) => { raw += c; });
      req.on('end', () => {
        const body = JSON.parse(raw || '{}');
        jevReqIdx += 1;
        let answer;
        if (body.state_text.includes('NeedInputGoal')) {
          answer = { next_action: { choice: { e2: 0.93 } } };
        } else if (body.state_text.includes('LowConfGoal')) {
          answer = { next_action: { choice: { e1: 0.42, __BLOCKED__: 0.38 } } };
        } else if (jevReqIdx === 1) {
          answer = { next_action: { choice: { e2: 0.94 } } };
        } else if (jevReqIdx === 2) {
          answer = { next_action: { choice: { e1: 0.96 } } };
        } else {
          answer = { next_action: { choice: { __DONE__: 0.98 } } };
        }
        const out = JSON.stringify({ ok: true, answers: answer });
        res.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(out) });
        res.end(out);
      });
    });
    await new Promise((r) => mockJevServer.listen(0, '127.0.0.1', r));
    const mockJevPort = mockJevServer.address().port;
    const prevJevUrl = process.env.SWAI_JEV_LOCAL_URL;
    const prevJevTok = process.env.SWAI_JEV_LOCAL_TOKEN;
    const cdpCalls = [];
    try {
      process.env.SWAI_JEV_LOCAL_URL = `http://127.0.0.1:${mockJevPort}/decide`;
      process.env.SWAI_JEV_LOCAL_TOKEN = 'test-browser-act-tok';
      swaiToolsMod._setCdpDriverForTest({
        async snapshot() {
          return {
            title: 'Example Docs',
            url: 'https://example.com/docs',
            text: 'Welcome to Example Docs',
            elements: [
              { idx: 1, tag: 'button', label: 'Search Submit' },
              { idx: 2, tag: 'input', type: 'text', label: 'Search query' }
            ]
          };
        },
        async type(arg) {
          cdpCalls.push({ op: 'type', arg });
          return { success: true, message: 'typed' };
        },
        async click(arg) {
          cdpCalls.push({ op: 'click', arg });
          return { success: true, message: 'clicked' };
        },
        async evaluate(expr) {
          cdpCalls.push({ op: 'eval', expr });
          return true;
        }
      });

      const actRes = await browserActTool.execute({
        goal: 'Search HarmonyOS docs',
        inputs: { search: 'HarmonyOS' },
        max_steps: 5
      }, {});
      const actJson = JSON.parse(actRes.text);
      assert.equal(actJson.status, 'DONE');
      assert.deepEqual(actJson.steps.map((s) => s.action), ['type', 'click', 'done']);
      assert.equal(cdpCalls[0].op, 'type');
      assert.equal(cdpCalls[0].arg.text, 'HarmonyOS');
      assert.equal(cdpCalls[1].op, 'click');
      assert.equal(cdpCalls[1].arg.index, 1);

      const needInRes = JSON.parse((await browserActTool.execute({ goal: 'NeedInputGoal' }, {})).text);
      assert.equal(needInRes.status, 'NEED_INPUT');
      assert.equal(needInRes.element.idx, 2);

      const lowConfRes = JSON.parse((await browserActTool.execute({ goal: 'LowConfGoal', min_confidence: 0.75 }, {})).text);
      assert.equal(lowConfRes.status, 'LOW_CONFIDENCE');
    } finally {
      swaiToolsMod._setCdpDriverForTest(null);
      if (prevJevUrl === undefined) delete process.env.SWAI_JEV_LOCAL_URL;
      else process.env.SWAI_JEV_LOCAL_URL = prevJevUrl;
      if (prevJevTok === undefined) delete process.env.SWAI_JEV_LOCAL_TOKEN;
      else process.env.SWAI_JEV_LOCAL_TOKEN = prevJevTok;
      await new Promise((r) => mockJevServer.close(r));
    }

    // Verify ui_fast_act direct System One micro-loop:
    // 1) Direct index tap + state reuse (zero extra dump_tree) -> DONE
    // 2) Same-screen 2-step macro-action (type + tap Search) batched into single run_sequence
    // 3) Deterministic high-risk label Floor blocks "立即支付" even when Jev risk is low
    // 4) Fail-Closed blocks mutating click when Jev omits/corrupts is_irreversible
    const uiFastActTool = registered.get('ui_fast_act');
    assert.ok(uiFastActTool, 'ui_fast_act tool should be registered');
    const pageOneDump = [
      'Screen: 1256x2760 | App: com.example.shop | Page: pages/Home | TreeQuality: full | Nodes: 3',
      '@0 [SearchField] hint="搜索商品" id="search_input" center=(520,210) clickable',
      '@1 [Button] text="搜索" id="search_btn" center=(1080,210) clickable',
      '@2 [Button] text="立即支付" id="pay_btn" center=(628,2400) clickable'
    ].join('\n');
    const pageTwoPost = [
      'Clicked -> click at (1080, 210)',
      '',
      '[ACTION EFFECT]: TRANSITIONED (新页面/视图已加载，节点数: 2)',
      '',
      '[Post-Action Screen State]:',
      'Screen: 1256x2760 | App: com.example.shop | Page: pages/Result | TreeQuality: full | Nodes: 2',
      '@0 [Text] text="鸿蒙手机" center=(400,500)',
      '@1 [Button] text="加入收藏" center=(900,500) clickable'
    ].join('\n');

    let uiJevSeq = 0;
    const mockUiJevServer = http.createServer((req, res) => {
      let raw = '';
      req.on('data', (c) => { raw += c; });
      req.on('end', () => {
        const body = JSON.parse(raw || '{}');
        uiJevSeq += 1;
        let answers;
        if (body.state_text.includes('RiskFloorGoal')) {
          answers = {
            next_action: { choice: { n2: 0.96 } },
            is_irreversible: { noul: 0.05 }, // Jev under-scored risk; deterministic Floor must still block!
            follow_up: { choice: { __NONE__: 0.99 } }
          };
        } else if (body.state_text.includes('FailClosedGoal')) {
          answers = {
            next_action: { choice: { n1: 0.95 } },
            is_irreversible: { broken: 'not_a_number' }, // Malformed verdict -> Fail-Closed!
            follow_up: { choice: { __NONE__: 0.99 } }
          };
        } else if (body.state_text.includes('FollowUpFloorGoal')) {
          answers = {
            next_action: { choice: { n0: 0.94 } },
            is_irreversible: { noul: 0.02 },
            follow_up: { choice: { n2: 0.95 } } // n2 is "立即支付" -> macro batching must drop follow_up!
          };
        } else if (body.state_text.includes('FollowUpHighRiskGoal')) {
          answers = {
            next_action: { choice: { n0: 0.94 } },
            is_irreversible: { noul: 0.85 }, // High risk -> primary & follow_up must both be blocked!
            follow_up: { choice: { n1: 0.93 } }
          };
        } else if (body.state_text.includes('NoEffectRecoverGoal') || body.state_text.includes('NoEffectStuckGoal')) {
          answers = body.state_text.includes('pages/Home')
            ? {
                next_action: { choice: { n1: 0.95 } },
                is_irreversible: { noul: 0.02 },
                follow_up: { choice: { __NONE__: 0.99 } }
              }
            : {
                next_action: { choice: { __DONE__: 0.97 } },
                is_irreversible: { noul: 0.01 },
                follow_up: { choice: { __NONE__: 0.99 } }
              };
        } else if (body.state_text.includes('MacroSearchGoal')) {
          if (body.state_text.includes('pages/Home')) {
            answers = {
              next_action: { choice: { n0: 0.94 } },
              is_irreversible: { noul: 0.02 },
              follow_up: { choice: { n1: 0.92 } }
            };
          } else {
            answers = {
              next_action: { choice: { __DONE__: 0.98 } },
              is_irreversible: { noul: 0.01 },
              follow_up: { choice: { __NONE__: 0.99 } }
            };
          }
        } else {
          answers = body.state_text.includes('pages/Home')
            ? {
                next_action: { choice: { n1: 0.95 } },
                is_irreversible: { noul: 0.02 },
                follow_up: { choice: { __NONE__: 0.99 } }
              }
            : {
                next_action: { choice: { __DONE__: 0.97 } },
                is_irreversible: { noul: 0.01 },
                follow_up: { choice: { __NONE__: 0.99 } }
              };
        }
        const out = JSON.stringify({ ok: true, answers });
        res.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(out) });
        res.end(out);
      });
    });
    await new Promise((r) => mockUiJevServer.listen(0, '127.0.0.1', r));
    const mockUiJevPort = mockUiJevServer.address().port;
    const prevUiJevUrl = process.env.SWAI_JEV_LOCAL_URL;
    const prevUiJevTok = process.env.SWAI_JEV_LOCAL_TOKEN;
    const uiCalls = [];
    try {
      process.env.SWAI_JEV_LOCAL_URL = `http://127.0.0.1:${mockUiJevPort}/decide`;
      process.env.SWAI_JEV_LOCAL_TOKEN = 'test-ui-fast-act-tok';
      swaiToolsMod._setUiDispatcherForTest(async (uiArgs) => {
        uiCalls.push(uiArgs);
        if (uiArgs.action === 'dump_tree') {
          return { ok: true, output: pageOneDump };
        }
        return { ok: true, output: pageTwoPost };
      });

      // 1) Single-step tap + reuse post-action tree (only 1 dump_tree, 1 click_point)
      const directRes = JSON.parse((await uiFastActTool.execute({ goal: '点击搜索按钮', max_steps: 4 }, {})).text);
      assert.equal(directRes.status, 'DONE');
      assert.deepEqual(directRes.steps.map((s) => s.action), ['tap', 'done']);
      assert.equal(uiCalls.filter((c) => c.action === 'dump_tree').length, 1);
      assert.equal(uiCalls[1].action, 'click_point');
      assert.equal(uiCalls[1].x, 1080);
      assert.equal(uiCalls[1].y, 210);

      // 2) Macro-action batches type + tap Search into a single run_sequence call
      uiCalls.length = 0;
      const macroRes = JSON.parse((await uiFastActTool.execute({
        goal: 'MacroSearchGoal: 搜索鸿蒙手机',
        inputs: { 搜索: '鸿蒙手机' },
        max_steps: 4
      }, {})).text);
      assert.equal(macroRes.status, 'DONE');
      assert.deepEqual(macroRes.steps.map((s) => s.action), ['macro_type_tap', 'done']);
      const seqCall = uiCalls.find((c) => c.action === 'run_sequence');
      assert.ok(seqCall, 'macro-action should dispatch a single run_sequence');
      assert.equal(seqCall.steps.length, 2);
      assert.equal(seqCall.steps[0].op, 'type');
      assert.equal(seqCall.steps[0].text, '鸿蒙手机');
      assert.equal(seqCall.steps[1].op, 'tap');
      assert.equal(seqCall.steps[1].x, 1080);

      // 3) Deterministic high-risk word Floor blocks "立即支付" even when Jev noul=0.05
      uiCalls.length = 0;
      const floorRes = JSON.parse((await uiFastActTool.execute({ goal: 'RiskFloorGoal' }, {})).text);
      assert.equal(floorRes.status, 'CONFIRM_REQUIRED');
      assert.ok(floorRes.reason.startsWith('risk_floor_matched:'));
      assert.equal(uiCalls.filter((c) => c.action !== 'dump_tree').length, 0, 'Floor must halt before any click');

      // 4) Fail-Closed blocks mutating click when Jev returns malformed is_irreversible
      uiCalls.length = 0;
      const fcRes = JSON.parse((await uiFastActTool.execute({ goal: 'FailClosedGoal' }, {})).text);
      assert.equal(fcRes.status, 'CONFIRM_REQUIRED');
      assert.equal(fcRes.reason, 'fail_closed_invalid_risk_verdict');
      assert.equal(uiCalls.filter((c) => c.action !== 'dump_tree').length, 0, 'Fail-Closed must halt before any click');

      // 5) follow_up targeting high-risk node ("立即支付") must NOT be batched into run_sequence
      uiCalls.length = 0;
      const followFloorRes = JSON.parse((await uiFastActTool.execute({
        goal: 'FollowUpFloorGoal',
        inputs: { 搜索: '鸿蒙手机' },
        max_steps: 2
      }, {})).text);
      assert.equal(followFloorRes.steps[0].action, 'type', 'high-risk follow_up must be downgraded to single-step type');
      assert.equal(uiCalls.some((c) => c.action === 'run_sequence'), false, 'must not batch high-risk follow_up');

      // 6) High Jev is_irreversible probability blocks before any action or follow_up macro
      uiCalls.length = 0;
      const followRiskRes = JSON.parse((await uiFastActTool.execute({
        goal: 'FollowUpHighRiskGoal',
        inputs: { 搜索: '鸿蒙手机' },
        max_steps: 2
      }, {})).text);
      assert.equal(followRiskRes.status, 'CONFIRM_REQUIRED');
      assert.ok(followRiskRes.reason.startsWith('jev_high_risk('));
      assert.equal(uiCalls.filter((c) => c.action !== 'dump_tree').length, 0);

      // 7) NO_EFFECT adaptive retry: initial NO_EFFECT -> delayed dump_tree transitions -> recovers & DONE
      const noEffectPost = [
        'Clicked -> click at (1080, 210)',
        '',
        '[ACTION EFFECT]: NO_EFFECT (界面无明显变化)',
        '',
        '[Post-Action Screen State]:',
        pageOneDump
      ].join('\n');
      let dumpCount = 0;
      uiCalls.length = 0;
      swaiToolsMod._setUiDispatcherForTest(async (uiArgs) => {
        uiCalls.push(uiArgs);
        if (uiArgs.action === 'dump_tree') {
          dumpCount += 1;
          return { ok: true, output: dumpCount === 1 ? pageOneDump : pageTwoPost };
        }
        return { ok: true, output: noEffectPost };
      });
      const recoverRes = JSON.parse((await uiFastActTool.execute({
        goal: 'NoEffectRecoverGoal',
        max_steps: 4
      }, {})).text);
      assert.equal(recoverRes.status, 'DONE');
      assert.equal(recoverRes.steps[0].retried, true, 'should mark retried=true on adaptive dump_tree retry');
      assert.equal(recoverRes.steps[0].changed, true, 'recovered retry should clear NO_EFFECT');
      assert.equal(uiCalls.filter((c) => c.action === 'dump_tree').length, 2, 'initial dump + 1 adaptive retry');

      // 8) NO_EFFECT adaptive retry: retry still unchanged -> counts streak -> STUCK after 2 steps
      dumpCount = 0;
      uiCalls.length = 0;
      swaiToolsMod._setUiDispatcherForTest(async (uiArgs) => {
        uiCalls.push(uiArgs);
        if (uiArgs.action === 'dump_tree') {
          dumpCount += 1;
          return { ok: true, output: pageOneDump };
        }
        return { ok: true, output: noEffectPost };
      });
      const stuckRes = JSON.parse((await uiFastActTool.execute({
        goal: 'NoEffectStuckGoal',
        max_steps: 5
      }, {})).text);
      assert.equal(stuckRes.status, 'STUCK');
      assert.equal(stuckRes.steps.length, 2);
      assert.equal(stuckRes.steps[0].retried, true);
      assert.equal(stuckRes.steps[0].changed, false);
      assert.equal(stuckRes.steps[1].retried, true);
      assert.equal(stuckRes.steps[1].changed, false);
      assert.equal(uiCalls.filter((c) => c.action === 'dump_tree').length, 3, '1 initial dump + 2 retries');
    } finally {
      swaiToolsMod._setUiDispatcherForTest(null);
      if (prevUiJevUrl === undefined) delete process.env.SWAI_JEV_LOCAL_URL;
      else process.env.SWAI_JEV_LOCAL_URL = prevUiJevUrl;
      if (prevUiJevTok === undefined) delete process.env.SWAI_JEV_LOCAL_TOKEN;
      else process.env.SWAI_JEV_LOCAL_TOKEN = prevUiJevTok;
      await new Promise((r) => mockUiJevServer.close(r));
    }

    console.log(
      `[DSH Boot Benchmark --jitless] baseline=${baselineRes.bootMs}ms | opt_cold=${optColdRes.bootMs}ms | opt_warm=${optWarmRes.bootMs}ms`
    );
    console.log('All DSH bridge & tool contract tests PASSED!');
  } finally {
    if (mockServer) {
      await new Promise((resolve) => mockServer.close(resolve));
    }
    fs.rmSync(staging, { recursive: true, force: true });
  }
}

runTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
