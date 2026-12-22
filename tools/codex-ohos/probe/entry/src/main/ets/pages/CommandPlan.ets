// SPDX-License-Identifier: Apache-2.0
// Parse the complete request before starting any of its commands.
export interface CommandPlan {
  script: string
  writes: boolean
  error: string
}

export function commandPlan(raw: string): CommandPlan {
  const invalid: CommandPlan = { script: '', writes: false, error: '终端请求无效，未执行' }
  if (typeof raw !== 'string' || raw.length > 900 ||
    /[\x00-\x09\x0b-\x1f\x7f\u200b-\u200f\u2028-\u202e\u2066-\u2069]/.test(raw)) return invalid
  const script = raw.trim()
  const lines = script.split('\n')
  if (!script || lines.length > 12) return invalid
  let writes = false
  for (const rawLine of lines) {
    const parts = rawLine.startsWith('write ') ? [rawLine] : rawLine.split('|')
    const line = parts[0].trimEnd()
    if (parts.length > 7 || (parts.length > 1 && !/^(ls|echo|cat)( |$)/.test(line))) return invalid
    if (parts.slice(1).some((f: string) =>
      !/^(?:head [1-9][0-9]{0,2}|tail [1-9][0-9]{0,2}|grep [^|]+|wc -l|sort|uniq)$/.test(f.trim()))) return invalid
    const i = line.indexOf(' ')
    const op = i < 0 ? line : line.slice(0, i)
    const arg = i < 0 ? '' : line.slice(i + 1)
    if (op === 'echo' || line === 'pwd' || line === 'ls' || line === 'ls .') continue
    if (op === 'sleep' && /^(?:[1-9]|1[0-9]|20)$/.test(arg)) continue
    const write = op === 'mkdir' || op === 'touch' || op === 'write'
    if (!write && op !== 'ls' && op !== 'cat') {
      invalid.error = '命令不在允许范围或参数无效，整次未执行'
      return invalid
    }
    const path = op === 'write' ? arg.slice(0, arg.indexOf(' ')) : arg
    if (op === 'write' && (arg.indexOf(' ') < 1 || !arg.slice(arg.indexOf(' ') + 1).trim())) return invalid
    if (path.length > 300 || /[\\*?<>;&|`$"']/.test(path) ||
      /auth\.json|credential|token|id_rsa|id_ed25519|\.pem|\.p12|\.key|password|cookie|secret/i.test(path) ||
      path.split('/').some((part: string) => !part || part.startsWith('.') || part.trim() !== part)) {
      invalid.error = '路径越界或受限，整次未执行'
      return invalid
    }
    if (writes && write) {
      invalid.error = '一次只能新建一个文件或目录，整次未执行'
      return invalid
    }
    if (write) writes = true
  }
  return { script: script, writes: writes, error: '' }
}
