// SPDX-License-Identifier: Apache-2.0
// Validate the transport only. Guest authority is enforced after expansion by WASI.
export interface CommandPlan {
  script: string
  error: string
}
export function commandPlan(raw: string): CommandPlan {
  if (typeof raw !== 'string' || !raw.trim() || raw.length > 8192 || raw.includes('\x00')) {
    return { script: '', error: '请输入不超过 8192 字符的 Shell 脚本，不能含 NUL' }
  }
  return { script: raw.replace(/\r\n/g, '\n'), error: '' }
}
