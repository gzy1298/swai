// SPDX-License-Identifier: Apache-2.0
export interface ToolStep {
  name: string
  args: string
  id: string
  result: string
}
interface History {
  goal: string
  history: ToolStep[]
  final_only: boolean
}
interface ToolOutput {
  stdout: string
  stderr: string
  exit_code: number
  truncated: boolean
}

export function sensitive(value: string): boolean {
  return /(?:-----BEGIN [A-Z ]*PRIVATE KEY|\bsk-[\w-]{12,}|\bgh[pousr]_[A-Za-z0-9]{12,}|\beyJ[\w-]{10,}\.[\w-]+\.|\bbearer\s+\S+|(?:access.?token|refresh.?token|id.?token|api.?key|password|authorization|cookie|密钥|密码|验证码)["' ]*[:=：])/i.test(value)
}

// One in-memory conversation per explicit send. Never restore a tool from disk.
export class ToolLoop {
  goal: string = ''
  steps: ToolStep[] = []
  current: ToolStep | undefined = undefined
  failures: number = 0
  destructive: boolean = false
  finalOnly: boolean = false
  deadline: number = 0

  begin(goal: string): void {
    this.goal = goal
    this.deadline = Date.now() + 300000
  }

  accept(payload: string): ToolStep {
    const step = JSON.parse(payload) as ToolStep
    if (this.finalOnly || !this.goal || this.current || this.steps.length >= 8 || !step.id ||
      typeof step.args !== 'string' || !['terminal','files','calendar'].includes(step.name) ||
      this.steps.some((s: ToolStep) => s.id === step.id) || sensitive(step.args)) throw new Error('invalid')
    this.current = step
    return step
  }

  record(stdout: string, stderr: string, code: number): string {
    const step = this.current
    if (!step || Date.now() >= this.deadline || sensitive(stdout) || sensitive(stderr)) return ''
    // The VM already caps both channels. Preserve that exact output, including error context.
    const terminal = step.name === 'terminal'
    const out = terminal ? stdout : stdout.slice(0, 8192)
    const err = terminal ? stderr : stderr.slice(0, 8192)
    const output: ToolOutput = {
      stdout: out, stderr: err, exit_code: code,
      truncated: out.length < stdout.length || err.length < stderr.length ||
        out.includes('[输出已截断]') || err.includes('[输出已截断]')
    }
    step.result = JSON.stringify(output)
    this.steps.push(step)
    this.current = undefined
    this.failures = code === 0 ? 0 : this.failures + 1
    this.finalOnly = this.steps.length >= 8 || this.failures >= 2 || code === 124 || code === 126
    const packet: History = { goal: this.goal, history: this.steps, final_only: this.finalOnly }
    return JSON.stringify(packet)
  }
}