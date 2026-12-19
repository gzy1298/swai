// dsh-voice-input-wb-asr - hold the microphone to dictate into the composer.
//
// Hand-written in the Client module-loader format. No Harness Client package is
// imported; styling uses --dsw-alias-* theme tokens only, with literal fallbacks.
//
// Audio streams to this package's own Host half while the button is held, so the
// cloud recognizer has already consumed the sentence by the time the button comes
// up: only the last syllable still has to be decoded.
window.__ModuleLoader__.load({
  id: 'dsh-voice-input-wb-asr',
  factory(require) {
    var React = require('react');
    var reactDom = undefined;
    try {
      reactDom = require('react-dom');
    } catch (ignored) {
      // The overlay hint falls back to inline rendering when this table lacks it.
    }
    var h = React.createElement;

    var NS = 'dsh-voice-input-wb-asr';
    var ROUTE = '/plugins/dsh-voice-input-wb-asr/stream';
    var CONFIG_ROUTE = '/plugins/dsh-voice-input-wb-asr/config';
    var TRACE_ROUTE = '/plugins/dsh-voice-input-wb-asr/trace';
    var VERSION = '0.10.1';
    var SLOT = 'conversation.input.right';
    var TARGET_RATE = 16000;
    // Below this the user tapped instead of speaking; nothing is uploaded.
    // The Host's settings page can lower it, so it is only the default here.
    var MIN_HOLD_MS = 320;
    // Alt is also a shortcut prefix, so it only counts as dictation once held.
    // That arming delay already filters stray taps, so the key path can accept a
    // shorter take than the pointer path without swallowing one-word answers.
    var ALT_ARM_MS = 180;
    var ALT_MIN_HOLD_MS = 150;
    // The Host refuses longer uploads; stop on our own so the tail is not lost.
    var MAX_HOLD_MS = 120000;
    var DEFAULT_RING = '#00ff9d';

    /**
     * Copy shown to the user. The locale service owns the live table; these are
     * the fallbacks used before it is bound and if the service is absent.
     */
    var ZH = {
      'hold': '点击或按住说话（或按住 Alt）',
      'release': '点击或松开结束',
      'tapRecording': '正在录音，再次点击结束',
      'busy': '正在识别',
      'empty': '没有识别到内容',
      'insertFailed': '插入失败：{message}',
      'insertConflict': '草稿刚被改动，请再说一次',
      'noMedia': '这个环境不允许使用麦克风',
      'denied': '麦克风权限被拒绝',
      'noDevice': '没有找到可用的麦克风',
      'unreachable': '连不上识别服务：{message}',
      'badResponse': '识别服务返回了无法解析的结果',
      'badStatus': '识别服务返回 {status}',
      'settingsLoading': '正在读取设置…',
      'settingsSaving': '正在保存…',
      'settingsSaved': '已保存',
      'settingsFailed': '保存失败（{status}）',
      'fieldMinHold': '最短录音时长',
      'minHoldHint': '长按超过该时长松手结束，短按则切换录音开关',
      'unitMs': 'ms',
      'fieldRegion': '识别线路',
      'regionAiTitle': '国际版',
      'regionAiHost': 'workbuddy.ai',
      'regionCnTitle': '国内版',
      'regionCnHost': 'workbuddy.cn',
      'regionHint': 'Token 与线路一一对应，请确保所选线路与账号来源一致。',
      'accountsReady': '已就绪 · {count} 个账号',
      'accountsEmpty': '未配置账号',
      'fieldToken': 'WorkBuddy Token',
      'tokenConfigured': '已配置',
      'tokenUnset': '未配置',
      'tokenPlaceholder': '粘贴 WorkBuddy access_token',
      'tokenSavedPlaceholder': '已配置 Token，输入新值可覆盖',
      'tokenSave': '保存 Token',
      'tokenClear': '清除',
      'tokenHint': '仅保存在本机配置中，不会上传到第三方服务。',
    };
    var EN = {
      'hold': 'Tap or hold to talk (or hold Alt)',
      'release': 'Tap or release to stop',
      'tapRecording': 'Recording… tap again to finish',
      'busy': 'Recognizing',
      'empty': 'Nothing was recognized',
      'insertFailed': 'Could not insert: {message}',
      'insertConflict': 'The draft changed, please say it again',
      'noMedia': 'This environment does not allow microphone access',
      'denied': 'Microphone permission was denied',
      'noDevice': 'No microphone was found',
      'unreachable': 'Cannot reach the recognizer: {message}',
      'badResponse': 'The recognizer returned an unreadable response',
      'badStatus': 'The recognizer returned {status}',
      'settingsLoading': 'Reading settings…',
      'settingsSaving': 'Saving…',
      'settingsSaved': 'Saved',
      'settingsFailed': 'Could not save ({status})',
      'fieldMinHold': 'Minimum hold',
      'minHoldHint': 'Longer holds stop on release; shorter taps toggle recording',
      'unitMs': 'ms',
      'fieldRegion': 'Recognizer Region',
      'regionAiTitle': 'International',
      'regionAiHost': 'workbuddy.ai',
      'regionCnTitle': 'Domestic',
      'regionCnHost': 'workbuddy.cn',
      'regionHint': 'Tokens are bound to their region; pick the endpoint matching your account.',
      'accountsReady': 'Ready · {count} account(s)',
      'accountsEmpty': 'No account',
      'fieldToken': 'WorkBuddy Token',
      'tokenConfigured': 'Configured',
      'tokenUnset': 'Not set',
      'tokenPlaceholder': 'Paste WorkBuddy access_token',
      'tokenSavedPlaceholder': 'Token configured — enter a new one to replace',
      'tokenSave': 'Save Token',
      'tokenClear': 'Clear',
      'tokenHint': 'Stored locally on this device only.',
    };

    /** Filled in by the locale service; the fallbacks above stay in place. */
    var translate = function fallback(key, vars) {
      return fill(ZH[key] !== undefined ? ZH[key] : key, vars);
    };

    function fill(template, vars) {
      if (vars === undefined) return template;
      return template.replace(/\{(\w+)\}/g, function replace(match, name) {
        return vars[name] === undefined ? match : String(vars[name]);
      });
    }

    /** The settings the Host applies to the next take. */
    var DEFAULTS = {
      minHoldMs: MIN_HOLD_MS, effect: true, ringColor: DEFAULT_RING, language: 'auto',
      region: 'ai', accounts: 0, hasToken: false,
    };

    /**
     * Read the live settings. Called on mount and again before each take, so an
     * edit in the settings page reaches the microphone without a reload. A
     * failure keeps the previous values: dictation must not stop over cosmetics.
     */
    function fetchSettings() {
      return fetch(CONFIG_ROUTE, { headers: { accept: 'application/json' }, credentials: 'same-origin' })
        .then(function toJson(response) { return response.ok ? response.json() : null; })
        .then(function pick(payload) {
          if (payload === null || payload === undefined) return null;
          return {
            minHoldMs: typeof payload.minHoldMs === 'number' ? payload.minHoldMs : DEFAULTS.minHoldMs,
            effect: payload.effect !== false,
            ringColor: typeof payload.ringColor === 'string' && payload.ringColor ? payload.ringColor : DEFAULT_RING,
            language: typeof payload.language === 'string' ? payload.language : DEFAULTS.language,
            region: payload.region === 'cn' ? 'cn' : 'ai',
            accounts: typeof payload.accounts === 'number' ? payload.accounts : 0,
            hasToken: payload.hasToken === true,
          };
        })
        .catch(function ignore() { return null; });
    }

    var CSS = [
      '.dsh-wbvi{display:inline-flex;align-items:center;justify-content:center;flex:none;',
      'width:28px;height:28px;padding:0;margin:0;border:0;border-radius:8px;background:transparent;',
      'color:var(--dsw-alias-label-secondary,#8b8b8b);cursor:pointer;position:relative;',
      'line-height:0;vertical-align:middle;touch-action:none;user-select:none;-webkit-user-select:none;',
      'transition:background .12s ease,color .16s ease}',
      '.dsh-wbvi:hover:not(:disabled){background:var(--dsw-alias-bg-layer-2,rgba(127,127,127,.12));',
      'color:var(--dsw-alias-label-primary,#e6e6e6)}',
      '.dsh-wbvi:focus-visible{outline:2px solid var(--dsw-alias-brand-primary,#1f6feb);outline-offset:1px}',
      '.dsh-wbvi:disabled{cursor:default}',
      '.dsh-wbvi[data-phase="starting"],.dsh-wbvi[data-phase="recording"]{',
      'color:var(--dsw-alias-brand-primary,#1f6feb);background:transparent}',
      '.dsh-wbvi[data-phase="busy"]{color:var(--dsw-alias-brand-primary,#1f6feb)}',
      '.dsh-wbvi-icon{display:inline-flex;align-items:center;justify-content:center;width:16px;height:16px;',
      'animation:dsh-wbvi-flip-in .22s cubic-bezier(.22,.61,.36,1)}',
      '.dsh-wbvi-icon svg{display:block;width:16px;height:16px}',
      '@keyframes dsh-wbvi-flip-in{0%{transform:rotateY(-90deg);opacity:.2}100%{transform:rotateY(0deg);opacity:1}}',
      '.dsh-wbvi-bar{transform-origin:center;transform-box:fill-box}',
      '.dsh-wbvi[data-phase="recording"] .dsh-wbvi-b1{animation:dsh-wbvi-bar .9s ease-in-out infinite}',
      '.dsh-wbvi[data-phase="recording"] .dsh-wbvi-b2{animation:dsh-wbvi-bar .9s ease-in-out .15s infinite}',
      '.dsh-wbvi[data-phase="recording"] .dsh-wbvi-b3{animation:dsh-wbvi-bar .9s ease-in-out .3s infinite}',
      '.dsh-wbvi[data-phase="recording"] .dsh-wbvi-b4{animation:dsh-wbvi-bar .9s ease-in-out .45s infinite}',
      '.dsh-wbvi[data-phase="recording"] .dsh-wbvi-b5{animation:dsh-wbvi-bar .9s ease-in-out .6s infinite}',
      '@keyframes dsh-wbvi-bar{0%,100%{transform:scaleY(.55)}50%{transform:scaleY(1.15)}}',
      '.dsh-wbvi-spinner{display:block;width:16px;height:16px;animation:dsh-wbvi-rotate .85s linear infinite}',
      '@keyframes dsh-wbvi-rotate{to{transform:rotate(360deg)}}',
      '@media (prefers-reduced-motion:reduce){',
      '.dsh-wbvi-spinner,.dsh-wbvi-bar,.dsh-wbvi-icon{animation:none}}',
      '.dsh-wbvi-tip{position:fixed;z-index:2147483000;padding:6px 10px;border-radius:8px;',
      'font-size:12px;line-height:1.4;max-width:300px;pointer-events:none;',
      'background:var(--dsw-alias-bg-overlay,#1f1f1f);color:var(--dsw-alias-label-primary,#f5f5f5);',
      'border:1px solid var(--dsw-alias-border-l1,rgba(255,255,255,.12));',
      'box-shadow:0 6px 24px rgba(0,0,0,.28)}',
      '.dsh-wbvi-tip[data-tone="error"]{color:var(--dsw-alias-state-error-primary,#ff6369)}',
      '.dsh-wbvi-form{display:flex;flex-direction:column;gap:12px;margin:8px 0 4px;font-size:13px;box-sizing:border-box}',
      '.dsh-wbvi-card{border-radius:12px;background:var(--dsw-alias-bg-module-platform,rgba(127,127,127,.06));',
      'border:0.5px solid var(--dsw-alias-border-l2,rgba(127,127,127,.14));padding:14px 16px;',
      'display:flex;flex-direction:column;gap:10px;box-sizing:border-box}',
      '.dsh-wbvi-head{display:flex;align-items:center;justify-content:space-between;gap:8px}',
      '.dsh-wbvi-title{font-size:13px;font-weight:600;color:var(--dsw-alias-label-primary,inherit);line-height:1.3}',
      '.dsh-wbvi-sub{font-size:12px;color:var(--dsw-alias-label-tertiary,#8b8b8b);line-height:1.45;margin:0}',
      '.dsh-wbvi-badge{display:inline-flex;align-items:center;gap:5px;font-size:11px;font-weight:500;',
      'padding:2px 8px;border-radius:999px;line-height:1.5;white-space:nowrap}',
      '.dsh-wbvi-badge[data-ready="true"]{color:var(--dsw-alias-state-success-primary,#16a34a);',
      'background:rgba(22,163,74,.1)}',
      '.dsh-wbvi-badge[data-ready="false"]{color:var(--dsw-alias-label-tertiary,#8b8b8b);',
      'background:rgba(127,127,127,.1)}',
      '.dsh-wbvi-badge-dot{width:6px;height:6px;border-radius:50%;background:currentColor;flex:none}',
      '.dsh-wbvi-seg{display:grid;grid-template-columns:1fr 1fr;gap:8px}',
      '.dsh-wbvi-opt{display:flex;flex-direction:column;align-items:flex-start;gap:2px;',
      'padding:10px 12px;border-radius:10px;cursor:pointer;text-align:left;',
      'border:1px solid var(--dsw-alias-border-l2,rgba(127,127,127,.18));',
      'background:var(--dsw-alias-bg-layer-3,transparent);color:var(--dsw-alias-label-primary,inherit);',
      'transition:border-color .15s ease,background .15s ease}',
      '.dsh-wbvi-opt[data-active="true"]{border-color:var(--dsw-alias-state-business-primary,#2563eb);',
      'background:rgba(37,99,235,.07)}',
      '.dsh-wbvi-opt-top{display:flex;align-items:center;gap:6px;font-size:13px;font-weight:600;line-height:1.3}',
      '.dsh-wbvi-opt-dot{width:7px;height:7px;border-radius:50%;flex:none;',
      'border:1.5px solid var(--dsw-alias-border-l4,rgba(127,127,127,.45));box-sizing:border-box}',
      '.dsh-wbvi-opt[data-active="true"] .dsh-wbvi-opt-dot{border-color:var(--dsw-alias-state-business-primary,#2563eb);',
      'background:var(--dsw-alias-state-business-primary,#2563eb)}',
      '.dsh-wbvi-opt-host{font-size:11px;color:var(--dsw-alias-label-tertiary,#8b8b8b);padding-left:13px}',
      '.dsh-wbvi-input{width:100%;height:36px;padding:0 12px;border-radius:8px;box-sizing:border-box;',
      'border:0.5px solid var(--dsw-alias-border-l4,rgba(127,127,127,.26));',
      'background:var(--dsw-alias-bg-layer-3,transparent);color:var(--dsw-alias-label-primary,inherit);',
      'font-size:13px;outline:none;transition:border-color .15s ease}',
      '.dsh-wbvi-input:focus{border-color:var(--dsw-alias-state-business-primary,#2563eb)}',
      '.dsh-wbvi-actions{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}',
      '.dsh-wbvi-btns{display:inline-flex;align-items:center;gap:8px;margin-left:auto}',
      '.dsh-wbvi-btn{height:32px;padding:0 14px;border-radius:8px;font-size:12px;font-weight:500;',
      'cursor:pointer;white-space:nowrap;border:0.5px solid var(--dsw-alias-border-l4,rgba(127,127,127,.24));',
      'background:transparent;color:var(--dsw-alias-label-primary,inherit);transition:opacity .12s ease}',
      '.dsh-wbvi-btn-primary{border:none;background:var(--dsw-alias-state-business-primary,#2563eb);color:#ffffff}',
      '.dsh-wbvi-btn:disabled{opacity:.42;cursor:default}',
      '.dsh-wbvi-inline{display:flex;align-items:center;justify-content:space-between;gap:12px}',
      '.dsh-wbvi-inline-text{display:flex;flex-direction:column;gap:2px;min-width:0}',
      '.dsh-wbvi-numbox{display:inline-flex;align-items:center;gap:6px;flex:none}',
      '.dsh-wbvi-num{width:72px;height:34px;padding:0 8px;border-radius:8px;text-align:center;',
      'font-variant-numeric:tabular-nums;font-size:13px;box-sizing:border-box;outline:none;',
      'border:0.5px solid var(--dsw-alias-border-l4,rgba(127,127,127,.26));',
      'background:var(--dsw-alias-bg-layer-3,transparent);color:var(--dsw-alias-label-primary,inherit)}',
      '.dsh-wbvi-num:focus{border-color:var(--dsw-alias-state-business-primary,#2563eb)}',
      '.dsh-wbvi-unit{font-size:12px;color:var(--dsw-alias-label-tertiary,#8b8b8b)}',
      '.dsh-wbvi-status{font-size:12px;color:var(--dsw-alias-state-success-primary,#16a34a)}',
      '.dsh-wbvi-status[data-err="true"]{color:var(--dsw-alias-state-error-primary,#ef4444)}',
    ].join('');

    /* ---------------------------------------------------------- resampling */

    function concatFloat(left, right) {
      var merged = new Float32Array(left.length + right.length);
      merged.set(left, 0);
      merged.set(right, left.length);
      return merged;
    }

    /**
     * Linear resampler carrying its fractional phase between callbacks, so a
     * microphone that ignores the requested rate still produces clean 16 kHz
     * audio instead of a per-chunk click.
     */
    function createResampler(inputRate) {
      if (inputRate === TARGET_RATE) {
        return function passthrough(samples) {
          return samples;
        };
      }
      var ratio = inputRate / TARGET_RATE;
      var remainder = new Float32Array(0);
      return function resample(samples) {
        var source = remainder.length === 0 ? samples : concatFloat(remainder, samples);
        if (source.length < 2) {
          remainder = source;
          return new Float32Array(0);
        }
        var frames = Math.floor((source.length - 1) / ratio);
        if (frames <= 0) {
          remainder = source;
          return new Float32Array(0);
        }
        var out = new Float32Array(frames);
        for (var index = 0; index < frames; index += 1) {
          var position = index * ratio;
          var left = Math.floor(position);
          var weight = position - left;
          out[index] = source[left] * (1 - weight) + source[left + 1] * weight;
        }
        remainder = source.subarray(Math.floor(frames * ratio));
        return out;
      };
    }

    /** Float samples in [-1, 1] to little-endian 16-bit PCM. */
    function toPcm16(samples) {
      var bytes = new Uint8Array(samples.length * 2);
      var view = new DataView(bytes.buffer);
      for (var index = 0; index < samples.length; index += 1) {
        var sample = samples[index];
        if (sample > 1) sample = 1;
        else if (sample < -1) sample = -1;
        // Round to nearest: setInt16 truncates toward zero, which biases every
        // sample down by half a step and adds audible noise on quiet input.
        view.setInt16(index * 2, Math.round(sample < 0 ? sample * 0x8000 : sample * 0x7fff), true);
      }
      return bytes;
    }

    /**
     * One line about a take, into the Host's log. The browser half is invisible
     * from here otherwise, and a take that stays silent is indistinguishable
     * from one whose previews never arrived.
     */
    function report(step, detail) {
      try {
        fetch(TRACE_ROUTE, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ v: VERSION, step: step, detail: detail }),
          keepalive: true,
        }).catch(function ignore() {});
      } catch (ignored) { /* tracing must never break a take */ }
    }

    function messageOf(cause) {
      if (cause instanceof Error) return cause.message;
      return String(cause);
    }

    /** The first visible element matching a selector, or null. */
    function firstVisible(selector) {
      if (typeof document.querySelectorAll !== 'function') return null;
      var nodes = document.querySelectorAll(selector);
      var fallback = null;
      for (var index = 0; index < nodes.length; index += 1) {
        if (nodes[index].offsetParent !== null) return nodes[index];
        if (fallback === null) fallback = nodes[index];
      }
      return fallback;
    }

    /**
     * The composer's editable. Lexical marks the element it renders into; a
     * plain contenteditable is accepted too, and the focused element is used
     * last, since the caret sits in the composer while dictating.
     */
    function composerEditor() {
      try {
        // The focused editor wins: a page can hold more than one composer, and
        // setDraft writes the one holding the caret.
        var active = document.activeElement;
        if (active && typeof active.closest === 'function') {
          var around = active.closest('[data-lexical-editor="true"], [contenteditable="true"]');
          if (around !== null && around !== undefined) return around;
        }
        var lexical = firstVisible('[data-lexical-editor="true"]');
        if (lexical !== null) return lexical;
        return firstVisible('[contenteditable="true"]');
      } catch (ignored) {
        return null;
      }
    }

    /** One block's text, with the spacing a paragraph never keeps. */
    function blockText(node) {
      var text = typeof node.innerText === 'string' ? node.innerText : String(node.textContent || '');
      return text.replace(/\u00a0/g, ' ').replace(/\r\n?/g, '\n').replace(/\n+$/, '');
    }

    /**
     * The draft in the shape it is written in: one newline per paragraph.
     *
     * The page and `setDraft` spell a draft differently. `setDraft` splits the
     * written string on one newline per paragraph, so an empty paragraph is two
     * adjacent newlines; the rendered blocks, read back through `innerText`,
     * separate every pair with a blank line, so that same empty paragraph comes
     * back as four. Counting newlines therefore cannot tell an intentional
     * blank line from a separator — and reconstructing the draft from that text
     * multiplies the blank lines on every take.
     *
     * Reading the block elements instead gives the paragraphs directly, so this
     * returns exactly what a write of the same draft would split into. Layouts
     * that are not one block per paragraph are not guessed at: those fall back
     * to the flattened text, which is still stable enough to compare.
     */
    function composerText() {
      var editor = composerEditor();
      if (editor === null) return null;
      var blocks = editor.children;
      if (blocks !== null && blocks !== undefined && blocks.length > 0) {
        var lines = [];
        for (var index = 0; index < blocks.length; index += 1) {
          var node = blocks[index];
          var tag = node === null || node === undefined ? '' : String(node.tagName || '').toLowerCase();
          // Only a paragraph-per-block layout can be read this way; anything
          // else (a single contenteditable holding <br>s, an inline editor)
          // falls through to the flattened text below.
          if (tag !== 'p' && tag !== 'div') { lines = null; break; }
          lines.push(blockText(node));
        }
        if (lines !== null) return lines.join('\n');
      }
      var raw = typeof editor.innerText === 'string' ? editor.innerText : String(editor.textContent || '');
      return raw.replace(/\u00a0/g, ' ').replace(/\r\n?/g, '\n')
        .replace(/\n{2,}/g, '\n').replace(/\n+$/, '');
    }

    /**
     * Live dictation, written straight into the composer.
     *
     * The Host's composer keeps a rich-text draft, and the only whole-text
     * write it offers is setDraft. A take therefore remembers the text it
     * found, rewrites the draft as that text plus the line being recognized,
     * and swaps the line for the settled sentence at the end. Chips (mentions,
     * quotes) do not survive a whole-draft write, so such takes fall back to
     * the plain insert path.
     */
    function draftWriter(actions) {
      if (actions === null || actions === undefined) return null;
      if (typeof actions.setDraft !== 'function') return null;
      // What was there before the take, spelled the way it has to be written
      // back (one newline per paragraph, blank lines kept). Comparisons use the
      // folded form below, because the page spells those paragraphs with a
      // blank line and the two spellings would never match.
      var base = composerText();
      if (base === null) return null;
      var separator = base !== '' && !/[\s]$/.test(base) ? '\n' : '';
      var current = composerText();
      /** The preview written last: what has to come back out of the draft. */
      var preview = '';
      /** Set once the preview write stops owning the composer. */
      var broken = false;
      /**
       * One whole-draft write. The draft is read back afterwards instead of
       * being assumed: the Host decides how a written line is laid out, so the
       * only reliable record of what is on screen is what the page returns.
       */
      function write(whole) {
        try {
          actions.setDraft(whole);
        } catch (cause) {
          broken = true;
          report('write-fail', { message: messageOf(cause) });
          return false;
        }
        var after = composerText();
        current = after === null ? composerDraftOf(whole) : after;
        return true;
      }
      /**
       * A written string in the same shape {@link composerText} reports: one
       * newline per paragraph, an empty paragraph left empty. No collapsing —
       * a blank line is a paragraph, not a rendering artefact.
       */
      function composerDraftOf(text) {
        return String(text).replace(/\u00a0/g, ' ').replace(/\r\n?/g, '\n').replace(/\n+$/, '');
      }
      return {
        source: 'page',
        /** True while this writer still owns the draft it is rewriting. */
        live: function live() { return !broken; },
        /**
         * Take the preview back out without disturbing what was there before.
         *
         * Called when the take is dropped, and before the settled text is
         * inserted by other means: leaving the preview behind is what makes the
         * same sentence appear twice.
         */
        discard: function discard() {
          if (preview === '' && current === composerDraftOf(base)) return true;
          if (!broken) {
            preview = '';
            return write(base);
          }
          // The user typed over the preview, so the draft is no longer ours to
          // rewrite wholesale — but the preview is still in it, and leaving it
          // there is what makes the settled text land twice. Take out exactly
          // the words this writer put in, and keep everything typed around
          // them; if they are no longer intact, leave the draft alone.
          var live = composerText();
          if (live === null || preview === '') return false;
          var at = live.indexOf(preview);
          if (at < 0) return false;
          var stripped = live.slice(0, at) + live.slice(at + preview.length);
          preview = '';
          return write(stripped);
        },
        /**
         * Replace the line under dictation; an empty string takes it back out.
         * Returns false once the draft is no longer ours to rewrite.
         */
        text: function text(next) {
          if (broken) return false;
          var whole = next === '' ? base : base + separator + next;
          var folded = composerDraftOf(whole);
          if (folded === current) return true;
          // Anything typed since the last write belongs to the user: stop
          // rewriting, and let the settled text be inserted at the caret.
          var live = composerText();
          if (live !== null && live !== current) {
            broken = true;
            report('write-abandoned', {});
            return false;
          }
          var written = write(whole);
          if (written) preview = next === '' ? '' : next;
          return written;
        },
      };
    }
    /** Mark a failure that a retry can plausibly fix (transport, not verdict). */
    function retryable(error) {
      error.retryable = true;
      return error;
    }

    /**
     * Read one reply: a single JSON body (a fallback post, or a host that does
     * not stream) or an event stream carrying the sentence as it forms.
     */
    async function readTranscript(request, onPartial) {
      var response;
      try {
        response = await request;
      } catch (cause) {
        throw retryable(new Error(translate('unreachable', { message: messageOf(cause) })));
      }
      var type = '';
      try {
        type = response.headers && typeof response.headers.get === 'function'
          ? String(response.headers.get('content-type') || '') : '';
      } catch (ignored) {
        type = '';
      }
      if (type.indexOf('text/event-stream') !== -1) return readEvents(response, onPartial);
      var payload;
      try {
        payload = await response.json();
      } catch (cause) {
        throw retryable(new Error(translate('badResponse')));
      }
      if (!response.ok) throw new Error(payload && payload.error ? payload.error : translate('badStatus', { status: response.status }));
      return typeof payload.text === 'string' ? payload.text : '';
    }

    /** One event block to its JSON payload, or null for keep-alive chatter. */
    function parseEvent(block) {
      var lines = block.split('\n');
      var data = [];
      for (var index = 0; index < lines.length; index += 1) {
        var line = lines[index];
        if (line.indexOf('data:') !== 0) continue;
        var value = line.slice(5);
        data.push(value.charAt(0) === ' ' ? value.slice(1) : value);
      }
      if (data.length === 0) return null;
      try {
        return JSON.parse(data.join('\n'));
      } catch (ignored) {
        return null;
      }
    }

    /** The recognizer said no; repeating the request would get the same answer. */
    function verdict(error) {
      error.verdict = true;
      return error;
    }

    /**
     * Consume the event stream. Interim text feeds the floating preview; the
     * closing event carries the text the recognizer settled on, which is what
     * gets inserted.
     */
    async function readEvents(response, onPartial) {
      if (!response.ok) throw verdict(new Error(translate('badStatus', { status: response.status })));
      if (!response.body || typeof response.body.getReader !== 'function') {
        throw retryable(new Error(translate('badResponse')));
      }
      var reader = response.body.getReader();
      var decoder = new TextDecoder('utf-8');
      var buffer = '';
      var settled = null;
      // One event per block, whatever the line ending: a proxy is free to use CRLF.
      var take = function take() {
        var match = /\r?\n\r?\n/.exec(buffer);
        if (match === null) return undefined;
        var block = buffer.slice(0, match.index);
        buffer = buffer.slice(match.index + match[0].length);
        return block;
      };
      var handle = function handle(block) {
        var payload = parseEvent(block);
        if (payload === null) return;
        if (typeof payload.error === 'string' && payload.error !== '') throw verdict(new Error(payload.error));
        if (payload.final === true) {
          settled = typeof payload.text === 'string' ? payload.text : '';
        } else if (settled === null && typeof payload.text === 'string' && payload.text !== '' && onPartial !== undefined) {
          onPartial(payload.text);
        }
      };
      try {
        for (;;) {
          var step = await reader.read();
          if (step.done) break;
          buffer += decoder.decode(step.value, { stream: true });
          for (var block = take(); block !== undefined; block = take()) handle(block);
        }
        // The decoder holds a split multi-byte character until it is flushed,
        // and the last block may arrive without its closing blank line.
        buffer += decoder.decode();
        for (var last = take(); last !== undefined; last = take()) handle(last);
        if (buffer.trim() !== '') {
          handle(buffer);
          buffer = '';
        }
      } catch (cause) {
        if (cause !== null && cause !== undefined && cause.verdict === true) throw cause;
        throw retryable(new Error(translate('unreachable', { message: messageOf(cause) })));
      } finally {
        try { await reader.cancel(); } catch (ignored) { /* the body is done either way */ }
      }
      if (settled === null) throw retryable(new Error(translate('badResponse')));
      return settled;
    }

    /* ------------------------------------------------------------ recording */

    /**
     * One press: acquire the microphone, stream PCM to the Host, and resolve
     * with the transcript once the button is released.
     *
     * `finish()` resolves to `null` for an accidental tap, `''` when nothing was
     * recognized, and the text otherwise.
     */
    function createSession() {
      var session = {
        // Every chunk is kept even while streaming succeeds: if the upload dies
        // at the instant the button is released, this is the only copy of the
        // take. One capped hold (MAX_HOLD_MS) costs at most ~3.8 MB.
        chunks: [],
        bytes: 0,
        // Fed with each interim transcript while the take is open; the settled
        // text arrives once, from the stream's closing event.
        onPartial: undefined,
        controller: undefined,
        request: undefined,
        // The reply is read from the first byte, not on release: a preview that
        // waits for the take to end is not a preview.
        pending: undefined,
        settled: undefined,
        streamBroken: false,
        aborted: false,
        /** A cancelled take must not write its line back after the draft was restored. */
        cancelled: false,
        stopped: false,
        startedAt: 0,
        release: undefined,
        context: undefined,
        /** Set by the component: ends the take the same way releasing would. */
        onLimit: undefined,
        /** Shortest take worth uploading; the key path lowers it. */
        minHoldMs: MIN_HOLD_MS,
        // Aborting the fetch closes the upload, so the Host stops recognizing
        // instead of finishing a take the user already dropped.
        cancel: typeof AbortController === 'function' ? new AbortController() : undefined,
      };

      session.start = async function start() {
        if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== 'function') {
          throw new Error(translate('noMedia'));
        }
        var stream;
        try {
          stream = await navigator.mediaDevices.getUserMedia({
            audio: { echoCancellation: true, noiseSuppression: true },
            video: false,
          });
        } catch (cause) {
          if (cause && cause.name === 'NotAllowedError') throw new Error(translate('denied'));
          if (cause && (cause.name === 'NotFoundError' || cause.name === 'OverconstrainedError')) {
            throw new Error(translate('noDevice'));
          }
          throw cause;
        }
        if (session.aborted) {
          stream.getTracks().forEach(function stopTrack(track) { track.stop(); });
          return;
        }
        session.startedAt = Date.now();
        // Owned from the moment the microphone opens: if building the audio
        // graph fails below, the tracks are still stopped.
        session.release = function stopTracks() {
          try {
            stream.getTracks().forEach(function stopTrack(track) { track.stop(); });
          } catch (ignored) { /* already gone */ }
        };
        var AudioCtor = window.AudioContext || window.webkitAudioContext;
        var context = new AudioCtor({ sampleRate: TARGET_RATE });
        session.context = context;
        if (context.state === 'suspended') await context.resume();
        var resample = createResampler(context.sampleRate);

        var source = context.createMediaStreamSource(stream);
        var processor = context.createScriptProcessor(4096, 1, 1);
        // The processor only has to run; muting it keeps the microphone out of
        // the speakers while the button is held.
        var mute = context.createGain();
        mute.gain.value = 0;
        session.release = function release() {
          try { source.disconnect(); } catch (ignored) { /* already gone */ }
          try { processor.disconnect(); } catch (ignored) { /* already gone */ }
          try { mute.disconnect(); } catch (ignored) { /* already gone */ }
          try {
            stream.getTracks().forEach(function stopTrack(track) { track.stop(); });
          } catch (ignored) { /* already gone */ }
          var closing = context.close();
          if (closing && typeof closing.catch === 'function') closing.catch(function ignore() {});
        };

        processor.onaudioprocess = function onAudio(event) {
          if (session.stopped || session.aborted) return;
          var pcm = toPcm16(resample(event.inputBuffer.getChannelData(0)));
          if (pcm.length === 0) return;
          session.chunks.push(pcm);
          session.bytes += pcm.length;
          if (session.controller !== undefined) {
            try {
              session.controller.enqueue(pcm);
            } catch (ignored) {
              // The Host closed the request; the recorded tail is still usable.
              session.streamBroken = true;
              session.controller = undefined;
            }
          }
          if (Date.now() - session.startedAt > MAX_HOLD_MS) {
            // Cap the take by ending it the same way a release would, instead of
            // going silent while the button still claims to be recording.
            session.stop();
            if (session.onLimit !== undefined) session.onLimit();
          }
        };
        source.connect(processor);
        processor.connect(mute);
        mute.connect(context.destination);

        // Stream while the button is held. If the browser refuses a streaming
        // request body, the whole recording is posted on release instead.
        try {
          var body = new ReadableStream({
            start: function start(controller) { session.controller = controller; },
            cancel: function cancel() { session.controller = undefined; },
          });
          var request = fetch(ROUTE, {
            method: 'POST',
            body: body,
            duplex: 'half',
            // Without this the host answers one JSON body on release and there is
            // no preview while the button is held; with it the reply is events.
            headers: { accept: 'text/event-stream', 'content-type': 'application/octet-stream' },
            credentials: 'same-origin',
            ...(session.cancel === undefined ? {} : { signal: session.cancel.signal }),
          });
          session.request = request;
          session.pending = readTranscript(request, session.onPartial).then(
            function settledText(text) {
              session.settled = { text: text };
              return text;
            },
            function settledError(cause) {
              session.settled = { cause: cause };
              throw cause;
            },
          );
          // finish() reads the outcome; this only keeps the rejection from
          // being reported as unhandled while the button is still held.
          session.pending.catch(function ignore() {});
        } catch (ignored) {
          session.streamBroken = true;
        }
      };

      session.stop = function stop() {
        if (session.stopped) return;
        session.stopped = true;
        if (session.release !== undefined) session.release();
        session.release = undefined;
      };

      session.abort = function abort() {
        session.aborted = true;
        session.stop();
        if (session.controller !== undefined) {
          try { session.controller.close(); } catch (ignored) { /* already closed */ }
          session.controller = undefined;
        }
        if (session.cancel !== undefined) {
          try { session.cancel.abort(); } catch (ignored) { /* already aborted */ }
        }
      };

      /** Post the whole recording at once; used when streaming did not deliver. */
      function postRecording() {
        var merged = new Uint8Array(session.bytes);
        var offset = 0;
        for (var index = 0; index < session.chunks.length; index += 1) {
          merged.set(session.chunks[index], offset);
          offset += session.chunks[index].length;
        }
        return readTranscript(fetch(ROUTE, {
          method: 'POST',
          body: merged,
          headers: { accept: 'text/event-stream', 'content-type': 'application/octet-stream' },
          credentials: 'same-origin',
          ...(session.cancel === undefined ? {} : { signal: session.cancel.signal }),
        }), session.onPartial);
      }

      session.finish = async function finish() {
        var heldMs = session.startedAt === 0 ? 0 : Date.now() - session.startedAt;
        session.stop();
        if (session.aborted || heldMs < session.minHoldMs || session.bytes === 0) {
          session.abort();
          return null;
        }
        if (session.controller !== undefined) {
          try {
            session.controller.close();
          } catch (ignored) {
            session.streamBroken = true;
          }
          session.controller = undefined;
        }
        if (!session.streamBroken && session.pending !== undefined) {
          try {
            return await session.pending;
          } catch (cause) {
            // The stream can fail at the very moment the button is released —
            // `streamBroken` is set from a promise callback that has not run yet.
            // The samples are all still in memory, so send them instead of
            // losing the take.
            if (cause === null || cause === undefined || cause.retryable !== true) throw cause;
            session.streamBroken = true;
          }
        }
        if (session.pending !== undefined) {
          // Reading already started, so a second read would hang on the same
          // body; the caller falls back to the recorded samples instead.
          session.pending.catch(function ignore() {});
        }
        return postRecording();
      };

      return session;
    }

    /* ------------------------------------------------------------- component */

    function MicIcon() {
      return h('svg', {
        width: 16, height: 16, viewBox: '0 0 24 24', fill: 'none',
        stroke: 'currentColor', strokeWidth: 2, strokeLinecap: 'round',
        strokeLinejoin: 'round', 'aria-hidden': 'true', focusable: 'false',
      },
        h('rect', { x: 9, y: 2, width: 6, height: 11, rx: 3 }),
        h('path', { d: 'M5 10a7 7 0 0 0 14 0' }),
        h('line', { x1: 12, y1: 17, x2: 12, y2: 21 }),
        h('line', { x1: 8, y1: 21, x2: 16, y2: 21 }),
      );
    }

    function VoiceprintIcon() {
      return h('svg', {
        width: 16, height: 16, viewBox: '0 0 24 24', fill: 'none',
        stroke: 'currentColor', strokeWidth: 2, strokeLinecap: 'round',
        strokeLinejoin: 'round', 'aria-hidden': 'true', focusable: 'false',
        className: 'dsh-wbvi-wave',
      },
        h('line', { x1: 4, y1: 10, x2: 4, y2: 14, className: 'dsh-wbvi-bar dsh-wbvi-b1' }),
        h('line', { x1: 8, y1: 7, x2: 8, y2: 17, className: 'dsh-wbvi-bar dsh-wbvi-b2' }),
        h('line', { x1: 12, y1: 4, x2: 12, y2: 20, className: 'dsh-wbvi-bar dsh-wbvi-b3' }),
        h('line', { x1: 16, y1: 7, x2: 16, y2: 17, className: 'dsh-wbvi-bar dsh-wbvi-b4' }),
        h('line', { x1: 20, y1: 10, x2: 20, y2: 14, className: 'dsh-wbvi-bar dsh-wbvi-b5' }),
      );
    }

    function SpinnerIcon() {
      return h('svg', {
        width: 16, height: 16, viewBox: '0 0 24 24', fill: 'none',
        stroke: 'currentColor', strokeWidth: 2.2, strokeLinecap: 'round',
        'aria-hidden': 'true', focusable: 'false',
        className: 'dsh-wbvi-spinner',
      },
        h('circle', { cx: 12, cy: 12, r: 8, strokeOpacity: 0.2 }),
        h('path', { d: 'M12 4a8 8 0 0 1 8 8' }),
      );
    }

    function Notice(props) {
      var tip = h('div', {
        className: 'dsh-wbvi-tip',
        'data-tone': props.tone,
        role: 'status',
        style: { left: props.left, top: props.top },
      }, props.text);
      if (reactDom && typeof reactDom.createPortal === 'function') {
        return reactDom.createPortal(tip, document.body);
      }
      return tip;
    }

    function HoldToTalk(props) {
      var inputActions = props.inputActions;
      // The Host's composer shell: where the live draft is read and written.
      var shell = props.keyboard;
      var phaseState = React.useState('idle');
      var phase = phaseState[0];
      var setPhase = phaseState[1];
      var noticeState = React.useState(null);
      var notice = noticeState[0];
      var setNotice = noticeState[1];
      var settingsState = React.useState(DEFAULTS);
      var settings = settingsState[0];
      var setSettings = settingsState[1];
      var sessionRef = React.useRef(null);
      var phaseRef = React.useRef('idle');
      var buttonRef = React.useRef(null);
      // Supports both tap-to-toggle (mobile natural UX) and hold-to-talk:
      // a short press (< TAP_THRESHOLD_MS) latches recording until the next tap;
      // a longer hold stops on release as before.
      var TAP_THRESHOLD_MS = 350;
      var pressDownAtRef = React.useRef(0);
      var latchedRef = React.useRef(false);
      var ignoreNextUpRef = React.useRef(false);
      // The settings a take starts with; a take in flight keeps its own copy.
      var settingsRef = React.useRef(DEFAULTS);
      settingsRef.current = settings;

      React.useEffect(function loadSettings() {
        var alive = true;
        fetchSettings().then(function apply(next) {
          if (alive && next !== null) setSettings(next);
        });
        return function stop() { alive = false; };
      }, []);

      function moveTo(next) {
        phaseRef.current = next;
        setPhase(next);
      }

      function showNotice(tone, text) {
        var rect = buttonRef.current ? buttonRef.current.getBoundingClientRect() : null;
        setNotice({
          tone: tone,
          text: text,
          left: rect === null ? 24 : Math.max(8, Math.min(rect.left - 8, window.innerWidth - 308)),
          top: rect === null ? 24 : Math.max(8, rect.top - 40),
        });
      }

      React.useEffect(function watchNotice() {
        if (notice === null) return undefined;
        var timer = setTimeout(function clear() { setNotice(null); }, notice.tone === 'error' ? 4200 : 2000);
        return function cancel() { clearTimeout(timer); };
      }, [notice]);

      React.useEffect(function cleanup() {
        return function unmount() {
          var session = sessionRef.current;
          sessionRef.current = null;
          if (session !== null) session.abort();
        };
      }, []);

      var insert = React.useCallback(function insert(text) {
        if (!text) {
          showNotice('info', translate('empty'));
          return;
        }
        if (inputActions === null || inputActions === undefined
          || typeof inputActions.captureInsertion !== 'function'
          || typeof inputActions.insertText !== 'function') {
          showNotice('error', translate('insertFailed', { message: 'composer insert is unavailable' }));
          return;
        }
        var span = inputActions.captureInsertion();
        var written = false;
        try {
          written = inputActions.insertText(text, span);
        } catch (cause) {
          showNotice('error', translate('insertFailed', { message: messageOf(cause) }));
          return;
        }
        if (!written) showNotice('error', translate('insertConflict'));
      }, [inputActions]);

      async function finishSession(session) {
        var text;
        try {
          text = await session.finish();
        } catch (cause) {
          moveTo('idle');
          showNotice('error', messageOf(cause));
          return;
        }
        moveTo('idle');
        // The settled text replaces the live preview in one write: the
        // recognizer revises its tail, so the preview is never what is kept.
        if (session.writer !== null && session.writer.text(text === null ? '' : text)) {
          report('final', { chars: text === null ? 0 : text.length });
          return;
        }
        // The writer lost the draft (the user typed over the preview): take the
        // preview back out before inserting, or the same words land twice.
        if (session.writer !== null) session.writer.discard();
        if (text === null) return; // accidental tap
        // No composer to rewrite (or the user typed over it): insert at the caret.
        insert(text);
      }

      /** The hold cap fired: end the take now so the result is not lost. */
      function releaseFromLimit(session) {
        if (sessionRef.current !== session) return;
        sessionRef.current = null;
        if (phaseRef.current !== 'recording') return;
        moveTo('busy');
        finishSession(session);
      }

      async function begin(event, fromKey) {
        if (event !== null && event !== undefined && event.button !== undefined && event.button !== 0) return;
        if (fromKey !== true) {
          event.preventDefault();
          // If already recording (latched tap mode) or starting, a second tap ends the take.
          if (phaseRef.current === 'recording') {
            ignoreNextUpRef.current = true;
            latchedRef.current = false;
            release();
            return;
          }
          if (phaseRef.current === 'starting') {
            ignoreNextUpRef.current = true;
            latchedRef.current = false;
            cancel();
            return;
          }
        }
        if (phaseRef.current !== 'idle') return;
        if (fromKey !== true) {
          pressDownAtRef.current = Date.now();
          latchedRef.current = false;
          ignoreNextUpRef.current = false;
        }
        moveTo('starting');
        // Refresh in the background: the threshold is only read when the take
        // ends, so waiting here would delay the microphone for no reason.
        fetchSettings().then(function apply(next) {
          if (next === null) return;
          settingsRef.current = next;
          setSettings(next);
        });
        var session = createSession();
        session.writer = draftWriter(inputActions);
        report('start', {
          setDraft: inputActions && typeof inputActions.setDraft === 'function' ? 'yes' : 'no',
          insert: inputActions && typeof inputActions.insertText === 'function' ? 'yes' : 'no',
          writer: session.writer === null ? 'off' : 'on',
          draft: session.writer === null ? 'none' : session.writer.source,
        });
        session.minHoldMs = fromKey === true
          ? Math.min(ALT_MIN_HOLD_MS, settingsRef.current.minHoldMs)
          : settingsRef.current.minHoldMs;
        session.onLimit = function onLimit() { releaseFromLimit(session); };
        session.onPartial = function onPartial(text) {
          // The composer is the preview: each sentence lands where it will stay.
          if (session.cancelled) return;
          if (session.writer !== null) {
            session.writer.text(text);
            report('partial', { chars: text.length });
            return;
          }
          report('writer-off', { chars: text.length });
        };
        sessionRef.current = session;
        try {
          await session.start();
        } catch (cause) {
          sessionRef.current = null;
          latchedRef.current = false;
          session.abort();
          moveTo('idle');
          showNotice('error', messageOf(cause));
          return;
        }
        if (session.aborted) {
          sessionRef.current = null;
          latchedRef.current = false;
          moveTo('idle');
          return;
        }
        moveTo('recording');
      }

      function onPointerUp(event) {
        if (ignoreNextUpRef.current) {
          ignoreNextUpRef.current = false;
          return;
        }
        var pressMs = pressDownAtRef.current > 0 ? (Date.now() - pressDownAtRef.current) : 0;
        if (pressMs < TAP_THRESHOLD_MS && (phaseRef.current === 'starting' || phaseRef.current === 'recording')) {
          // Short tap: latch into hands-free recording until the next tap.
          latchedRef.current = true;
          return;
        }
        if (latchedRef.current) return;
        release();
      }

      function onPointerCancel() {
        if (latchedRef.current) return;
        var pressMs = pressDownAtRef.current > 0 ? (Date.now() - pressDownAtRef.current) : 0;
        if (pressMs < TAP_THRESHOLD_MS && (phaseRef.current === 'starting' || phaseRef.current === 'recording')) {
          latchedRef.current = true;
          return;
        }
        release();
      }

      function release() {
        latchedRef.current = false;
        var session = sessionRef.current;
        sessionRef.current = null;
        if (session === null) {
          if (phaseRef.current === 'starting') moveTo('idle');
          return;
        }
        if (phaseRef.current === 'starting') {
          // Let go before the microphone opened: that is a tap, not a take.
          session.abort();
          moveTo('idle');
          return;
        }
        moveTo('busy');
        finishSession(session);
      }

      /** Drop the take without transcribing: another key joined, or focus left. */
      function cancel() {
        latchedRef.current = false;
        var session = sessionRef.current;
        sessionRef.current = null;
        if (session === null) return;
        session.cancelled = true;
        session.abort();
        if (session.writer !== null) {
          if (session.writer.text('') === false) session.writer.discard();
        }
        moveTo('idle');
      }

      // Holding Alt behaves exactly like holding the button, so the composer can
      // be dictated without reaching for the pointer.
      var holdRef = React.useRef(null);
      holdRef.current = { begin: begin, release: release, cancel: cancel };
      var altTimerRef = React.useRef(null);

      React.useEffect(function listenAlt() {
        /** The composer container: the nearest ancestor of this button that also holds an editor. */
        function composerBox() {
          var button = buttonRef.current;
          if (button === null) return null;
          var node = button.parentElement;
          for (var depth = 0; depth < 12 && node !== null && node !== undefined; depth += 1) {
            if (node === document.body || node === document.documentElement) return null;
            if (typeof node.querySelector === 'function'
              && node.querySelector('[contenteditable="true"], textarea') !== null) return node;
            node = node.parentElement;
          }
          return null;
        }
        /**
         * Alt only dictates while the caret sits in a text-entry surface: the
         * composer editor, or this button. Anywhere else on the page the key keeps
         * its usual meaning, which is what stops stray Alt presses from recording.
         *
         * The check deliberately does not depend on the composer's DOM shape: the
         * editor is the only text-entry surface on screen in practice, so matching
         * the focused element is both simpler and far less brittle than walking up
         * from this button looking for an ancestor.
         */
        function caretHere() {
          var active = document.activeElement;
          if (active === null || active === undefined) return false;
          var button = buttonRef.current;
          if (button !== null && active === button) return true;
          if (active.isContentEditable === true) return true;
          if (typeof active.matches === 'function'
            && active.matches('textarea, input, [contenteditable="true"], [contenteditable=""]')) return true;
          var box = composerBox();
          return box !== null && box.contains(active);
        }
        /** True when Alt went down and came back up before the microphone opened. */
        function disarm() {
          if (altTimerRef.current === null) return false;
          clearTimeout(altTimerRef.current);
          altTimerRef.current = null;
          return true;
        }
        function onDown(event) {
          if (event.key !== 'Alt' || event.repeat) return;
          if (event.isComposing) return;
          if (!caretHere()) return;
          if (altTimerRef.current !== null) return;
          if (phaseRef.current !== 'idle') return;
          // Consume the press so the window does not treat it as a menu key.
          // Only after the guard above: an Alt tap that was never going to
          // dictate must still reach the browser's own Alt shortcuts.
          event.preventDefault();
          // Alt is the prefix of Alt+Tab and friends, so nothing opens until the
          // key is held long enough to mean dictation.
          altTimerRef.current = setTimeout(function arm() {
            altTimerRef.current = null;
            // The keydown event is long gone; the microphone only needs a flag.
            holdRef.current.begin(null, true);
          }, ALT_ARM_MS);
        }
        function onOtherKey(event) {
          // Another key joined: this is a shortcut, not dictation. Modifiers and
          // IME composition are not typing, so they leave the take alone.
          if (event.key === 'Alt') return;
          if (event.isComposing) return;
          if (event.key === 'Shift' || event.key === 'Control' || event.key === 'Meta' || event.key === 'CapsLock') return;
          if (disarm()) return;
          if (sessionRef.current === null) return;
          holdRef.current.cancel();
        }
        function onUp(event) {
          if (event.key !== 'Alt') return;
          if (disarm()) return;
          holdRef.current.release();
        }
        function onBlur() {
          // The keyup of an Alt+Tab lands in another window; end the take here.
          if (disarm()) return;
          holdRef.current.cancel();
        }
        window.addEventListener('keydown', onDown, true);
        window.addEventListener('keydown', onOtherKey, true);
        window.addEventListener('keyup', onUp, true);
        window.addEventListener('blur', onBlur);
        return function stopListening() {
          disarm();
          window.removeEventListener('keydown', onDown, true);
          window.removeEventListener('keydown', onOtherKey, true);
          window.removeEventListener('keyup', onUp, true);
          window.removeEventListener('blur', onBlur);
        };
      }, []);

      function onKeyDown(event) {
        if (event.key !== 'Enter' && event.key !== ' ') return;
        if (phaseRef.current !== 'idle') return;
        event.preventDefault();
        begin(event);
      }

      function onKeyUp(event) {
        if (event.key !== 'Enter' && event.key !== ' ') return;
        event.preventDefault();
        release();
      }

      var isActive = phase === 'starting' || phase === 'recording';
      var isBusy = phase === 'busy';
      var iconKey = isBusy ? 'busy' : isActive ? 'active' : 'idle';
      var iconNode = isBusy ? h(SpinnerIcon) : isActive ? h(VoiceprintIcon) : h(MicIcon);
      var label = isActive ? translate('release')
        : isBusy ? translate('busy') : translate('hold');
      var button = h('button', {
        ref: buttonRef,
        type: 'button',
        className: 'dsh-wbvi',
        'data-phase': phase,
        'data-active': isActive ? 'true' : 'false',
        title: label,
        'aria-label': label,
        'aria-pressed': isActive ? 'true' : 'false',
        // Never disabled while starting: a disabled button loses focus, and the
        // keyup that ends a keyboard take would go to the body instead.
        disabled: isBusy,
        onPointerDown: begin,
        onPointerUp: onPointerUp,
        onPointerCancel: onPointerCancel,
        onContextMenu: function blockMenu(event) { event.preventDefault(); },
        onKeyDown: onKeyDown,
        onKeyUp: onKeyUp,
      },
        h('span', { key: iconKey, className: 'dsh-wbvi-icon' }, iconNode),
      );

      var layers = [button];
      if (notice !== null) layers.push(h(Notice, notice));
      if (layers.length === 1) return button;
      return h(React.Fragment, null, layers);
    }

    /* ------------------------------------------------------------------ apply */

    /**
     * The bundle's own settings page.
     *
     * `plugins.bundle.config` is keyed by the npm package name, which is what
     * the plugin page looks up. The form reads the live values from the Host
     * and writes each edit back through it, so the page never has to be
     * reloaded for a change to reach the microphone.
     */
    function SettingsCard(props) {
      var state = React.useState(null);
      var values = state[0];
      var setValues = state[1];
      var statusState = React.useState('idle');
      var status = statusState[0];
      var setStatus = statusState[1];
      var tokenState = React.useState('');
      var tokenDraft = tokenState[0];
      var setTokenDraft = tokenState[1];

      React.useEffect(function load() {
        var alive = true;
        fetchSettings().then(function apply(next) {
          if (alive && next !== null) setValues(next);
        });
        return function stop() { alive = false; };
      }, []);

      function save(field, value) {
        setStatus('saving');
        fetch(CONFIG_ROUTE, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          credentials: 'same-origin',
          body: JSON.stringify({ [field]: value }),
        })
          .then(function check(response) {
            if (!response.ok) throw new Error(translate('settingsFailed', { status: response.status }));
            return response.json();
          })
          .then(function applied(payload) {
            if (payload && payload.values) setValues(payload.values);
            else setValues(function merge(previous) {
              var next = {
                minHoldMs: previous.minHoldMs, effect: previous.effect, ringColor: previous.ringColor,
                language: previous.language, region: previous.region, accounts: previous.accounts,
                hasToken: previous.hasToken,
              };
              if (field === 'token') next.hasToken = Boolean(String(value || '').trim());
              else next[field] = value;
              return next;
            });
            setStatus('saved');
          })
          .catch(function failed(cause) { setStatus('error:' + messageOf(cause)); });
      }

      if (values === null) return h('p', { className: 'dsh-wbvi-sub' }, translate('settingsLoading'));

      var isErr = status.indexOf('error:') === 0;
      var note = status === 'saving' ? translate('settingsSaving')
        : status === 'saved' ? translate('settingsSaved')
          : isErr ? status.slice(6) : '';
      var hasAccounts = values.accounts > 0;

      function regionCard(value, title, host) {
        var active = values.region === value;
        return h('button', {
          type: 'button',
          className: 'dsh-wbvi-opt',
          'data-active': active ? 'true' : 'false',
          'aria-pressed': active ? 'true' : 'false',
          disabled: status === 'saving',
          onClick: function picked() {
            if (active) return;
            save('activeRegion', value);
          },
        },
          h('span', { className: 'dsh-wbvi-opt-top' },
            h('span', { className: 'dsh-wbvi-opt-dot' }),
            title,
          ),
          h('span', { className: 'dsh-wbvi-opt-host' }, host),
        );
      }

      return h('div', { className: 'dsh-wbvi-form' },
        h('div', { className: 'dsh-wbvi-card' },
          h('div', { className: 'dsh-wbvi-head' },
            h('span', { className: 'dsh-wbvi-title' }, translate('fieldRegion')),
            h('span', { className: 'dsh-wbvi-badge', 'data-ready': hasAccounts ? 'true' : 'false' },
              h('span', { className: 'dsh-wbvi-badge-dot' }),
              hasAccounts ? translate('accountsReady', { count: values.accounts }) : translate('accountsEmpty'),
            ),
          ),
          h('div', { className: 'dsh-wbvi-seg' },
            regionCard('ai', translate('regionAiTitle'), translate('regionAiHost')),
            regionCard('cn', translate('regionCnTitle'), translate('regionCnHost')),
          ),
          h('p', { className: 'dsh-wbvi-sub' }, translate('regionHint')),
        ),
        h('div', { className: 'dsh-wbvi-card' },
          h('div', { className: 'dsh-wbvi-head' },
            h('span', { className: 'dsh-wbvi-title' }, translate('fieldToken')),
            h('span', { className: 'dsh-wbvi-badge', 'data-ready': values.hasToken ? 'true' : 'false' },
              h('span', { className: 'dsh-wbvi-badge-dot' }),
              values.hasToken ? translate('tokenConfigured') : translate('tokenUnset'),
            ),
          ),
          h('input', {
            type: 'password',
            className: 'dsh-wbvi-input',
            value: tokenDraft,
            placeholder: values.hasToken ? translate('tokenSavedPlaceholder') : translate('tokenPlaceholder'),
            onChange: function typed(event) { setTokenDraft(event.target.value); },
          }),
          h('div', { className: 'dsh-wbvi-actions' },
            note !== ''
              ? h('span', { className: 'dsh-wbvi-status', 'data-err': isErr ? 'true' : 'false', role: isErr ? 'alert' : 'status' }, note)
              : h('span', { className: 'dsh-wbvi-sub' }, translate('tokenHint')),
            h('div', { className: 'dsh-wbvi-btns' },
              values.hasToken ? h('button', {
                type: 'button',
                className: 'dsh-wbvi-btn',
                disabled: status === 'saving',
                onClick: function clearToken() {
                  setTokenDraft('');
                  save('token', '');
                },
              }, translate('tokenClear')) : null,
              h('button', {
                type: 'button',
                className: 'dsh-wbvi-btn dsh-wbvi-btn-primary',
                disabled: status === 'saving' || tokenDraft.trim() === '',
                onClick: function applyToken() {
                  var nextToken = tokenDraft.trim();
                  if (!nextToken) return;
                  setTokenDraft('');
                  save('token', nextToken);
                },
              }, translate('tokenSave')),
            ),
          ),
        ),
        h('div', { className: 'dsh-wbvi-card' },
          h('div', { className: 'dsh-wbvi-inline' },
            h('div', { className: 'dsh-wbvi-inline-text' },
              h('span', { className: 'dsh-wbvi-title' }, translate('fieldMinHold')),
              h('p', { className: 'dsh-wbvi-sub' }, translate('minHoldHint')),
            ),
            h('div', { className: 'dsh-wbvi-numbox' },
              h('input', {
                type: 'number', min: 0, max: 2000, step: 10,
                className: 'dsh-wbvi-num',
                value: values.minHoldMs,
                onChange: function changed(event) { save('minHoldMs', Number(event.target.value)); },
              }),
              h('span', { className: 'dsh-wbvi-unit' }, translate('unitMs')),
            ),
          ),
        ),
      );
    }

    function apply(ctx) {
      ctx.effect(function installStyles() {
        var tag = document.createElement('style');
        tag.setAttribute('data-dsh-wbvi', '');
        tag.textContent = CSS;
        document.head.appendChild(tag);
        return function remove() { tag.remove(); };
      }, NS + ': styles');

      ctx.slots.inject(SLOT, function contribute() {
        return ctx.slots.register({ name: SLOT, id: 'wb-asr-mic', order: 10 }, HoldToTalk);
      });

      // The settings page lives on the bundle's own card, keyed by package name.
      ctx.slots.inject('plugins.bundle.config', function contributeSettings() {
        return ctx.slots.register({
          name: 'plugins.bundle.config',
          key: 'dsh-voice-input-wb-asr',
        }, function render(ownerProps) {
          if (ownerProps && ownerProps.view === 'summary') return null;
          return h(SettingsCard, null);
        });
      });

      // The dictionary is registered under this package's namespace; `translate`
      // keeps the built-in table until the service answers, so a profile without
      // a locale service still shows readable text.
      if (typeof ctx.inject === 'function') {
        ctx.inject(['locale'], function bindLocale(scoped) {
          scoped.effect(function register() {
            return scoped.locale.register(NS, { zh: ZH, en: EN });
          }, NS + ': dictionaries');
          translate = scoped.locale.bind(NS);
        });
      }
    }

    return { name: NS, inject: ['slots'], apply: apply };
  },
});
