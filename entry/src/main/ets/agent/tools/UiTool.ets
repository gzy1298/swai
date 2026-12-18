/*
 * Unified Native HarmonyOS UI Automation Tool (`ui`).
 * Tree-first perception with state reuse (zero redundant double-dump), direct-file CoreVision OCR
 * fallback, RichEditor-safe Chinese text entry, local multi-step micro-plan execution (`run_sequence`),
 * and zero-token local waiting (`wait_for_ui`).
 */
import common from '@ohos.app.ability.common';
import type Want from '@ohos.app.ability.Want';
import { AbilityConstant, StartOptions } from '@kit.AbilityKit';
import hilog from '@ohos.hilog';
import { BridgeController } from '../../common/BridgeController';
import { BrowserManager } from '../../browser/BrowserManager';
import { CapsuleScreenRect, ThinkingCapsuleManager } from '../../window/ThinkingCapsuleManager';
import { OcrRoiBounds, PhoneOcr } from '../ocr/PhoneOcr';
import { ToolDefinition, ToolFunctionDefinition, ToolParameters, ToolProperty, ToolResult } from '../types';
import { UiLayoutParser, UiNode, UiNodeQuery, UiTreeParseResult } from './UiLayoutParser';

const LAYOUT_DUMP_PATH: string = '/data/local/tmp/sw_ui_layout.json';
const TREE_CACHE_TTL_MS: number = 8000;
const POST_ACTION_SETTLE_MS: number = 150;
const SEQUENCE_DEFAULT_DELAY_MS: number = 150;
const LAUNCH_SETTLE_MS: number = 350;
const CLONE_CHOOSER_SETTLE_MS: number = 450;
const CAREFUL_BUNDLES: Set<string> = new Set<string>([
  'com.tencent.wechat',
  'com.xingin.xhs_hos',
  'com.alipay.mobile.client',
  'com.sankuai.hmeituan',
  'com.taobao.taobao4hmos'
]);

export class UiTool {
  private static lastTree: UiTreeParseResult | null = null;
  private static lastTreeMs: number = 0;
  private static lastTreeBundle: string = '';
  private static lastScreenW: number = 1256;
  private static lastScreenH: number = 2760;
  private static lastActionMsByBundle: Map<string, number> = new Map();
  private static mainAbilityCache: Map<string, string> = new Map();
  private static supportsMergeFalse: boolean | null = null;

  static getDefinition(): ToolDefinition {
    const props: Record<string, ToolProperty> = {
      'action': new ToolProperty(
        'string',
        'UI action: "dump_tree", "find_and_click", "click_point", "input_text", "run_sequence", "ocr", "wait_for_ui", "swipe", "back", "home", "launch_app", "list_apps", or "show_browser_overlay".'
      ),
      'bundle_name': new ToolProperty('string', 'Target bundle name to launch or isolate layout (e.g. "com.huawei.hmos.notepad").'),
      'ability_name': new ToolProperty('string', 'Target UIAbility name for launch_app (auto-detected if omitted).'),
      'clone_index': new ToolProperty('number', 'For launch_app when "选择打开方式" chooser appears: 0-based index (default 0).'),
      'auto_select_clone': new ToolProperty('boolean', 'For launch_app: auto-select clone_index on "选择打开方式" chooser (default true).'),
      'split_screen': new ToolProperty('boolean', 'For launch_app: launch in split-screen mode (default false).'),
      'ref': new ToolProperty('string', 'Direct element tag from dump_tree / post-action state, e.g. "@4" or "4".'),
      'text': new ToolProperty('string', 'Exact or preferred visible text/hint/description to match.'),
      'contains_text': new ToolProperty('string', 'Case-insensitive substring match against text/hint/description/id.'),
      'id': new ToolProperty('string', 'Component resource id to match.'),
      'type': new ToolProperty('string', 'Component type filter (e.g. "Button", "TextInput", "RichEditor").'),
      'index': new ToolProperty('number', '0-based match index when multiple elements match (default 0).'),
      'clickable_only': new ToolProperty('boolean', 'For dump_tree: only return clickable nodes (default false).'),
      'include_all': new ToolProperty('boolean', 'For dump_tree: include unlabeled container nodes (default false).'),
      'limit': new ToolProperty('number', 'Max nodes or OCR lines to return (default 100 / 60).'),
      'use_ocr': new ToolProperty('boolean', 'For dump_tree: also include CoreVision OCR lines (auto-activates when TreeQuality != full).'),
      'x': new ToolProperty('number', 'Screen X coordinate (for click_point or input_text target).'),
      'y': new ToolProperty('number', 'Screen Y coordinate (for click_point or input_text target).'),
      'click_mode': new ToolProperty('string', 'Click variant: "click" (default), "double", or "long".'),
      'content': new ToolProperty('string', 'UTF-8/Chinese text to type for input_text.'),
      'clear_first': new ToolProperty('boolean', 'For input_text: clear existing field text before typing (default true).'),
      'auto_send': new ToolProperty('boolean', 'For input_text: submit via Enter / Send button after typing (default false).'),
      'direction': new ToolProperty('string', 'Swipe direction: "up", "down", "left", or "right".'),
      'x1': new ToolProperty('number', 'Swipe start X.'),
      'y1': new ToolProperty('number', 'Swipe start Y.'),
      'x2': new ToolProperty('number', 'Swipe end X.'),
      'y2': new ToolProperty('number', 'Swipe end Y.'),
      'duration_ms': new ToolProperty('number', 'Swipe duration in ms (default 320, range 100-3000).'),
      'until_text': new ToolProperty('string', 'For wait_for_ui: regex text to wait for locally via NPU OCR (omit to wait for screen settle).'),
      'timeout_ms': new ToolProperty('number', 'For wait_for_ui: max wait duration in ms (default 25000, max 60000).'),
      'poll_ms': new ToolProperty('number', 'For wait_for_ui: polling interval in ms (default 900, range 450-4000).'),
      'skip_feedback': new ToolProperty('boolean', 'Skip post-action dumpLayout for fast consecutive actions (default false).'),
      'steps': new ToolProperty('array', 'For run_sequence: ordered steps {op: "launch"|"tap"|"type"|"scroll"|"swipe"|"key"|"back"|"home"|"wait"|"assert", ...}.')
    };
    return new ToolDefinition(new ToolFunctionDefinition(
      'ui',
      'Unified native HarmonyOS UI automation tool backed by uitest/uinput and on-device CoreVision OCR. Supports cached @ref clicks, RichEditor Chinese input, local multi-step run_sequence, and zero-token wait_for_ui.',
      new ToolParameters(props, ['action'])
    ));
  }

  private static fail(toolCallId: string, error: string, output: string = ''): ToolResult {
    return { toolCallId: toolCallId, toolName: 'ui', output: output, error: error, isError: true };
  }

  private static ok(toolCallId: string, output: string): ToolResult {
    return { toolCallId: toolCallId, toolName: 'ui', output: output, isError: false };
  }

  private static shellSingleQuote(value: string): string {
    return `'${value.replace(/'/g, "'\\''")}'`;
  }

  private static toOcrRoiBounds(tree?: UiTreeParseResult | null): OcrRoiBounds | undefined {
    if (!tree || !tree.activeWindowBounds || !UiLayoutParser.isSplitScreenLayout(tree)) {
      return undefined;
    }
    const b = tree.activeWindowBounds;
    return { left: b.left, top: b.top, right: b.right, bottom: b.bottom };
  }

  private static toOcrExcludeBounds(tree?: UiTreeParseResult | null): OcrRoiBounds[] {
    const out: OcrRoiBounds[] = [];
    if (tree && tree.overlayExcludeBounds && tree.overlayExcludeBounds.length > 0) {
      for (let i = 0; i < tree.overlayExcludeBounds.length; i++) {
        const b = tree.overlayExcludeBounds[i];
        out.push({ left: b.left, top: b.top, right: b.right, bottom: b.bottom });
      }
      return out;
    }
    const cached: CapsuleScreenRect[] = ThinkingCapsuleManager.getInstance().getExcludeBounds();
    for (let i = 0; i < cached.length; i++) {
      const c = cached[i];
      out.push({ left: c.left, top: c.top, right: c.right, bottom: c.bottom });
    }
    return out;
  }

  private static syncOverlayBoundsFromTree(tree: UiTreeParseResult): void {
    const rects: CapsuleScreenRect[] = [];
    if (tree.overlayExcludeBounds && tree.overlayExcludeBounds.length > 0) {
      for (let i = 0; i < tree.overlayExcludeBounds.length; i++) {
        const b = tree.overlayExcludeBounds[i];
        rects.push({ left: b.left, top: b.top, right: b.right, bottom: b.bottom });
      }
    }
    ThinkingCapsuleManager.getInstance().updateObservedOverlayBounds(rects);
  }

  private static getFreshCachedTree(bundleName?: string, maxAgeMs: number = TREE_CACHE_TTL_MS): UiTreeParseResult | null {
    if (!UiTool.lastTree) {
      return null;
    }
    if (Date.now() - UiTool.lastTreeMs > maxAgeMs) {
      return null;
    }
    const req = (bundleName ?? '').trim();
    if (req.length > 0 && UiTool.lastTree.activeBundle !== req && !UiTool.lastTree.activeBundle.includes(req) &&
      UiTool.lastTreeBundle !== req) {
      return null;
    }
    return UiTool.lastTree;
  }

  private static invalidateTreeCache(): void {
    UiTool.lastTree = null;
    UiTool.lastTreeMs = 0;
  }

  private static async execDumpLayout(bundleName?: string): Promise<string> {
    const reqBundle = (bundleName ?? '').trim();
    const useBundleFallback = reqBundle.length > 0 && reqBundle !== 'com.ohos.sceneboard' && !reqBundle.includes('sceneboard');

    if (UiTool.supportsMergeFalse === true) {
      const cmd = `rm -f ${LAYOUT_DUMP_PATH} && uitest dumpLayout -m false -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1 && cat ${LAYOUT_DUMP_PATH}`;
      const res = await BridgeController.getInstance().exec(cmd, '', 12);
      if (res.ok && res.output.trim().length > 0) {
        return res.output;
      }
      // Graceful fallback if -m false failed transiently
      const fb = await BridgeController.getInstance().exec(
        `rm -f ${LAYOUT_DUMP_PATH} && uitest dumpLayout -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1 && cat ${LAYOUT_DUMP_PATH}`,
        '',
        12
      );
      if (!fb.ok) {
        throw new Error(fb.error.length > 0 ? fb.error : `uitest dumpLayout failed (exit ${fb.exitCode})`);
      }
      return fb.output;
    }

    if (UiTool.supportsMergeFalse === null) {
      // Single-roundtrip probe: prefer `-m false` (disables PiP window merging & occlusion culling),
      // automatically remembering ROM capability and falling back cleanly when unsupported.
      const marker = '__SWAI_M_FALSE_OK__';
      const fallbackCmd = useBundleFallback
        ? `(uitest dumpLayout -b ${UiTool.shellSingleQuote(reqBundle)} -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1 && test -s ${LAYOUT_DUMP_PATH}) || uitest dumpLayout -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1`
        : `uitest dumpLayout -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1`;
      const probeCmd =
        `rm -f ${LAYOUT_DUMP_PATH}; ` +
        `if uitest dumpLayout -m false -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1 && test -s ${LAYOUT_DUMP_PATH}; then ` +
        `echo '${marker}'; cat ${LAYOUT_DUMP_PATH}; ` +
        `else ${fallbackCmd}; cat ${LAYOUT_DUMP_PATH}; fi`;
      const res = await BridgeController.getInstance().exec(probeCmd, '', 12);
      if (!res.ok) {
        throw new Error(res.error.length > 0 ? res.error : `uitest dumpLayout failed (exit ${res.exitCode})`);
      }
      const trimmed = res.output.trimStart();
      if (trimmed.startsWith(marker)) {
        UiTool.supportsMergeFalse = true;
        return trimmed.substring(marker.length).trimStart();
      }
      UiTool.supportsMergeFalse = false;
      return res.output;
    }

    const legacyCmd = useBundleFallback
      ? `rm -f ${LAYOUT_DUMP_PATH} && ((uitest dumpLayout -b ${UiTool.shellSingleQuote(reqBundle)} -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1 && test -s ${LAYOUT_DUMP_PATH}) || uitest dumpLayout -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1) && cat ${LAYOUT_DUMP_PATH}`
      : `rm -f ${LAYOUT_DUMP_PATH} && uitest dumpLayout -p ${LAYOUT_DUMP_PATH} >/dev/null 2>&1 && cat ${LAYOUT_DUMP_PATH}`;
    const res = await BridgeController.getInstance().exec(legacyCmd, '', 12);
    if (!res.ok) {
      throw new Error(res.error.length > 0 ? res.error : `uitest dumpLayout failed (exit ${res.exitCode})`);
    }
    return res.output;
  }

  private static async dumpAndParse(includeAll: boolean = false, bundleName?: string): Promise<UiTreeParseResult> {
    const rawJson = await UiTool.execDumpLayout(bundleName);
    const capsule = ThinkingCapsuleManager.getInstance();
    const capsuleVisible = capsule.isCapsuleVisible();
    const pipWindowId = capsule.getPiPWindowId();
    const fullTree = UiLayoutParser.extractTree(rawJson, includeAll);
    const filtered = UiLayoutParser.filterToTargetWindow(fullTree, bundleName, capsuleVisible, pipWindowId);
    UiTool.syncOverlayBoundsFromTree(filtered);
    if (!includeAll) {
      UiTool.lastTree = filtered;
      UiTool.lastTreeMs = Date.now();
      UiTool.lastTreeBundle = (bundleName ?? '').trim();
    }
    if (filtered.screenWidth > 0 && filtered.screenHeight > 0) {
      UiTool.lastScreenW = filtered.screenWidth;
      UiTool.lastScreenH = filtered.screenHeight;
    }
    return filtered;
  }

  private static async applyAppPace(bundleName?: string): Promise<void> {
    const target = (bundleName ?? '').trim();
    if (target.length === 0 || !CAREFUL_BUNDLES.has(target)) {
      return;
    }
    const now = Date.now();
    const lastMs = UiTool.lastActionMsByBundle.get(target) ?? 0;
    const minGapMs = 280 + Math.floor(Math.random() * 200);
    if (lastMs > 0 && now - lastMs < minGapMs) {
      await new Promise<void>((resolve) => setTimeout(resolve, minGapMs - (now - lastMs)));
    }
    UiTool.lastActionMsByBundle.set(target, Date.now());
  }

  private static async resolveMainAbility(bundleName: string): Promise<string> {
    const cached = UiTool.mainAbilityCache.get(bundleName);
    if (cached && cached.length > 0) {
      return cached;
    }
    try {
      const cmd = `bm dump -n ${UiTool.shellSingleQuote(bundleName)} | grep -E '"(mainAbility|mainElementName)"' | head -n 2`;
      const res = await BridgeController.getInstance().exec(cmd, '', 6);
      if (res.ok && res.output) {
        const m = res.output.match(/"(?:mainAbility|mainElementName)"\s*:\s*"([^"]+)"/);
        if (m && m[1] && m[1].trim().length > 0) {
          const resolved = m[1].trim();
          UiTool.mainAbilityCache.set(bundleName, resolved);
          return resolved;
        }
      }
    } catch (_e) {}
    return 'EntryAbility';
  }

  private static buildQuery(args: Record<string, Object>): UiNodeQuery {
    return {
      ref: args['ref'] !== undefined ? String(args['ref']) : undefined,
      text: typeof args['text'] === 'string' ? args['text'] as string : undefined,
      containsText: typeof args['contains_text'] === 'string' ? args['contains_text'] as string : undefined,
      id: typeof args['id'] === 'string' ? args['id'] as string : undefined,
      nodeType: typeof args['type'] === 'string' ? args['type'] as string : undefined,
      clickableOnly: typeof args['clickable_only'] === 'boolean' ? args['clickable_only'] as boolean : undefined
    };
  }

  private static async runUiClick(x: number, y: number, mode: string): Promise<string> {
    const rx = Math.round(x);
    const ry = Math.round(y);
    const subCmd = mode === 'double' ? 'doubleClick' : (mode === 'long' ? 'longClick' : 'click');
    const capsule = ThinkingCapsuleManager.getInstance();
    let hidCapsule = false;
    if (capsule.pointHitsCapsule(rx, ry, 18)) {
      hidCapsule = await capsule.temporaryHideForAction('click_collision');
    }
    try {
      const cmd = (subCmd === 'click')
        ? `uinput -T -c ${rx} ${ry} >/dev/null 2>&1 || uitest uiInput click ${rx} ${ry} >/dev/null 2>&1`
        : `uitest uiInput ${subCmd} ${rx} ${ry}`;
      const res = await BridgeController.getInstance().exec(cmd, '', 8);
      if (!res.ok) {
        throw new Error(res.error.length > 0 ? res.error : `Command '${cmd}' failed (exit ${res.exitCode})`);
      }
      return `${subCmd} at (${rx}, ${ry})`;
    } finally {
      if (hidCapsule) {
        capsule.restoreAfterTemporaryHide();
      }
    }
  }

  static async execute(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const action = (typeof args['action'] === 'string' ? args['action'] as string : '').trim();
    if (action.length === 0) {
      return UiTool.fail(toolCallId, 'Parameter "action" is required');
    }
    try {
      switch (action) {
        case 'dump_tree':
          return await UiTool.handleDumpTree(toolCallId, args);
        case 'find_and_click':
          return await UiTool.handleFindAndClick(toolCallId, args);
        case 'click_point':
          return await UiTool.handleClickPoint(toolCallId, args);
        case 'input_text':
          return await UiTool.handleInputText(toolCallId, args);
        case 'run_sequence':
          return await UiTool.handleRunSequence(toolCallId, args);
        case 'ocr':
          return await UiTool.handleOcr(toolCallId, args);
        case 'wait_for_ui':
          return await UiTool.handleWaitForUi(toolCallId, args);
        case 'swipe':
          return await UiTool.handleSwipe(toolCallId, args);
        case 'back':
          return await UiTool.handleKeyEvent(toolCallId, 'Back', 2, args['skip_feedback'] === true);
        case 'home':
          return await UiTool.handleKeyEvent(toolCallId, 'Home', 1, args['skip_feedback'] === true);
        case 'launch_app':
          return await UiTool.handleLaunchApp(toolCallId, args);
        case 'list_apps':
          return await UiTool.handleListApps(toolCallId, args);
        case 'show_browser_overlay':
          try { BrowserManager.getInstance().requestShowOverlay(); } catch (_e) {}
          return UiTool.ok(toolCallId, 'Browser view overlay activated and displayed.');
        default:
          return UiTool.fail(toolCallId, `Unknown ui action: ${action}`);
      }
    } catch (err) {
      return UiTool.fail(toolCallId, `UI automation error (${action}): ${err}`);
    }
  }

  private static async handleLaunchApp(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const rawBundle = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : '';
    if (rawBundle.length === 0) {
      return UiTool.fail(toolCallId, 'launch_app requires non-empty "bundle_name".');
    }
    const explicitAbility = typeof args['ability_name'] === 'string' ? (args['ability_name'] as string).trim() : '';
    const ability = explicitAbility.length > 0 ? explicitAbility : await UiTool.resolveMainAbility(rawBundle);
    const wantSplitScreen = args['split_screen'] === true;
    const abilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext');
    const ownBundle = (abilityContext && abilityContext.applicationInfo && abilityContext.applicationInfo.name)
      ? abilityContext.applicationInfo.name
      : 'com.shuwei.shellbridge';
    const isExternalApp = rawBundle !== ownBundle && rawBundle !== 'com.shuwei.shellbridge';

    if (!isExternalApp) {
      ThinkingCapsuleManager.getInstance().onReturningToSelfApp();
    } else if (!wantSplitScreen) {
      const capsule = ThinkingCapsuleManager.getInstance();
      capsule.prepareForExternalApp(rawBundle);
      await capsule.waitUntilCapsuleReadyForBackground();
    }

    let launched = false;
    if (abilityContext && isExternalApp) {
      try {
        const want: Want = { bundleName: rawBundle, abilityName: ability };
        if (wantSplitScreen) {
          const options: StartOptions = {
            windowMode: AbilityConstant.WindowMode.WINDOW_MODE_SPLIT_SECONDARY,
            withAnimation: true
          };
          await abilityContext.startAbility(want, options);
        } else {
          await abilityContext.startAbility(want);
        }
        launched = true;
      } catch (startErr) {
        hilog.warn(0x3201, 'UiTool', 'startAbility failed: %{public}s, falling back to aa start', JSON.stringify(startErr));
      }
    }

    if (!launched) {
      let cmd = `aa start -b ${UiTool.shellSingleQuote(rawBundle)} -a ${UiTool.shellSingleQuote(ability)} -u 100`;
      let res = await BridgeController.getInstance().exec(cmd, '', 12);
      if (!res.ok && explicitAbility === 'EntryAbility') {
        const detected = await UiTool.resolveMainAbility(rawBundle);
        if (detected !== ability) {
          cmd = `aa start -b ${UiTool.shellSingleQuote(rawBundle)} -a ${UiTool.shellSingleQuote(detected)} -u 100`;
          res = await BridgeController.getInstance().exec(cmd, '', 12);
        }
      }
      if (!res.ok) {
        if (isExternalApp && !wantSplitScreen) {
          ThinkingCapsuleManager.getInstance().onExternalLaunchFailed();
        }
        return UiTool.fail(
          toolCallId,
          `Failed to launch app ${rawBundle}/${ability}: ${res.error.length > 0 ? res.error : `exit ${res.exitCode}`}`,
          res.output
        );
      }
    }

    // Single wait + single dump: checks clone chooser AND reuses the exact same tree as launch feedback!
    await new Promise<void>((resolve) => setTimeout(resolve, LAUNCH_SETTLE_MS));
    let autoSelectNote = '';
    let postTree: UiTreeParseResult | null = null;
    try {
      // Omit bundleName here so clone-chooser system dialogs under com.ohos.sceneboard are always visible.
      const rawJson = await UiTool.execDumpLayout(undefined);
      if (rawJson.trim().length > 0) {
        const fullTree = UiLayoutParser.extractTree(rawJson, false);
        const autoSelectClone = args['auto_select_clone'] !== false;
        const hasChooser = isExternalApp && autoSelectClone && fullTree.nodes.some((n: UiNode) =>
          n.text === '选择打开方式' || n.id.includes('AppSelectorExtensionAbility')
        );
        if (hasChooser) {
          const cloneIdx = typeof args['clone_index'] === 'number' && Number.isFinite(args['clone_index'] as number)
            ? Math.max(0, Math.round(args['clone_index'] as number))
            : 0;
          autoSelectNote = await UiTool.clickCloneChooserOption(fullTree, cloneIdx);
          if (autoSelectNote.length > 0) {
            await new Promise<void>((resolve) => setTimeout(resolve, CLONE_CHOOSER_SETTLE_MS));
            postTree = await UiTool.dumpAndParse(false, rawBundle);
          }
        }
        if (!postTree) {
          const capsule = ThinkingCapsuleManager.getInstance();
          const capsuleVisible = capsule.isCapsuleVisible();
          const pipWindowId = capsule.getPiPWindowId();
          postTree = UiLayoutParser.filterToTargetWindow(fullTree, rawBundle, capsuleVisible, pipWindowId);
          UiTool.syncOverlayBoundsFromTree(postTree);
          UiTool.lastTree = postTree;
          UiTool.lastTreeMs = Date.now();
          UiTool.lastTreeBundle = rawBundle;
          if (postTree.screenWidth > 0 && postTree.screenHeight > 0) {
            UiTool.lastScreenW = postTree.screenWidth;
            UiTool.lastScreenH = postTree.screenHeight;
          }
        }
      }
    } catch (_e) {}

    const feedback = postTree ? UiTool.formatPostActionSummary(postTree, null) : '';
    return UiTool.ok(toolCallId, `Launched ${rawBundle} (${ability})${autoSelectNote}.${feedback}`);
  }

  private static async clickCloneChooserOption(fullTree: UiTreeParseResult, cloneIndex: number): Promise<string> {
    const chooserNode = fullTree.nodes.find((n: UiNode) => n.text === '选择打开方式') ||
      fullTree.nodes.find((n: UiNode) => n.id.includes('AppSelectorExtensionAbility'));
    const sheetWinId = chooserNode ? chooserNode.hostWindowId : '';
    const minY = Math.round(fullTree.screenHeight * 0.45);
    const minW = Math.round(fullTree.screenWidth * 0.4);
    const candidates = fullTree.nodes.filter((n: UiNode) => {
      if (!n.clickable) return false;
      if (sheetWinId.length > 0 && n.hostWindowId !== sheetWinId) return false;
      if (sheetWinId.length === 0 && n.bundleName !== 'com.ohos.sceneboard') return false;
      if (n.bounds.cy < minY || n.bounds.width < minW || n.bounds.height < 80 || n.bounds.height > 420) return false;
      const label = (n.text || n.description).trim();
      if (label.length === 0 || label === '选择打开方式' || label === '取消' || label === '关闭') return false;
      return n.type === 'Row' || n.type === 'ListItem' || n.type === 'Column' || n.type === 'Flex';
    });
    if (candidates.length === 0) return '';
    candidates.sort((a: UiNode, b: UiNode) => a.bounds.top - b.bounds.top);
    const pickedIdx = Math.max(0, Math.min(cloneIndex, candidates.length - 1));
    const chosen = candidates[pickedIdx];
    await UiTool.runUiClick(chosen.bounds.cx, chosen.bounds.cy, 'click');
    const chosenLabel = (chosen.text || chosen.description).trim();
    return ` (auto-selected #${pickedIdx + 1} "${chosenLabel}")`;
  }

  private static async handleListApps(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const queryText = (typeof args['text'] === 'string'
      ? (args['text'] as string)
      : (typeof args['contains_text'] === 'string' ? (args['contains_text'] as string) : '')).trim().toLowerCase();
    const res = await BridgeController.getInstance().exec('bm dump -a', '', 15);
    if (!res.ok) {
      return UiTool.fail(toolCallId, res.error.length > 0 ? res.error : `bm dump -a failed (exit ${res.exitCode})`, res.output);
    }
    const bundles: string[] = [];
    const lines = (res.output || '').split('\n');
    for (let i = 0; i < lines.length; i++) {
      const candidate = lines[i].trim();
      if (candidate.length === 0 || candidate.endsWith(':') || candidate.includes(' ')) continue;
      if (queryText.length > 0 && !candidate.toLowerCase().includes(queryText)) continue;
      if (!bundles.includes(candidate)) bundles.push(candidate);
    }
    if (bundles.length === 0) {
      return UiTool.ok(toolCallId, queryText.length > 0 ? `No installed bundle matched "${queryText}".` : 'No installed bundles found.');
    }
    const outLines: string[] = [`Installed Bundles (${bundles.length}):`];
    for (let i = 0; i < bundles.length; i++) {
      const b = bundles[i];
      if (bundles.length <= 5) {
        const ab = await UiTool.resolveMainAbility(b);
        outLines.push(`- ${b} (mainAbility=${ab})`);
      } else {
        outLines.push(`- ${b}`);
      }
    }
    return UiTool.ok(toolCallId, outLines.join('\n'));
  }

  private static async handleDumpTree(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const includeAll = args['include_all'] === true;
    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;
    const rawLimit = typeof args['limit'] === 'number' ? Math.round(args['limit'] as number) : 100;
    const limit = Math.max(1, Math.min(300, rawLimit));
    const tree = await UiTool.dumpAndParse(includeAll, bundleName);
    const matched = UiLayoutParser.filterNodes(tree.nodes, UiTool.buildQuery(args));
    let summary = UiLayoutParser.formatSummary(tree, matched, limit);

    if (args['use_ocr'] === true ||
      tree.treeQuality !== 'full' ||
      (matched.length < 3 && args['text'] === undefined && args['contains_text'] === undefined)) {
      try {
        const ocrRes = await PhoneOcr.recognizeScreen(UiTool.toOcrRoiBounds(tree), UiTool.toOcrExcludeBounds(tree));
        if (ocrRes.ok && ocrRes.lines.length > 0) {
          summary += `\n\n${PhoneOcr.formatSummary(ocrRes, 35)}`;
        }
      } catch (_e) {}
    }
    return UiTool.ok(toolCallId, summary);
  }

  private static selectMatchedNode(tree: UiTreeParseResult, args: Record<string, Object>): UiNode | null {
    if (args['ref'] !== undefined && args['ref'] !== null) {
      const refIdx = parseInt(String(args['ref']).trim().replace(/^@/, ''), 10);
      if (Number.isFinite(refIdx)) {
        const directNode = tree.nodes.find((n: UiNode) => n.index === refIdx);
        if (directNode) return directNode;
      }
    }

    const query = UiTool.buildQuery(args);
    const hasFilter = Boolean(
      (query.text && query.text.trim().length > 0) ||
      (query.containsText && query.containsText.trim().length > 0) ||
      (query.id && query.id.trim().length > 0) ||
      (query.nodeType && query.nodeType.trim().length > 0)
    );
    const index = typeof args['index'] === 'number' && Number.isFinite(args['index'] as number)
      ? Math.max(0, Math.round(args['index'] as number))
      : 0;

    if (!hasFilter) {
      if (args['index'] === undefined) return null;
      return index < tree.nodes.length ? tree.nodes[index] : null;
    }

    const matched = UiLayoutParser.filterNodes(tree.nodes, query);
    if (matched.length > 0) {
      if (!query.nodeType || !query.nodeType.toLowerCase().includes('textinput')) {
        matched.sort((a: UiNode, b: UiNode) => {
          const aIsInput = a.type === 'TextInput' || a.type === 'TextArea' || a.type === 'SearchField' || a.type === 'RichEditor';
          const bIsInput = b.type === 'TextInput' || b.type === 'TextArea' || b.type === 'SearchField' || b.type === 'RichEditor';
          if (aIsInput && !bIsInput) return 1;
          if (!aIsInput && bIsInput) return -1;
          return 0;
        });
      }
      if (index < matched.length) {
        return matched[index];
      }
    }
    return null;
  }

  private static async handleFindAndClick(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;
    const query = UiTool.buildQuery(args);
    const hasAnyFilter = Boolean(
      args['ref'] !== undefined || query.text || query.containsText || query.id || query.nodeType || args['index'] !== undefined
    );
    if (!hasAnyFilter) {
      return UiTool.fail(toolCallId, 'find_and_click requires at least one selector: ref, text, contains_text, id, type, or index.');
    }

    // State reuse: use cached tree for @ref (prevents index drift AND skips 1.2s pre-dump!) or fresh selectors.
    let tree: UiTreeParseResult | null = args['fresh'] === true ? null : UiTool.getFreshCachedTree(bundleName);
    let target: UiNode | null = tree ? UiTool.selectMatchedNode(tree, args) : null;
    if (!target) {
      tree = await UiTool.dumpAndParse(false, bundleName);
      target = UiTool.selectMatchedNode(tree, args);
    }

    const mode = typeof args['click_mode'] === 'string' ? args['click_mode'] as string : 'click';
    const skipFeedback = args['skip_feedback'] === true;

    if (target === null && tree) {
      // Direct-file CoreVision OCR fallback when target text isn't exposed in the accessibility tree
      const queryText = (query.text || query.containsText || '').trim().toLowerCase();
      if (queryText.length > 0) {
        try {
          const ocrRes = await PhoneOcr.recognizeScreen(UiTool.toOcrRoiBounds(tree), UiTool.toOcrExcludeBounds(tree));
          if (ocrRes.ok && ocrRes.lines.length > 0) {
            const matchedLine = ocrRes.lines.find((l) => l.text.toLowerCase().includes(queryText));
            if (matchedLine) {
              await UiTool.applyAppPace(tree.activeBundle || bundleName);
              const clickMsg = await UiTool.runUiClick(matchedLine.cx, matchedLine.cy, mode);
              let feedback = '';
              if (skipFeedback) {
                UiTool.invalidateTreeCache();
              } else {
                feedback = await UiTool.capturePostActionFeedback(tree.activeBundle || bundleName, tree);
              }
              return UiTool.ok(
                toolCallId,
                `[OCR Match] Clicked "${matchedLine.text}" at (${matchedLine.cx},${matchedLine.cy}) -> ${clickMsg}${feedback}`
              );
            }
          }
        } catch (_e) {}
      }
      const preview = UiLayoutParser.formatSummary(tree, UiLayoutParser.filterNodes(tree.nodes, { clickableOnly: true }), 30);
      return UiTool.fail(toolCallId, 'No matching UI element found for find_and_click.', preview);
    }

    if (!target || !tree) {
      return UiTool.fail(toolCallId, 'No matching UI element found.');
    }

    await UiTool.applyAppPace(target.bundleName || tree.activeBundle || bundleName);
    const clickMsg = await UiTool.runUiClick(target.bounds.cx, target.bounds.cy, mode);
    if (target.text === '发送' || target.description === '发送') {
      try {
        await BridgeController.getInstance().exec('uitest uiInput keyEvent 2054 >/dev/null 2>&1', '', 4);
      } catch (_e) {}
    }
    let feedback = '';
    if (skipFeedback) {
      UiTool.invalidateTreeCache();
    } else {
      feedback = await UiTool.capturePostActionFeedback(target.bundleName || tree.activeBundle || bundleName, tree);
    }
    return UiTool.ok(toolCallId, `Clicked -> ${clickMsg}\nElement: ${UiLayoutParser.formatNodeLine(target)}${feedback}`);
  }

  private static async handleClickPoint(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const x = args['x'];
    const y = args['y'];
    if (typeof x !== 'number' || typeof y !== 'number' || !Number.isFinite(x) || !Number.isFinite(y)) {
      return UiTool.fail(toolCallId, 'click_point requires numeric x and y coordinates.');
    }
    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;
    const beforeTree = UiTool.getFreshCachedTree(bundleName);
    await UiTool.applyAppPace(bundleName);
    const mode = typeof args['click_mode'] === 'string' ? args['click_mode'] as string : 'click';
    const clickMsg = await UiTool.runUiClick(x, y, mode);
    if (args['skip_feedback'] === true) {
      UiTool.invalidateTreeCache();
      return UiTool.ok(toolCallId, clickMsg);
    }
    const feedback = await UiTool.capturePostActionFeedback(bundleName, beforeTree);
    return UiTool.ok(toolCallId, `${clickMsg}${feedback}`);
  }

  private static findEditableNode(nodes: UiNode[]): UiNode | undefined {
    return nodes.find((n: UiNode) =>
      n.type === 'TextInput' || n.type === 'TextArea' || n.type === 'SearchField' || n.type === 'RichEditor' ||
      n.id.toLowerCase().includes('editor') || n.hint.length > 0
    );
  }

  private static async handleInputText(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const content = typeof args['content'] === 'string'
      ? (args['content'] as string)
      : (typeof args['text'] === 'string' ? (args['text'] as string) : '');
    if (content.length === 0) {
      return UiTool.fail(toolCallId, 'input_text requires non-empty "content" string.');
    }

    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;
    let targetX: number | undefined = typeof args['x'] === 'number' && Number.isFinite(args['x'] as number)
      ? Math.round(args['x'] as number) : undefined;
    let targetY: number | undefined = typeof args['y'] === 'number' && Number.isFinite(args['y'] as number)
      ? Math.round(args['y'] as number) : undefined;
    let matchedSummary = '';
    let beforeTree: UiTreeParseResult | null = UiTool.getFreshCachedTree(bundleName);

    if (targetX === undefined || targetY === undefined) {
      const hasSelector = args['ref'] !== undefined || typeof args['id'] === 'string' ||
        typeof args['contains_text'] === 'string' || typeof args['type'] === 'string' ||
        (typeof args['content'] === 'string' && typeof args['text'] === 'string');

      if (!beforeTree) {
        beforeTree = await UiTool.dumpAndParse(false, bundleName);
      }
      let chosen: UiNode | null = hasSelector ? UiTool.selectMatchedNode(beforeTree, args) : null;
      if (!chosen && !hasSelector) {
        chosen = UiTool.findEditableNode(beforeTree.nodes) ?? null;
      }
      if (!chosen) {
        beforeTree = await UiTool.dumpAndParse(false, bundleName);
        chosen = hasSelector ? UiTool.selectMatchedNode(beforeTree, args) : (UiTool.findEditableNode(beforeTree.nodes) ?? null);
      }
      if (chosen) {
        targetX = chosen.bounds.cx;
        targetY = chosen.bounds.cy;
        matchedSummary = ` into ${UiLayoutParser.formatNodeLine(chosen)}`;
      }
    }

    const activePkg = (beforeTree && beforeTree.activeBundle) ? beforeTree.activeBundle : bundleName;
    await UiTool.applyAppPace(activePkg);

    const clearFirst = args['clear_first'] !== false;
    const sanitizedText = content.replace(/\r?\n/g, ' ');
    const quoted = UiTool.shellSingleQuote(sanitizedText);
    const cmds: string[] = [];
    if (clearFirst && targetX !== undefined && targetY !== undefined) {
      cmds.push(`uinput -T -c ${targetX} ${targetY} >/dev/null 2>&1`);
      cmds.push(`uitest uiInput keyEvent 2072 2017 >/dev/null 2>&1 && uitest uiInput keyEvent 2055 >/dev/null 2>&1`);
    }
    if (targetX !== undefined && targetY !== undefined) {
      cmds.push(`uitest uiInput inputText ${targetX} ${targetY} ${quoted}`);
    } else {
      cmds.push(`uitest uiInput text ${quoted}`);
    }
    if (args['auto_send'] === true) {
      cmds.push(`uitest uiInput keyEvent 2054 >/dev/null 2>&1`);
    }

    const res = await BridgeController.getInstance().exec(cmds.join(' && '), '', 15);
    if (!res.ok) {
      return UiTool.fail(toolCallId, res.error.length > 0 ? res.error : `uitest input failed (exit ${res.exitCode})`, res.output);
    }

    let autoSendMsg = '';
    if (args['auto_send'] === true) {
      await new Promise<void>((resolve) => setTimeout(resolve, POST_ACTION_SETTLE_MS));
      try {
        const postTree = await UiTool.dumpAndParse(false, bundleName);
        const sendNode = postTree.nodes.find((n: UiNode) => n.text === '发送' || n.description === '发送');
        if (sendNode) {
          await UiTool.runUiClick(sendNode.bounds.cx, sendNode.bounds.cy, 'click');
          autoSendMsg = ` -> clicked "发送"`;
        }
      } catch (_e) {}
    }

    const coordInfo = (targetX !== undefined && targetY !== undefined) ? ` at (${targetX},${targetY})` : ' into focused field';
    if (args['skip_feedback'] === true) {
      UiTool.invalidateTreeCache();
      return UiTool.ok(toolCallId, `Typed ${sanitizedText.length} chars${coordInfo}${matchedSummary}${autoSendMsg}`);
    }
    const feedback = await UiTool.capturePostActionFeedback(bundleName, beforeTree);
    return UiTool.ok(toolCallId, `Typed ${sanitizedText.length} chars${coordInfo}${matchedSummary}${autoSendMsg}${feedback}`);
  }

  private static async handleSwipe(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const rawDur = typeof args['duration_ms'] === 'number' && Number.isFinite(args['duration_ms'] as number)
      ? Math.round(args['duration_ms'] as number) : 320;
    const durationMs = Math.max(100, Math.min(3000, rawDur));
    let x1 = typeof args['x1'] === 'number' ? Math.round(args['x1'] as number) : -1;
    let y1 = typeof args['y1'] === 'number' ? Math.round(args['y1'] as number) : -1;
    let x2 = typeof args['x2'] === 'number' ? Math.round(args['x2'] as number) : -1;
    let y2 = typeof args['y2'] === 'number' ? Math.round(args['y2'] as number) : -1;
    let dirLabel = '';

    if (x1 < 0 || y1 < 0 || x2 < 0 || y2 < 0) {
      const dir = (typeof args['direction'] === 'string' ? args['direction'] as string : '').trim().toLowerCase();
      if (dir !== 'up' && dir !== 'down' && dir !== 'left' && dir !== 'right') {
        return UiTool.fail(toolCallId, 'swipe requires "direction" (up/down/left/right) or explicit x1,y1,x2,y2.');
      }
      const w = UiTool.lastScreenW;
      const h = UiTool.lastScreenH;
      if (dir === 'up') {
        x1 = Math.round(w * 0.5); y1 = Math.round(h * 0.78); x2 = Math.round(w * 0.5); y2 = Math.round(h * 0.25);
      } else if (dir === 'down') {
        x1 = Math.round(w * 0.5); y1 = Math.round(h * 0.25); x2 = Math.round(w * 0.5); y2 = Math.round(h * 0.78);
      } else if (dir === 'left') {
        x1 = Math.round(w * 0.85); y1 = Math.round(h * 0.5); x2 = Math.round(w * 0.15); y2 = Math.round(h * 0.5);
      } else {
        x1 = Math.round(w * 0.15); y1 = Math.round(h * 0.5); x2 = Math.round(w * 0.85); y2 = Math.round(h * 0.5);
      }
      dirLabel = ` (${dir} on ${w}x${h})`;
    }

    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;
    const beforeTree = UiTool.getFreshCachedTree(bundleName);
    await UiTool.applyAppPace(bundleName);
    const res = await BridgeController.getInstance().exec(`uinput -T -m ${x1} ${y1} ${x2} ${y2} ${durationMs}`, '', 10);
    if (!res.ok) {
      return UiTool.fail(toolCallId, res.error.length > 0 ? res.error : `Swipe failed (exit ${res.exitCode})`, res.output);
    }
    if (args['skip_feedback'] === true) {
      UiTool.invalidateTreeCache();
      return UiTool.ok(toolCallId, `Swiped (${x1},${y1}) -> (${x2},${y2}) in ${durationMs}ms${dirLabel}`);
    }
    const feedback = await UiTool.capturePostActionFeedback(bundleName, beforeTree);
    return UiTool.ok(toolCallId, `Swiped (${x1},${y1}) -> (${x2},${y2}) in ${durationMs}ms${dirLabel}${feedback}`);
  }

  private static async handleKeyEvent(
    toolCallId: string,
    keyName: string,
    keyCode: number,
    skipFeedback: boolean = false
  ): Promise<ToolResult> {
    const beforeTree = UiTool.getFreshCachedTree();
    const cmd = `uinput -K -d ${keyCode} -u ${keyCode} >/dev/null 2>&1 || uitest uiInput keyEvent ${keyName} >/dev/null 2>&1`;
    const res = await BridgeController.getInstance().exec(cmd, '', 8);
    if (!res.ok) {
      return UiTool.fail(toolCallId, res.error.length > 0 ? res.error : `${keyName} key event failed`, res.output);
    }
    if (skipFeedback) {
      UiTool.invalidateTreeCache();
      return UiTool.ok(toolCallId, `Sent key event: ${keyName}`);
    }
    const feedback = await UiTool.capturePostActionFeedback(undefined, beforeTree);
    return UiTool.ok(toolCallId, `Sent key event: ${keyName}${feedback}`);
  }

  private static computeActionEffect(before: UiTreeParseResult | null, after: UiTreeParseResult): string {
    if (!before) return '';
    if (before.activeBundle.length > 0 && after.activeBundle.length > 0 && before.activeBundle !== after.activeBundle) {
      return `[ACTION EFFECT]: APP_SWITCHED (${before.activeBundle} -> ${after.activeBundle})`;
    }
    if (before.activePagePath.length > 0 && after.activePagePath.length > 0 && before.activePagePath !== after.activePagePath) {
      return `[ACTION EFFECT]: PAGE_CHANGED (${before.activePagePath} -> ${after.activePagePath})`;
    }
    const beforeSet: Set<string> = new Set();
    for (let i = 0; i < before.nodes.length; i++) {
      const t = before.nodes[i].text || before.nodes[i].description || before.nodes[i].hint;
      if (t.length > 0) beforeSet.add(t);
    }
    const afterSet: Set<string> = new Set();
    for (let i = 0; i < after.nodes.length; i++) {
      const t = after.nodes[i].text || after.nodes[i].description || after.nodes[i].hint;
      if (t.length > 0) afterSet.add(t);
    }
    let same = 0;
    beforeSet.forEach((t: string) => {
      if (afterSet.has(t)) same++;
    });
    const maxLen = Math.max(beforeSet.size, afterSet.size);
    const sim = maxLen === 0 ? 1.0 : (same / maxLen);
    const countDiff = Math.abs(before.nodes.length - after.nodes.length);
    if (countDiff <= 1 && sim > 0.95) {
      return '[ACTION EFFECT]: NO_EFFECT (屏幕未变化，请核对目标或改用 capture_screen / ocr / swipe)';
    }
    if (countDiff > 4 || sim < 0.6) {
      return `[ACTION EFFECT]: TRANSITIONED (新页面/视图已加载，节点数: ${after.nodes.length})`;
    }
    return '[ACTION EFFECT]: CONTENT_UPDATED';
  }

  private static formatPostActionSummary(tree: UiTreeParseResult, beforeTree: UiTreeParseResult | null): string {
    const interactive = UiLayoutParser.filterNodes(tree.nodes, { clickableOnly: true });
    const shown = interactive.length > 0 ? interactive : tree.nodes;
    const summary = UiLayoutParser.formatSummary(tree, shown, 40);
    const effect = beforeTree ? `\n\n${UiTool.computeActionEffect(beforeTree, tree)}` : '';
    return `${effect}\n\n[Post-Action Screen State]:\n${summary}`;
  }

  private static async capturePostActionFeedback(
    bundleName?: string,
    beforeTree?: UiTreeParseResult | null
  ): Promise<string> {
    try {
      await new Promise<void>((resolve) => setTimeout(resolve, POST_ACTION_SETTLE_MS));
      const tree = await UiTool.dumpAndParse(false, bundleName);
      return UiTool.formatPostActionSummary(tree, beforeTree ?? null);
    } catch (_err) {
      return '';
    }
  }

  /**
   * Executes a local multi-step micro-plan without intermediate cloud LLM roundtrips.
   * Reuses tree state where safe and fails fast on missing selectors or failed assertions.
   */
  private static async handleRunSequence(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const rawSteps = args['steps'];
    if (!Array.isArray(rawSteps) || rawSteps.length === 0) {
      return UiTool.fail(toolCallId, 'run_sequence requires a non-empty "steps" array.');
    }
    const steps = rawSteps as Record<string, Object>[];
    if (steps.length > 25) {
      return UiTool.fail(toolCallId, 'run_sequence cannot exceed 25 steps per call.');
    }

    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;
    const executedSteps: string[] = [];
    let stopReason: string | null = null;
    const initialTree = UiTool.getFreshCachedTree(bundleName);

    for (let i = 0; i < steps.length; i++) {
      const step = steps[i];
      const op = typeof step['op'] === 'string' ? (step['op'] as string).trim().toLowerCase() : '';
      const whenText = typeof step['when_text'] === 'string' ? (step['when_text'] as string).trim() : '';
      const delayMs = typeof step['delay_ms'] === 'number'
        ? Math.max(30, Math.min(3000, step['delay_ms'] as number)) : SEQUENCE_DEFAULT_DELAY_MS;
      let stepTree: UiTreeParseResult | null = null;

      if (whenText.length > 0) {
        stepTree = await UiTool.dumpAndParse(false, bundleName);
        const needle = whenText.toLowerCase();
        const visible = stepTree.nodes.some((n: UiNode) =>
          n.text.toLowerCase().includes(needle) || n.description.toLowerCase().includes(needle) || n.hint.toLowerCase().includes(needle)
        );
        if (!visible) {
          stopReason = `Step ${i + 1} (${op}) halted: when_text="${whenText}" not visible.`;
          break;
        }
      }

      try {
        switch (op) {
          case 'launch': {
            const pkg = typeof step['bundle_name'] === 'string' ? (step['bundle_name'] as string).trim() : bundleName;
            if (!pkg) { stopReason = `Step ${i + 1} (launch): missing bundle_name`; break; }
            const launchArgs: Record<string, Object> = { 'bundle_name': pkg };
            if (typeof step['ability_name'] === 'string') launchArgs['ability_name'] = step['ability_name'];
            if (typeof step['clone_index'] === 'number') launchArgs['clone_index'] = step['clone_index'];
            if (typeof step['auto_select_clone'] === 'boolean') launchArgs['auto_select_clone'] = step['auto_select_clone'];
            const lRes = await UiTool.handleLaunchApp(toolCallId, launchArgs);
            if (lRes.isError) { stopReason = `Step ${i + 1} (launch): ${lRes.error}`; break; }
            executedSteps.push(`[${i + 1}] launch(${pkg}) -> OK`);
            break;
          }
          case 'tap': {
            if (typeof step['x'] === 'number' && typeof step['y'] === 'number') {
              await UiTool.applyAppPace(bundleName);
              const msg = await UiTool.runUiClick(step['x'] as number, step['y'] as number, 'click');
              UiTool.invalidateTreeCache();
              executedSteps.push(`[${i + 1}] tap(${msg}) -> OK`);
              break;
            }
            const curTree = stepTree ?? UiTool.getFreshCachedTree(bundleName) ?? await UiTool.dumpAndParse(false, bundleName);
            const nodeArgs: Record<string, Object> = {};
            const keys = Object.keys(step);
            for (let k = 0; k < keys.length; k++) nodeArgs[keys[k]] = step[keys[k]];
            if (step['target'] && !nodeArgs['text'] && !nodeArgs['contains_text']) {
              nodeArgs['contains_text'] = step['target'];
            }
            let targetNode = UiTool.selectMatchedNode(curTree, nodeArgs);
            let activeTree = curTree;
            if (!targetNode && curTree === UiTool.lastTree && !stepTree) {
              activeTree = await UiTool.dumpAndParse(false, bundleName);
              targetNode = UiTool.selectMatchedNode(activeTree, nodeArgs);
            }
            let clickX = 0;
            let clickY = 0;
            let tapLabel = '';
            if (targetNode) {
              clickX = targetNode.bounds.cx;
              clickY = targetNode.bounds.cy;
              tapLabel = targetNode.text || targetNode.description || targetNode.id || targetNode.type;
            } else if (step['target']) {
              const needle = String(step['target']).trim().toLowerCase();
              const ocrRes = await PhoneOcr.recognizeScreen(UiTool.toOcrRoiBounds(activeTree), UiTool.toOcrExcludeBounds(activeTree));
              const line = ocrRes.ok ? ocrRes.lines.find((l) => l.text.toLowerCase().includes(needle)) : undefined;
              if (line) {
                clickX = line.cx;
                clickY = line.cy;
                tapLabel = `OCR:"${line.text}"`;
              }
            }
            if (clickX === 0 && clickY === 0) {
              stopReason = `Step ${i + 1} (tap) halted: target '${step['target'] || step['ref'] || step['id'] || 'unknown'}' not found.`;
              break;
            }
            await UiTool.applyAppPace(activeTree.activeBundle || bundleName);
            await UiTool.runUiClick(clickX, clickY, 'click');
            UiTool.invalidateTreeCache();
            executedSteps.push(`[${i + 1}] tap('${tapLabel}' @(${clickX},${clickY})) -> OK`);
            break;
          }
          case 'type': {
            const content = typeof step['text'] === 'string'
              ? (step['text'] as string)
              : (typeof step['content'] === 'string' ? step['content'] as string : '');
            const inputArgs: Record<string, Object> = {
              'content': content,
              'auto_send': step['auto_send'] === true,
              'clear_first': step['clear_first'] !== false,
              'skip_feedback': true
            };
            if (bundleName) inputArgs['bundle_name'] = bundleName;
            if (step['ref']) inputArgs['ref'] = step['ref'];
            if (step['target']) inputArgs['contains_text'] = step['target'];
            if (typeof step['x'] === 'number' && typeof step['y'] === 'number') {
              inputArgs['x'] = step['x'];
              inputArgs['y'] = step['y'];
            }
            const tRes = await UiTool.handleInputText(toolCallId, inputArgs);
            if (tRes.isError) { stopReason = `Step ${i + 1} (type): ${tRes.error}`; break; }
            executedSteps.push(`[${i + 1}] type(${content.length} chars) -> OK`);
            break;
          }
          case 'key':
          case 'back':
          case 'home': {
            const keyName = op === 'back' ? 'Back' : (op === 'home' ? 'Home' : (typeof step['key'] === 'string' ? (step['key'] as string).trim() : 'Back'));
            await BridgeController.getInstance().exec(`uitest uiInput keyEvent ${keyName}`, '', 8);
            UiTool.invalidateTreeCache();
            executedSteps.push(`[${i + 1}] key(${keyName}) -> OK`);
            break;
          }
          case 'scroll':
          case 'swipe': {
            const sArgs: Record<string, Object> = { 'skip_feedback': true };
            if (typeof step['direction'] === 'string') sArgs['direction'] = step['direction'];
            if (typeof step['x1'] === 'number') sArgs['x1'] = step['x1'];
            if (typeof step['y1'] === 'number') sArgs['y1'] = step['y1'];
            if (typeof step['x2'] === 'number') sArgs['x2'] = step['x2'];
            if (typeof step['y2'] === 'number') sArgs['y2'] = step['y2'];
            if (!sArgs['direction'] && sArgs['x1'] === undefined) sArgs['direction'] = 'up';
            const sRes = await UiTool.handleSwipe(toolCallId, sArgs);
            if (sRes.isError) { stopReason = `Step ${i + 1} (${op}): ${sRes.error}`; break; }
            executedSteps.push(`[${i + 1}] ${op}(${sArgs['direction'] || 'coords'}) -> OK`);
            break;
          }
          case 'wait': {
            const waitTarget = typeof step['target'] === 'string' ? (step['target'] as string).trim() : '';
            const timeoutMs = typeof step['timeout_ms'] === 'number' ? Math.max(100, Math.min(30000, step['timeout_ms'] as number)) : 2000;
            if (waitTarget.length > 0) {
              const startT = Date.now();
              let found = false;
              while (Date.now() - startT < timeoutMs) {
                await new Promise<void>((r) => setTimeout(r, 450));
                const t = await UiTool.dumpAndParse(false, bundleName);
                if (t.nodes.some((n: UiNode) => n.text.includes(waitTarget) || n.description.includes(waitTarget))) {
                  found = true;
                  break;
                }
              }
              if (!found) { stopReason = `Step ${i + 1} (wait) timed out for '${waitTarget}'`; break; }
            } else {
              await new Promise<void>((r) => setTimeout(r, timeoutMs));
            }
            executedSteps.push(`[${i + 1}] wait(${waitTarget || `${timeoutMs}ms`}) -> OK`);
            break;
          }
          case 'assert': {
            const assertText = typeof step['target'] === 'string' ? (step['target'] as string) : (typeof step['text'] === 'string' ? step['text'] as string : '');
            const curTree = stepTree ?? await UiTool.dumpAndParse(false, bundleName);
            let exists = curTree.nodes.some((n: UiNode) => n.text.includes(assertText) || n.description.includes(assertText));
            if (!exists && curTree.treeQuality !== 'full') {
              const ocrRes = await PhoneOcr.recognizeScreen(UiTool.toOcrRoiBounds(curTree), UiTool.toOcrExcludeBounds(curTree));
              exists = ocrRes.ok && ocrRes.fullText.includes(assertText);
            }
            if (!exists) { stopReason = `Step ${i + 1} (assert) failed: '${assertText}' not visible.`; break; }
            executedSteps.push(`[${i + 1}] assert('${assertText}') -> OK`);
            break;
          }
          default:
            stopReason = `Step ${i + 1}: unknown op '${op}'`;
            break;
        }
      } catch (err) {
        stopReason = `Step ${i + 1} (${op}) exception: ${String(err)}`;
        break;
      }

      if (stopReason) break;
      if (i < steps.length - 1 && delayMs > 0) {
        await new Promise<void>((r) => setTimeout(r, delayMs));
      }
    }

    const postFeedback = await UiTool.capturePostActionFeedback(bundleName, initialTree);
    const header = stopReason
      ? `[SEQUENCE STOPPED] ${stopReason} (${executedSteps.length}/${steps.length} done)`
      : `[SEQUENCE COMPLETED] ${steps.length}/${steps.length} steps executed locally.`;
    const out = `${header}\n\nLog:\n${executedSteps.join('\n')}${postFeedback}`;
    return stopReason ? UiTool.fail(toolCallId, stopReason, out) : UiTool.ok(toolCallId, out);
  }

  private static async handleOcr(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const rawLimit = typeof args['limit'] === 'number' ? Math.round(args['limit'] as number) : 60;
    const limit = Math.max(1, Math.min(200, rawLimit));
    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;
    const skipDump = Boolean(args['skip_dump']);
    let roiBounds: OcrRoiBounds | undefined = undefined;
    let excludeBounds = UiTool.toOcrExcludeBounds(undefined);
    if (!skipDump) {
      const cached = UiTool.getFreshCachedTree(bundleName);
      if (cached) {
        roiBounds = UiTool.toOcrRoiBounds(cached);
        excludeBounds = UiTool.toOcrExcludeBounds(cached);
      } else {
        try {
          const tree = await UiTool.dumpAndParse(false, bundleName);
          roiBounds = UiTool.toOcrRoiBounds(tree);
          excludeBounds = UiTool.toOcrExcludeBounds(tree);
        } catch (_e) {}
      }
    }
    const result = await PhoneOcr.recognizeScreen(roiBounds, excludeBounds);
    if (!result.ok) {
      return UiTool.fail(toolCallId, result.error ?? 'CoreVision OCR failed');
    }
    return UiTool.ok(toolCallId, PhoneOcr.formatSummary(result, limit));
  }

  /**
   * Generic zero-token local screen watcher using direct-file NPU OCR.
   * Polls until `until_text` regex matches (or until OCR text stabilizes if omitted),
   * then returns fresh tree + OCR state in one turn.
   */
  private static async handleWaitForUi(toolCallId: string, args: Record<string, Object>): Promise<ToolResult> {
    const t0 = Date.now();
    const timeoutMs = typeof args['timeout_ms'] === 'number'
      ? Math.max(1500, Math.min(60000, Math.round(args['timeout_ms'] as number))) : 25000;
    const pollMs = typeof args['poll_ms'] === 'number'
      ? Math.max(450, Math.min(4000, Math.round(args['poll_ms'] as number))) : 900;
    const rawUntil = typeof args['until_text'] === 'string' ? (args['until_text'] as string).trim() : '';
    const bundleName = typeof args['bundle_name'] === 'string' ? (args['bundle_name'] as string).trim() : undefined;

    let untilRe: RegExp | null = null;
    if (rawUntil.length > 0) {
      try {
        untilRe = new RegExp(rawUntil, 'i');
      } catch (_e) {
        return UiTool.fail(toolCallId, `Invalid until_text regex: ${rawUntil}`);
      }
    }

    const excludes = UiTool.toOcrExcludeBounds(undefined);
    let polls = 0;
    let matched = false;
    let reason = 'timeout';
    let lastOcrSig = '';
    let stableCount = 0;
    let lastOcrSummary = '';

    while (Date.now() - t0 < timeoutMs) {
      polls++;
      const iterStart = Date.now();
      const ocr = await PhoneOcr.recognizeScreen(undefined, excludes, 720);
      if (ocr.ok) {
        lastOcrSummary = PhoneOcr.formatSummary(ocr, 35);
        if (untilRe !== null) {
          const hit = ocr.lines.find((l) => untilRe!.test(l.text));
          if (hit) {
            matched = true;
            reason = `matched:"${hit.text}"`;
            break;
          }
        } else {
          const sig = ocr.fullText.trim();
          if (sig.length > 0 && sig === lastOcrSig) {
            stableCount++;
            if (stableCount >= 2) {
              matched = true;
              reason = 'screen_settled';
              break;
            }
          } else {
            lastOcrSig = sig;
            stableCount = 0;
          }
        }
      }
      if (Date.now() - t0 >= timeoutMs) break;
      const sleepMs = Math.max(150, pollMs - (Date.now() - iterStart));
      await new Promise<void>((r) => setTimeout(r, sleepMs));
    }

    let treeSummary = '';
    try {
      const tree = await UiTool.dumpAndParse(false, bundleName);
      const shown = UiLayoutParser.filterNodes(tree.nodes, { clickableOnly: true });
      treeSummary = UiLayoutParser.formatSummary(tree, shown.length > 0 ? shown : tree.nodes, 35);
    } catch (_e) {}

    const lines: string[] = [
      `[wait_for_ui] matched=${matched} reason=${reason} waited=${Date.now() - t0}ms (${polls} local NPU polls)`
    ];
    if (lastOcrSummary.length > 0) lines.push(lastOcrSummary);
    if (treeSummary.length > 0) lines.push(treeSummary);
    return UiTool.ok(toolCallId, lines.join('\n\n'));
  }
}
