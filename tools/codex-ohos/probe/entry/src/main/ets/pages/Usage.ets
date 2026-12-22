// SPDX-License-Identifier: Apache-2.0
interface RateWindow {
  used_percent: number
  window_minutes?: number
  resets_at?: number
}
interface Limits {
  primary?: RateWindow
  secondary?: RateWindow
}
interface Tokens {
  input: number
  output: number
  total: number
}

function windowText(label: string, w?: RateWindow): string {
  if (!w || !Number.isFinite(w.used_percent) || w.used_percent < 0) return ''
  const minutes = w.window_minutes
  const period = minutes ? (minutes % 60 === 0 ? minutes / 60 + ' 小时' : minutes + ' 分钟') : label
  return period + ' · 已用 ' + w.used_percent + '% · 剩余 ' +
    Number(Math.max(0,100 - w.used_percent).toFixed(2)) + '%' +
    (w.resets_at ? '\n重置 ' + new Date(w.resets_at * 1000).toLocaleString() : '')
}

export function limitsText(data: string): string {
  try {
    const limits = JSON.parse(data) as Limits
    return [windowText('主额度',limits.primary), windowText('次额度',limits.secondary)].join('\n').trim()
  } catch {
    return ''
  }
}

export function usageText(data: string): string {
  try {
    const u = JSON.parse(data) as Tokens
    if ([u.input,u.output,u.total].every((v: number) => Number.isFinite(v) && v >= 0)) {
      return '上次请求 · 输入 ' + u.input + ' · 输出 ' + u.output + ' · 合计 ' + u.total + ' tokens'
    }
  } catch {}
  return '上次请求用量未返回'
}
