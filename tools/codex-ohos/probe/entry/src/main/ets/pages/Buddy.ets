// SPDX-License-Identifier: Apache-2.0
import { serialManager } from '@kit.BasicServicesKit'

export function parseBuddy(line: string): string {
  if (!/^INFO protocol=13\s/.test(line) || !/\scharacter=gpt-ojou(\s|$)/.test(line)) return ''
  const mode = line.match(/\smode=([a-zA-Z0-9_-]{1,32})\s/)
  const volume = line.match(/\ssound_volume=(\d{1,3})\s/)
  if (!mode || !volume || Number(volume[1]) > 100) return ''
  return '在线 · 模式 ' + mode[1] + ' · 音量 ' + volume[1] + '%'
}

export async function readBuddy(): Promise<string> {
  if (!canIUse('SystemCapability.USB.USBManager.Serial')) return '离线 · 系统不支持 USB 串口'
  const ports = serialManager.getPortList()
  if (ports.length !== 1) return '离线 · 请只连接一台小桶'
  const id = ports[0].portId
  if (!serialManager.hasSerialRight(id) && !(await serialManager.requestSerialRight(id))) return '离线 · USB 未授权'
  serialManager.open(id)
  try {
    serialManager.setAttribute(id, { baudRate: serialManager.BaudRates.BAUDRATE_115200 })
    if (await serialManager.write(id, new Uint8Array([105]), 500) !== 1) return '离线'
    const bytes = new Uint8Array(1024)
    let line = ''
    const until = Date.now() + 2500
    while (Date.now() < until) {
      const n = await serialManager.read(id, bytes, 500)
      if (n <= 0) break
      for (let i = 0; i < n; i++) {
        if (bytes[i] === 10) {
          const status = parseBuddy(line)
          if (status) return status
          line = ''
        } else if (line.length < 512) line += String.fromCharCode(bytes[i])
      }
    }
    return '离线 · 未收到有效 INFO'
  } finally {
    serialManager.close(id)
  }
}
