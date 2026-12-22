// SPDX-License-Identifier: Apache-2.0
// Offline approval and handoff tests. Never drives a phone or calls a model.
import fs from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import assert from 'node:assert/strict'

const page = fs.readFileSync('tools/codex-ohos/probe/entry/src/main/ets/pages/Index.ets', 'utf8')
function method(name, next) {
  const start = page.indexOf('  private ' + name + '(')
  const end = page.indexOf('  private ' + next + '(', start)
  assert.ok(start >= 0 && end > start)
  return page.slice(start, end)
}
const code = method('confirmTurn', 'async listDownloads') + method('approveUi', 'async matchTree')
const build = Function('uiHost', 'UiTransfer', 'setInterval', 'clearInterval',
  stripTypeScriptTypes('class TestPage {\n' + code + '\n}') + '; return TestPage')

const target = 'com.huawei.hmos.settings'
const swipe = { action: 'swipe', x: 640, y: 1900, end_x: 640, end_y: 850, text: '' }
const input = { action: 'input', x: 0, y: 0, end_x: 0, end_y: 0, text: 'Swai729' }

async function check(request, decision) {
  const calls = []
  let dialog, sent, acquired = 0, released = 0, tick
  const host = {
    mark() {},
    state: () => decision === 'disconnect' ? '断开' : 'connected',
    schedule(...args) { calls.push(args); return '' },
    progress: () => 'ready:7'
  }
  class Transfer {
    async start() { acquired++; return '' }
    release() { released++ }
  }
  const Page = build(host, Transfer, cb => { tick = cb; return 1 }, () => {})
  const p = Object.assign(new Page(), {
    generation: 0, action: -1, target, uiPrompt: request === swipe ?
      '从 (640,1900) 滑到 (640,850)' : '仅输入 Swai729，不回车',
    getUIContext: () => ({showAlertDialog: d => { dialog = d }, getHostContext: () => ({})}),
    start(kind, text) { assert.equal(kind, 5); sent = text },
    releaseTransfer() { this.transfer?.release() },
    finish(msg) { this.releaseTransfer(); this.failure = msg },
    showUiResult(id) { this.resultId = id }
  })
  p.confirmTurn(5)
  assert.equal(sent, undefined)
  assert.ok(dialog.message.includes(target))
  p.target = 'com.huawei.hmos.calculator'
  if (decision === 'cancel') {
    dialog.primaryButton.action()
    assert.equal(sent, undefined)
    return
  }
  dialog.secondaryButton.action()
  assert.ok(sent.includes(target) && sent.includes(p.uiPrompt))
  p.approveUi(JSON.stringify(request))
  assert.ok(dialog.message.includes(target))
  assert.ok(dialog.message.includes(request === swipe ? '(640, 1900) → (640, 850)' : '「Swai729」'))
  assert.equal(calls.length, 0)
  if (decision === 'stop') p.generation++
  const allow = decision !== 'reject'
  await (allow ? dialog.secondaryButton : dialog.primaryButton).action()
  if (decision === 'stop' || decision === 'disconnect') {
    assert.equal(calls.length, 0)
    assert.equal(acquired, released)
    return
  }
  assert.deepEqual(calls, [[request.action, target, request.text, request.x, request.y,
    request.end_x, request.end_y, allow]])
  assert.equal(acquired, Number(allow))
  if (allow) {
    tick()
    assert.equal(p.resultId, 7)
    assert.equal(released, 1)
  } else assert.equal(tick, undefined)
}
for (const r of [swipe, input]) {
  for (const d of ['cancel', 'reject', 'stop', 'disconnect', 'approve']) await check(r, d)
}
console.log('PASS swipe and input: 10 offline cases, target binding, approvals, cancellation, disconnect and release')
