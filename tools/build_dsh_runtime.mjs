#!/usr/bin/env node
/**
 * Builds entry/src/main/resources/rawfile/dsh-runtime.zip from @deepseek-ai/dsh.
 *
 * Usage:
 *   node tools/build_dsh_runtime.mjs [version]
 *
 * Defaults to version 0.3.0-rc.4.
 * Strips dev-only artifacts (*.map, *.d.ts, src/, docs/) and non-ARM64-Linux
 * native prebuilds so the embedded OpenHarmony rawfile stays compact.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');
const BRIDGE_SRC_DIR = path.join(REPO_ROOT, 'entry/src/main/resources/rawfile/dsh_bridge');
const WB_ASR_VENDOR_DIR = path.join(REPO_ROOT, 'tools/vendor/dsh-voice-input-wb-asr');
const OUT_ZIP = path.join(REPO_ROOT, 'entry/src/main/resources/rawfile/dsh-runtime.zip');

const dshVersion = process.argv[2] || '0.3.0-rc.4';

function rmRf(target) {
  fs.rmSync(target, { recursive: true, force: true });
}

function pruneNodeModules(nodeModulesDir) {
  let removedFiles = 0;
  let removedBytes = 0;

  const stripExts = ['.map', '.d.ts', '.d.mts', '.d.cts', '.tsbuildinfo', '.gyp', '.gypi', '.cc', '.cpp', '.c', '.h', '.hpp'];
  const stripDirNames = new Set(['docs', 'doc', 'test', 'tests', '__tests__', 'examples', 'example', '.github']);

  function hasCompiledSibling(pkgDir) {
    return ['lib', 'dist', 'build', 'v4', 'cjs', 'esm'].some((d) => fs.existsSync(path.join(pkgDir, d)));
  }

  function walkAndPrune(dir) {
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    const isPkgRoot = fs.existsSync(path.join(dir, 'package.json'));
    for (const entry of entries) {
      const fullPath = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (isPkgRoot && stripDirNames.has(entry.name)) {
          if (entry.name === 'docs' && dir.includes(`${path.sep}@deepseek-ai${path.sep}`)) {
            // Keep docs/DETAIL*.md referenced by plugin locale manifests (e.g. dsh-client-ui-connectors)
            walkAndPrune(fullPath);
            continue;
          }
          rmRf(fullPath);
          removedFiles++;
          continue;
        }
        if (isPkgRoot && entry.name === 'src' && hasCompiledSibling(dir)) {
          rmRf(fullPath);
          removedFiles++;
          continue;
        }
        walkAndPrune(fullPath);
      } else if (entry.isFile()) {
        const lower = entry.name.toLowerCase();
        const isDetailDoc = lower.startsWith('detail') && lower.endsWith('.md');
        const isMarkdown = lower.endsWith('.md') && !lower.startsWith('license') && !lower.startsWith('notice') && lower !== 'skill.md' && !isDetailDoc;
        if (isMarkdown || stripExts.some((ext) => lower.endsWith(ext))) {
          try {
            const st = fs.statSync(fullPath);
            removedBytes += st.size;
            removedFiles++;
            fs.unlinkSync(fullPath);
          } catch {
            // ignore
          }
        }
      }
    }
    try {
      if (dir !== nodeModulesDir && fs.readdirSync(dir).length === 0) {
        fs.rmdirSync(dir);
      }
    } catch {
      // ignore
    }
  }

  // Remove heavy/unsupported native & wasm packages (already disabled or bridged on HarmonyOS)
  const removePackages = [
    '@deepseek-ai/libreoffice-kit',
    '@deepseek-ai/libreoffice-kit-wasm',
    '@vscode/ripgrep',
    '@vscode/ripgrep-arm64',
    '@vscode/ripgrep-x64',
    'sharp',
    'koffi',
    'sherpa-onnx-node',
    'sherpa-onnx-linux-arm64',
    'sherpa-onnx-linux-x64',
    'sherpa-onnx-darwin-arm64',
    'sherpa-onnx-darwin-x64',
    'sherpa-onnx-win-x64',
    '@img',
    '@koromix',
    'node-pty/third_party/conpty',
  ];
  for (const pkg of removePackages) {
    rmRf(path.join(nodeModulesDir, pkg));
  }
  for (const dirName of ['win32-arm64', 'win32-x64', 'darwin-arm64', 'darwin-x64', 'linux-x64']) {
    rmRf(path.join(nodeModulesDir, 'node-pty/prebuilds', dirName));
  }

  walkAndPrune(nodeModulesDir);
  return { removedFiles, removedBytes };
}

function patchFrontendStaticCache(nodeModulesDir) {
  const staticPath = path.join(nodeModulesDir, '@deepseek-ai/dsh-host-frontend-static/lib/index.js');
  if (!fs.existsSync(staticPath)) {
    return;
  }
  let src = fs.readFileSync(staticPath, 'utf8');
  if (src.includes('SWAI_IMMUTABLE_ASSETS')) {
    return;
  }
  const target = `const target = resolve(normalize(join(distRoot, decodeURIComponent(new URL(request.url).pathname))));`;
  const replacement = `const reqPathname = decodeURIComponent(new URL(request.url).pathname);
	const target = resolve(normalize(join(distRoot, reqPathname)));`;
  const oldCacheBlock = `\t\t\tbody = await readFile(target);
\t\t\tconst cache = {
\t\t\t\t"cache-control": "no-cache",
\t\t\t\tetag: \`W/"\${createHash("sha1").update(body).digest("base64url")}"\`
\t\t\t};`;
  const newCacheBlock = `\t\t\tbody = await readFile(target);
\t\t\t/* SWAI_IMMUTABLE_ASSETS */
\t\t\tconst cache = reqPathname.startsWith("/assets/") ? {
\t\t\t\t"cache-control": "public, max-age=31536000, immutable"
\t\t\t} : {
\t\t\t\t"cache-control": "no-cache",
\t\t\t\tetag: \`W/"\${createHash("sha1").update(body).digest("base64url")}"\`
\t\t\t};`;
  if (src.includes(target) && src.includes(oldCacheBlock)) {
    src = src.replace(target, replacement).replace(oldCacheBlock, newCacheBlock);
    fs.writeFileSync(staticPath, src);
    console.log('[build_dsh_runtime] Patched dsh-host-frontend-static for immutable /assets/* caching');
  } else {
    console.warn('[build_dsh_runtime] WARNING: Could not patch dsh-host-frontend-static cache block');
  }
}

function patchBlankSessionPermissionSync(nodeModulesDir) {
  // 1. Sync live blank sessions whenever defaultPreset changes via Settings (app-boot/config-reload)
  const permPath = path.join(nodeModulesDir, '@deepseek-ai/dsh-permission-presets/lib/index.js');
  if (fs.existsSync(permPath)) {
    let src = fs.readFileSync(permPath, 'utf8');
    if (!src.includes('SWAI_SYNC_BLANK_PERMISSION')) {
      const target = '\t\t\tfor (const agent of ctx.agents.list()) this.pinInitialPermission(agent.session);';
      const replacement = `${target}
\t\t\t/* SWAI_SYNC_BLANK_PERMISSION */
\t\t\tlet __swaiLastDefaultPreset = this.defaultPreset;
\t\t\tctx.on("app-boot/config-reload", () => {
\t\t\t\ttry {
\t\t\t\t\tconst nextDefault = this.defaultPreset;
\t\t\t\t\tif (nextDefault === __swaiLastDefaultPreset) return;
\t\t\t\t\t__swaiLastDefaultPreset = nextDefault;
\t\t\t\t\tfor (const agent of ctx.agents.list()) {
\t\t\t\t\t\tconst boundary = ctx.agents.turnBoundaryOf(agent.session);
\t\t\t\t\t\tif (boundary.openTurnStartSeq === null && boundary.lastTurn === 0 && this.current(agent.session) !== nextDefault) {
\t\t\t\t\t\t\tthis.set(agent.session, nextDefault);
\t\t\t\t\t\t}
\t\t\t\t\t}
\t\t\t\t} catch (_err) {}
\t\t\t});`;
      if (src.includes(target)) {
        src = src.replace(target, replacement);
        fs.writeFileSync(permPath, src);
        console.log('[build_dsh_runtime] Patched dsh-permission-presets to sync live blank sessions on defaultPreset change');
      } else {
        console.warn('[build_dsh_runtime] WARNING: Could not patch dsh-permission-presets blank session sync');
      }
    }
  }

  // 2. Sync reused blank sessions (live or resumed) to current defaultPreset when starting a new session
  const sessionCtrlPath = path.join(nodeModulesDir, '@deepseek-ai/dsh-api-session-controller/lib/index.js');
  if (fs.existsSync(sessionCtrlPath)) {
    let src = fs.readFileSync(sessionCtrlPath, 'utf8');
    if (!src.includes('SWAI_SYNC_BLANK_PERMISSION')) {
      const targetReuseLive = `\t\tif (presets === void 0 || target === void 0 || target === current) return live;
\t\ttry {
\t\t\tawait presets.select(live, target);
\t\t} catch (error) {
\t\t\tif (remoteErrorOf(error)?.code !== "agent-preset/locked") throw error;
\t\t\treturn;
\t\t}
\t\treturn live;`;
      const replacementReuseLive = `\t\tconst __swaiSyncBlankPerm = (session) => {
\t\t\t/* SWAI_SYNC_BLANK_PERMISSION */
\t\t\ttry {
\t\t\t\tconst perm = this.ctx.get("permissionPresets");
\t\t\t\tif (perm !== void 0) {
\t\t\t\t\tconst targetPerm = perm.defaultPreset;
\t\t\t\t\tif (perm.current(session) !== targetPerm) perm.set(session, targetPerm);
\t\t\t\t}
\t\t\t} catch (_err) {}
\t\t};
\t\tif (presets === void 0 || target === void 0 || target === current) {
\t\t\t__swaiSyncBlankPerm(live.session);
\t\t\treturn live;
\t\t}
\t\ttry {
\t\t\tawait presets.select(live, target);
\t\t} catch (error) {
\t\t\tif (remoteErrorOf(error)?.code !== "agent-preset/locked") throw error;
\t\t\treturn;
\t\t}
\t\t__swaiSyncBlankPerm(live.session);
\t\treturn live;`;

      const targetReuseSetup = `\t\t\tif (target !== void 0 && this.presetForSession(agent.session) !== target) agent.session.append("agent-preset/selected", { agentPreset: target });
\t\t\treturn commit;`;
      const replacementReuseSetup = `\t\t\tif (target !== void 0 && this.presetForSession(agent.session) !== target) agent.session.append("agent-preset/selected", { agentPreset: target });
\t\t\t/* SWAI_SYNC_BLANK_PERMISSION */
\t\t\ttry {
\t\t\t\tconst perm = this.ctx.get("permissionPresets");
\t\t\t\tif (perm !== void 0) {
\t\t\t\t\tconst targetPerm = perm.defaultPreset;
\t\t\t\t\tif (perm.current(agent.session) !== targetPerm) perm.set(agent.session, targetPerm);
\t\t\t\t}
\t\t\t} catch (_err) {}
\t\t\treturn commit;`;

      if (src.includes(targetReuseLive) && src.includes(targetReuseSetup)) {
        src = src
          .replace(targetReuseLive, replacementReuseLive)
          .replace(targetReuseSetup, replacementReuseSetup);
        fs.writeFileSync(sessionCtrlPath, src);
        console.log('[build_dsh_runtime] Patched dsh-api-session-controller to sync defaultPreset on blank session reuse');
      } else {
        console.warn('[build_dsh_runtime] WARNING: Could not patch dsh-api-session-controller blank session reuse');
      }
    }
  }
}

function patchPluginManagerLiveReconcile(nodeModulesDir) {
  // Allow dsh-plugin-manager (used by @deepseek-ai/dsh-client-ui-connectors to toggle custom MCP
  // servers & official connectors) to live-reconcile via configEditor when hmr is disabled on mobile.
  const pmPath = path.join(nodeModulesDir, '@deepseek-ai/dsh-plugin-manager/lib/index.js');
  if (!fs.existsSync(pmPath)) {
    return;
  }
  let src = fs.readFileSync(pmPath, 'utf8');
  if (src.includes('SWAI_LIVE_RECONCILE_NO_HMR')) {
    return;
  }
  const targetReload = `\t\tasync reload(requiredIds = []) {
\t\t\tconst hmr = this.ownerContext.get("hmr");
\t\t\tif (hmr === void 0) {
\t\t\t\tcomposeEntries([readProfilePatches("dsh", this.profile)]);
\t\t\t\treturn { warnings: [] };
\t\t\t}`;
  const replacementReload = `\t\tasync reload(requiredIds = []) {
\t\t\tconst hmr = this.ownerContext.get("hmr");
\t\t\tif (hmr === void 0) {
\t\t\t\t/* SWAI_LIVE_RECONCILE_NO_HMR */
\t\t\t\tconst editor = this.ownerContext.get("configEditor");
\t\t\t\tif (editor !== void 0) {
\t\t\t\t\tawait editor.reconcile(readProfilePatches("dsh", this.profile), requiredIds);
\t\t\t\t\treturn { warnings: [] };
\t\t\t\t}
\t\t\t\tcomposeEntries([readProfilePatches("dsh", this.profile)]);
\t\t\t\treturn { warnings: [] };
\t\t\t}`;
  const targetAppState = `\t\t\t\t\t\t...this.ownerContext.get("hmr") !== void 0 ? { application: "applied" } : {`;
  const replacementAppState = `\t\t\t\t\t\t...(this.ownerContext.get("hmr") !== void 0 || this.ownerContext.get("configEditor") !== void 0) ? { application: "applied" } : {`;
  const targetOverride = `\t\t\t\treturn (await this.listPlugins()).find((item) => item.entryId === id)?.enabled !== enabled && this.ownerContext.get("hmr") !== void 0 ? "overridden" : void 0;`;
  const replacementOverride = `\t\t\t\treturn (await this.listPlugins()).find((item) => item.entryId === id)?.enabled !== enabled && (this.ownerContext.get("hmr") !== void 0 || this.ownerContext.get("configEditor") !== void 0) ? "overridden" : void 0;`;

  if (src.includes(targetReload) && src.includes(targetAppState) && src.includes(targetOverride)) {
    src = src
      .replace(targetReload, replacementReload)
      .replace(targetAppState, replacementAppState)
      .replace(targetOverride, replacementOverride);
    fs.writeFileSync(pmPath, src);
    console.log('[build_dsh_runtime] Patched dsh-plugin-manager for configEditor live reconcile without hmr');
  } else {
    console.warn('[build_dsh_runtime] WARNING: Could not patch dsh-plugin-manager live reconcile targets');
  }
}

const MOBILE_TRIM_DISABLED_IDS = [
  'otel',
  'session-telemetry-otel',
  'desktop-product-telemetry',
  'product-analytics',
  'hmr',
  'client-hmr',
  'office-kit',
  'skill-office',
  'action-cards',
  'client-ui-action-cards',
  'creation-recommendations',
  'client-ui-creation-recommendations',
  'plugin-recommendations',
  'client-ui-plugin-recommendations',
  'open-in-app',
  'ui-open-in-app',
  'pwsh-sandbox',
  'tool-pwsh',
  'plugin-package-inventory-deepseek',
  'message-feedback',
  'ui-message-feedback',
  'directory-picker',
  'ui-shortcuts',
  'ui-sidebar-terminal',
  'terminal-controller',
  'harness-dev-context',
  'ui-cordis',
  'session-log-download',
  'ui-trajectory',
  'cli-account',
  'remote-connection',
  'ui-settings-shell',
  'ui-settings-session-log',
  'entry-customization',
  'ui-workflow-run',
  'agent-team',
  'tool-agent-team',
  'ui-agent-team',
  'ui-account-notifications',
  'session-turn-outline',
  'ui-session-panel',
];

function findEsbuildBin() {
  const npmCacheNpx = path.join(os.homedir(), '.npm/_npx');
  if (fs.existsSync(npmCacheNpx)) {
    for (const dir of fs.readdirSync(npmCacheNpx)) {
      const candidate = path.join(npmCacheNpx, dir, 'node_modules/.bin/esbuild');
      if (fs.existsSync(candidate)) {
        return candidate;
      }
    }
  }
  return null;
}

function prebundleActiveCordisPlugins(stagingDir, nodeModulesDir) {
  const loaderPath = path.join(nodeModulesDir, '@deepseek-ai/cordis-plugin-loader/lib/index.js');
  if (!fs.existsSync(loaderPath)) {
    throw new Error(`cordis-plugin-loader not found at ${loaderPath}`);
  }
  const origLoader = fs.readFileSync(loaderPath, 'utf8');

  // Step 1: Discover active Cordis plugin imports using the trimmed mobile profile config
  const probeDir = fs.mkdtempSync(path.join(os.tmpdir(), 'swai-dsh-probe-'));
  let importedPlugins = [];
  try {
    const dshHome = path.join(probeDir, '.dsh');
    const webProfileDir = path.join(dshHome, 'profiles', 'web');
    fs.mkdirSync(webProfileDir, { recursive: true });
    fs.writeFileSync(
      path.join(webProfileDir, 'package.json'),
      JSON.stringify(
        {
          name: 'dsh-profile-web',
          private: true,
          dsh: {
            profile: {
              bundles: [
                '@deepseek-ai/dsh-base',
                '@deepseek-ai/dsh-web-app',
                '@deepseek-ai/dsh-client-ui-connectors',
              ],
            },
          },
        },
        null,
        2
      ) + '\n'
    );
    fs.writeFileSync(
      path.join(dshHome, 'cordis.patch.yml'),
      MOBILE_TRIM_DISABLED_IDS.map((id) => `- id: ${id}\n  disabled: true`).join('\n') + '\n'
    );
    const preloadPath = path.join(probeDir, 'probe-preload.cjs');
    fs.writeFileSync(
      preloadPath,
      `const Mod = require('module');
const origReq = Mod.prototype.require;
Mod.prototype.require = function(id) {
  if (id === 'node-addon-require-builtin') {
    return {
      requireBuiltin(mid) {
        try { return origReq.call(this, mid); } catch (e) {
          return origReq.call(this, mid.startsWith('internal/') ? mid : 'internal/' + mid);
        }
      },
      isAllowedInternalId() { return true; },
      getBindingInfo() { return { backend: 'native-internal', abi: 'v24' }; }
    };
  }
  return origReq.apply(this, arguments);
};
const origOut = process.stdout.write.bind(process.stdout);
let done = false;
process.stdout.write = function(chunk, ...rest) {
  const s = typeof chunk === 'string' ? chunk : chunk.toString();
  if (!done && s.includes('http://127.0.0.1:')) {
    done = true;
    setTimeout(() => process.exit(0), 20);
  }
  return origOut(chunk, ...rest);
};
`
    );
    fs.writeFileSync(
      loaderPath,
      origLoader.replace(
        'import(name, getOuterStack) {',
        'import(name, getOuterStack) { process.stderr.write("SWAI_IMPORT:" + name + "\\n");'
      )
    );
    const probeRes = spawnSync(
      process.execPath,
      [
        '--jitless',
        '--expose-internals',
        '-r',
        preloadPath,
        path.join(nodeModulesDir, '@deepseek-ai/dsh/lib/bin.js'),
        'web',
        '--host',
        '127.0.0.1',
        '--port',
        '0',
        '--no-open',
      ],
      {
        cwd: probeDir,
        env: { ...process.env, HOME: probeDir, DSH_HOME: dshHome, NODE_PATH: nodeModulesDir },
        encoding: 'utf8',
        timeout: 30000,
      }
    );
    if (!probeRes.stdout || !probeRes.stdout.includes('http://127.0.0.1:')) {
      throw new Error(`Cordis plugin discovery probe failed (status=${probeRes.status}):\n${probeRes.stderr}`);
    }
    importedPlugins = [...new Set(
      (probeRes.stderr || '')
        .split('\n')
        .filter((l) => l.startsWith('SWAI_IMPORT:'))
        .map((l) => l.slice('SWAI_IMPORT:'.length).trim())
        .filter(Boolean)
    )];
  } finally {
    fs.writeFileSync(loaderPath, origLoader);
    rmRf(probeDir);
  }

  // Step 2: Select pure-ESM single-entry @deepseek-ai/* plugins (preserving shared singletons & runtime-patched pkgs)
  const exclude = new Set([
    '@deepseek-ai/dsh',
    '@deepseek-ai/dsh-app-boot',
    '@deepseek-ai/dsh-official-bundles',
    '@deepseek-ai/dsh-base',
    '@deepseek-ai/dsh-web-app',
    '@deepseek-ai/dsh-working-directory',
    '@deepseek-ai/dsh-tool-fs-search',
    '@deepseek-ai/dsh-fs-local',
    '@deepseek-ai/dsh-attachment-local',
    '@deepseek-ai/dsh-host-authentication-token',
    '@deepseek-ai/dsh-client-connection',
    '@deepseek-ai/dsh-host-frontend-static',
    '@deepseek-ai/dsh-client-modules',
    '@deepseek-ai/dsh-web-frontend',
    '@deepseek-ai/dsh-tools',
    '@deepseek-ai/dsh-session-store',
    '@deepseek-ai/dsh-plugin-manager',
    '@deepseek-ai/cordis',
    '@deepseek-ai/cordis-plugin-loader',
    '@deepseek-ai/cordis-plugin-group',
    '@deepseek-ai/cordis-plugin-include',
    '@deepseek-ai/schemastery',
    '@deepseek-ai/cosmokit',
  ]);

  const bundleSpecs = [];
  for (const spec of importedPlugins) {
    if (!spec.startsWith('@deepseek-ai/')) continue;
    const parts = spec.split('/');
    if (parts.length !== 2) continue;
    const pkgName = `${parts[0]}/${parts[1]}`;
    if (exclude.has(pkgName)) continue;
    const entry = path.join(nodeModulesDir, pkgName, 'lib/index.js');
    if (!fs.existsSync(entry)) continue;
    const src = fs.readFileSync(entry, 'utf8');
    if (src.includes('import.meta.url') || src.includes('import.meta.dirname') || src.includes('createRequire')) {
      continue;
    }
    const pj = JSON.parse(fs.readFileSync(path.join(nodeModulesDir, pkgName, 'package.json'), 'utf8'));
    const exp = pj.exports?.['.'];
    const target = typeof exp === 'string' ? exp : (exp?.import || exp?.default || pj.main);
    if (target !== './lib/index.js' && target !== 'lib/index.js') continue;
    bundleSpecs.push(spec);
  }

  const candidateSet = new Set(bundleSpecs);

  // Exclude any @deepseek-ai/* package imported by an unbundled package or bridge script
  // (iterated to a fixed point) to prevent dual-module instances (e.g. private-field brand
  // checks like Session.#appendRecord failing with "Receiver must be an instance of class Session").
  const importRe = /(?:from|import|require)\s*(?:\(\s*)?["'](@deepseek-ai\/[a-z0-9-]+)(?:\/[^"']*)?["']/g;
  function scanPkgImports(dir, out) {
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const fullPath = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (entry.name === 'node_modules') continue;
        scanPkgImports(fullPath, out);
      } else if (entry.isFile() && /\.(m?js|cjs)$/.test(entry.name)) {
        const content = fs.readFileSync(fullPath, 'utf8');
        for (const match of content.matchAll(importRe)) {
          out.add(match[1]);
        }
      }
    }
  }

  const pkgImports = new Map();
  for (const scope of ['@deepseek-ai', '@changfenhuang']) {
    const scopeDir = path.join(nodeModulesDir, scope);
    if (!fs.existsSync(scopeDir)) continue;
    for (const sub of fs.readdirSync(scopeDir)) {
      const fullName = `${scope}/${sub}`;
      const deps = new Set();
      scanPkgImports(path.join(scopeDir, sub), deps);
      deps.delete(fullName);
      pkgImports.set(fullName, deps);
    }
  }
  const wbAsrNmDir = path.join(nodeModulesDir, 'dsh-voice-input-wb-asr');
  if (fs.existsSync(wbAsrNmDir)) {
    const deps = new Set();
    scanPkgImports(wbAsrNmDir, deps);
    pkgImports.set('dsh-voice-input-wb-asr', deps);
  }
  const bridgeDir = path.join(stagingDir, 'bridge');
  if (fs.existsSync(bridgeDir)) {
    const bridgeDeps = new Set();
    for (const f of fs.readdirSync(bridgeDir)) {
      if (f === 'dsh-plugins-bundle.mjs' || !/\.(m?js|cjs)$/.test(f)) continue;
      const fullPath = path.join(bridgeDir, f);
      if (!fs.statSync(fullPath).isFile()) continue;
      const content = fs.readFileSync(fullPath, 'utf8');
      for (const match of content.matchAll(importRe)) {
        bridgeDeps.add(match[1]);
      }
    }
    pkgImports.set('__bridge__', bridgeDeps);
  }

  const excludedShared = [];
  let changed = true;
  while (changed) {
    changed = false;
    for (const [importer, deps] of pkgImports) {
      if (candidateSet.has(importer)) continue;
      for (const dep of deps) {
        if (candidateSet.has(dep)) {
          candidateSet.delete(dep);
          excludedShared.push(dep);
          changed = true;
        }
      }
    }
  }
  if (excludedShared.length > 0) {
    console.log(`[build_dsh_runtime] Kept ${excludedShared.length} shared @deepseek-ai packages external to avoid dual-module instances`);
  }

  const finalBundleSpecs = bundleSpecs.filter((s) => candidateSet.has(s));

  const bundleEntryPath = path.join(stagingDir, '_swai_plugins_bundle_entry.mjs');
  const outBundlePath = path.join(stagingDir, 'bridge/dsh-plugins-bundle.mjs');
  fs.mkdirSync(path.dirname(outBundlePath), { recursive: true });
  const entryCode = finalBundleSpecs.map((s, i) => `import * as m_${i} from ${JSON.stringify(s)};`).join('\n')
    + '\nexport const PREBUNDLED_PLUGINS = {\n'
    + finalBundleSpecs.map((s, i) => `  ${JSON.stringify(s)}: m_${i},`).join('\n')
    + '\n};\n';
  fs.writeFileSync(bundleEntryPath, entryCode);

  const bundleSet = new Set(finalBundleSpecs);
  const externals = ['node:*'];
  for (const top of fs.readdirSync(nodeModulesDir)) {
    if (top.startsWith('.')) continue;
    if (top === '@deepseek-ai') {
      for (const sub of fs.readdirSync(path.join(nodeModulesDir, top))) {
        const full = `@deepseek-ai/${sub}`;
        if (!bundleSet.has(full)) externals.push(full, `${full}/*`);
      }
    } else if (top.startsWith('@')) {
      for (const sub of fs.readdirSync(path.join(nodeModulesDir, top))) {
        externals.push(`${top}/${sub}`, `${top}/${sub}/*`);
      }
    } else {
      externals.push(top, `${top}/*`);
    }
  }

  const esbuildArgs = [
    bundleEntryPath,
    '--bundle',
    '--format=esm',
    '--platform=node',
    '--target=node24',
    '--minify-whitespace',
    '--minify-syntax',
    `--outfile=${outBundlePath}`,
    ...externals.map((e) => `--external:${e}`),
  ];
  const cachedEsbuild = findEsbuildBin();
  try {
    if (cachedEsbuild) {
      execFileSync(cachedEsbuild, esbuildArgs, { cwd: stagingDir, stdio: 'inherit' });
    } else {
      execFileSync('npx', ['--yes', 'esbuild', ...esbuildArgs], { cwd: stagingDir, stdio: 'inherit' });
    }
  } finally {
    rmRf(bundleEntryPath);
  }

  // Step 3: Hook cordis-plugin-loader with lazy import (prevents circular ESM initialization)
  const hookHeader = `/* SWAI_PREBUNDLED_PLUGINS */
const __SWAI_BUNDLED_SET = new Set(${JSON.stringify(finalBundleSpecs)});
let __swaiBundleP = null;
function __swaiLoadBundled(name) {
\tif (!__swaiBundleP) __swaiBundleP = import("../../../../bridge/dsh-plugins-bundle.mjs").then((m) => m.PREBUNDLED_PLUGINS);
\treturn __swaiBundleP.then((map) => map[name]);
}
`;
  const targetImportMethod = 'import(name, getOuterStack) {';
  if (!origLoader.includes(targetImportMethod)) {
    throw new Error('Could not find import(name, getOuterStack) in cordis-plugin-loader');
  }
  const hookedLoader = hookHeader + origLoader.replace(
    targetImportMethod,
    `${targetImportMethod}\n\t\tif (__SWAI_BUNDLED_SET.has(name)) return __swaiLoadBundled(name);`
  );
  fs.writeFileSync(loaderPath, hookedLoader);

  const bundleKb = (fs.statSync(outBundlePath).size / 1024).toFixed(1);
  console.log(`[build_dsh_runtime] Pre-bundled ${finalBundleSpecs.length}/${importedPlugins.length} active plugins -> bridge/dsh-plugins-bundle.mjs (${bundleKb} KB)`);
}

function measureTree(dir) {
  let files = 0;
  let bytes = 0;
  function walk(cur) {
    for (const entry of fs.readdirSync(cur, { withFileTypes: true })) {
      const full = path.join(cur, entry.name);
      if (entry.isDirectory()) {
        walk(full);
      } else if (entry.isFile()) {
        files++;
        bytes += fs.statSync(full).size;
      }
    }
  }
  walk(dir);
  return { files, bytes };
}

function mergeGenui(staging, genuiStaging) {
  const genuiNm = path.join(genuiStaging, 'node_modules');
  const mainNm = path.join(staging, 'node_modules');
  for (const entry of fs.readdirSync(genuiNm, { withFileTypes: true })) {
    if (entry.name.startsWith('.')) continue;
    if (entry.name.startsWith('@')) {
      if (entry.name === '@deepseek-ai') continue;
      const scopeSrc = path.join(genuiNm, entry.name);
      const scopeDst = path.join(mainNm, entry.name);
      fs.mkdirSync(scopeDst, { recursive: true });
      for (const sub of fs.readdirSync(scopeSrc, { withFileTypes: true })) {
        const subDst = path.join(scopeDst, sub.name);
        if (!fs.existsSync(subDst)) {
          fs.cpSync(path.join(scopeSrc, sub.name), subDst, { recursive: true });
        }
      }
    } else {
      const dst = path.join(mainNm, entry.name);
      if (!fs.existsSync(dst)) {
        fs.cpSync(path.join(genuiNm, entry.name), dst, { recursive: true });
      }
    }
  }
}
function prepareMobile(staging) {
  // Copy vendored dsh-voice-input-wb-asr plugin into runtime node_modules
  let wbAsrVersion = null;
  if (fs.existsSync(WB_ASR_VENDOR_DIR)) {
    const wbAsrDst = path.join(staging, 'node_modules/dsh-voice-input-wb-asr');
    if (fs.existsSync(wbAsrDst)) throw new Error("Expected fresh staging");
    fs.cpSync(WB_ASR_VENDOR_DIR, wbAsrDst, { recursive: true });
    const wbPkg = JSON.parse(fs.readFileSync(path.join(wbAsrDst, 'package.json'), 'utf8'));
    wbAsrVersion = wbPkg.version || '0.10.1';
    console.log(`[build_dsh_runtime] Bundled vendored dsh-voice-input-wb-asr@${wbAsrVersion}`);
  }

  // Copy bridge scripts
  const bridgeDest = path.join(staging, 'bridge');
  fs.mkdirSync(bridgeDest, { recursive: true });
  if (fs.existsSync(BRIDGE_SRC_DIR)) {
    for (const name of fs.readdirSync(BRIDGE_SRC_DIR)) {
      const src = path.join(BRIDGE_SRC_DIR, name);
      if (fs.statSync(src).isFile()) {
        fs.copyFileSync(src, path.join(bridgeDest, name));
      }
    }
  }
  for (const topFile of ['cdp-driver.mjs', 'wechat-formatter.mjs', 'wechat-poster.mjs']) {
    const srcPath = path.join(bridgeDest, topFile);
    if (fs.existsSync(srcPath)) {
      fs.copyFileSync(srcPath, path.join(staging, topFile));
    }
  }

  // Pre-stub flock.js for OpenHarmony compatibility
  const flockPath = path.join(staging, 'node_modules/@deepseek-ai/node-addon-system/lib/flock.js');
  if (fs.existsSync(flockPath)) {
    fs.writeFileSync(
      flockPath,
      'export function tryLockExclusive(_fd) { return Promise.resolve(); }\n' +
        'export const __esModule = true;\n' +
        'export default { tryLockExclusive };\n'
    );
    console.log('[build_dsh_runtime] Pre-stubbed node-addon-system/lib/flock.js');
  }

  // Register bundled @changfenhuang/dsh-genui and dsh-voice-input-wb-asr in @deepseek-ai/dsh/package.json
  // so dsh plugin-manager recognizes them as installation-shipped bundles resolved from runtime node_modules.
  const dshPkgPath = path.join(staging, 'node_modules/@deepseek-ai/dsh/package.json');
  if (fs.existsSync(dshPkgPath)) {
    const dshPkg = JSON.parse(fs.readFileSync(dshPkgPath, 'utf8'));
    dshPkg.dependencies = dshPkg.dependencies || {};
    dshPkg.dependencies['@changfenhuang/dsh-genui'] = '0.18.0';
    if (wbAsrVersion) {
      dshPkg.dependencies['dsh-voice-input-wb-asr'] = wbAsrVersion;
    }
    fs.writeFileSync(dshPkgPath, JSON.stringify(dshPkg, null, 2) + '\n');
    console.log('[build_dsh_runtime] Registered @changfenhuang/dsh-genui & dsh-voice-input-wb-asr in @deepseek-ai/dsh/package.json');
  }
  // Allow bundled @changfenhuang/dsh-genui@0.18.0 to load on dsh 0.3.x without manual exemption
  const genuiPkgPath = path.join(staging, 'node_modules/@changfenhuang/dsh-genui/package.json');
  if (fs.existsSync(genuiPkgPath)) {
    const genuiPkg = JSON.parse(fs.readFileSync(genuiPkgPath, 'utf8'));
    if (genuiPkg.engines && typeof genuiPkg.engines.dsh === 'string' && !genuiPkg.engines.dsh.includes('0.3.0-alpha.1')) {
      genuiPkg.engines.dsh = `${genuiPkg.engines.dsh} || >=0.3.0-alpha.1 <0.4.0`;
      fs.writeFileSync(genuiPkgPath, JSON.stringify(genuiPkg, null, 2) + '\n');
      console.log('[build_dsh_runtime] Updated @changfenhuang/dsh-genui engines.dsh for 0.3.x compatibility');
    }
  }

  // Patch frontend-static for immutable /assets/* caching, blank session permission sync,
  // plugin-manager live reconcile without hmr (for connectors/MCP switches), & pre-bundle active Cordis plugins
  patchFrontendStaticCache(path.join(staging, 'node_modules'));
  patchBlankSessionPermissionSync(path.join(staging, 'node_modules'));
  patchPluginManagerLiveReconcile(path.join(staging, 'node_modules'));
}
function main() {
  const staging = fs.mkdtempSync(path.join(os.tmpdir(), 'swai-dsh-runtime-'));
  console.log(`[build_dsh_runtime] Staging @deepseek-ai/dsh@${dshVersion} in ${staging}`);

  try {
    const pkgJson = {
      dependencies: {
        '@deepseek-ai/dsh': dshVersion,
        debug: '4.4.3',
        ms: '2.1.3',
        zod: '4.6.6',
      },
    };
    fs.writeFileSync(path.join(staging, 'package.json'), JSON.stringify(pkgJson, null, 2) + '\n');

    console.log('[build_dsh_runtime] Running npm install --ignore-scripts --omit=optional --install-strategy=hoisted ...');
    execFileSync(
      'npm',
      ['install', '--no-audit', '--no-fund', '--ignore-scripts', '--omit=optional', '--install-strategy=hoisted'],
      { cwd: staging, stdio: 'inherit' }
    );

    // Install @changfenhuang/dsh-genui in an isolated temp dir with --legacy-peer-deps so its
    // 0.2.x peerDependency ranges neither duplicate @deepseek-ai/* packages nor prune dsh's own peerDeps.
    const genuiStaging = fs.mkdtempSync(path.join(os.tmpdir(), 'swai-dsh-genui-'));
    try {
      fs.writeFileSync(
        path.join(genuiStaging, 'package.json'),
        JSON.stringify({ dependencies: { '@changfenhuang/dsh-genui': '0.18.0' } }, null, 2) + '\n'
      );
      console.log('[build_dsh_runtime] Installing @changfenhuang/dsh-genui@0.18.0 in isolated staging ...');
      execFileSync(
        'npm',
        ['install', '--legacy-peer-deps', '--no-audit', '--no-fund', '--ignore-scripts', '--omit=optional', '--install-strategy=hoisted'],
        { cwd: genuiStaging, stdio: 'inherit' }
      );
      mergeGenui(staging, genuiStaging);
    } finally {
      rmRf(genuiStaging);
    }
    rmRf(path.join(staging, 'package-lock.json'));

    prepareMobile(staging);
    prebundleActiveCordisPlugins(staging, path.join(staging, 'node_modules'));

    // Prune dev-only artifacts & non-target native binaries
    const { removedFiles, removedBytes } = pruneNodeModules(path.join(staging, 'node_modules'));
    console.log(
      `[build_dsh_runtime] Pruned ${removedFiles} dev/map/dts files (${(removedBytes / 1048576).toFixed(1)} MB) + src/docs/foreign prebuilds`
    );

    const stats = measureTree(staging);
    console.log(
      `[build_dsh_runtime] Final staging tree: ${stats.files} files, ${(stats.bytes / 1048576).toFixed(1)} MB uncompressed`
    );

    fs.mkdirSync(path.dirname(OUT_ZIP), { recursive: true });
    rmRf(OUT_ZIP);
    console.log(`[build_dsh_runtime] Compressing to ${OUT_ZIP} ...`);
    execFileSync('zip', ['-qry', OUT_ZIP, '.'], { cwd: staging, stdio: 'inherit' });

    const zipSize = fs.statSync(OUT_ZIP).size;
    console.log(`[build_dsh_runtime] Done: ${OUT_ZIP} (${(zipSize / 1048576).toFixed(2)} MB)`);
  } finally {
    rmRf(staging);
  }
}

// Fresh inputs only. Do not execute installed plugins on the PC, prune, or clean up.
function packagePrepared(root) {
  const staging = path.join(root, 'mobile');
  const archive = path.join(root, 'swai-dsh.zip');
  if (fs.existsSync(archive)) throw new Error('Choose a fresh output path');
  fs.mkdirSync(staging);
  const modules = path.join(root, 'runtime', 'node_modules');
  const skip = new Set(['@deepseek-ai/libreoffice-kit', '@deepseek-ai/libreoffice-kit-wasm',
    '@vscode/ripgrep', '@vscode/ripgrep-arm64', '@vscode/ripgrep-x64', '@img', '@koromix',
    'sharp', 'koffi', 'sherpa-onnx-node', 'node-pty/third_party/conpty']);
  fs.cpSync(modules, path.join(staging, 'node_modules'), {
    recursive: true, force: false, errorOnExist: true,
    filter(source) {
      const name = path.relative(modules, source).split(path.sep).join('/');
      if (fs.lstatSync(source).isSymbolicLink()) throw new Error('Unexpected symlink');
      return !skip.has(name) && !/^sherpa-onnx-/.test(name)
        && !/^node-pty\/prebuilds\/(?!linux-arm64)/.test(name)
        && !/\.(map|d\.ts|d\.mts|d\.cts|tsbuildinfo)$/i.test(name);
    }
  });
  fs.copyFileSync(path.join(root, 'runtime', 'package.json'), path.join(staging, 'package.json'));
  mergeGenui(staging, path.join(root, 'genui'));
  prepareMobile(staging);
  console.log('Prepared mobile runtime. Next run New-DshArchive.ps1.');
}

if (process.argv[2] === '--prepared') {
  if (process.argv.length !== 4) throw new Error('Pass the prepared dependencies directory');
  packagePrepared(path.resolve(process.argv[3]));
} else {
  main();
}
