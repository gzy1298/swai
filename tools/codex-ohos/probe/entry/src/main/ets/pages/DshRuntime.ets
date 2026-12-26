// SPDX-License-Identifier: Apache-2.0
// Based on Swai AgentWorkspace. Publish a complete tree by rename and keep prior data.
import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import zlib from '@ohos.zlib'

let preparing: Promise<string> | undefined = undefined

async function unpack(ctx: common.UIAbilityContext): Promise<string> {
  // Only the bundled runtime changes. DSH_HOME and all user sessions stay put.
  const root = ctx.filesDir + '/dsh-030rc4-mobile-v1'
  const bin = '/node_modules/@deepseek-ai/dsh/lib/bin.js'
  if (fs.accessSync(root + bin)) return root

  const staging = root + '.stage-' + Date.now()
  const archive = staging + '.zip'
  await fs.mkdir(staging)
  const res = ctx.resourceManager
  const raw = await res.getRawFd('dsh-runtime.zip')
  try {
    const out = await fs.open(archive, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE)
    try {
      const buf = new ArrayBuffer(1024 * 1024)
      let done = 0
      while (done < raw.length) {
        const n = await fs.read(raw.fd, buf, {
          offset: raw.offset + done, length: Math.min(buf.byteLength, raw.length - done)
        })
        if (n <= 0 || await fs.write(out.fd, buf, { length: n }) !== n) {
          throw new Error('Incomplete DSH archive')
        }
        done += n
      }
    } finally {
      await fs.close(out)
    }
  } finally {
    await res.closeRawFd('dsh-runtime.zip')
  }
  await zlib.decompressFile(archive, staging)
  if (!fs.accessSync(staging + bin) || !fs.accessSync(staging + '/bridge/swai-tools.mjs')) {
    throw new Error('Incomplete DSH runtime')
  }
  // The original plugin talks to the desktop HTTP bridge. Keep it intact
  // alongside the private-channel adapter, outside the user's workspace.
  const bridge = staging + '/bridge/swai-tools.mjs'
  const plugin = await res.getRawFileContent('swai-dsh-tools.mjs')
  if (!plugin.byteLength) throw new Error('Missing DSH adapter')
  await fs.rename(bridge, staging + '/bridge/swai-tools.upstream.mjs')
  const file = await fs.open(bridge, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE)
  try {
    const source = plugin.buffer.slice(plugin.byteOffset, plugin.byteOffset + plugin.byteLength)
    if (await fs.write(file.fd, source) !== plugin.byteLength) throw new Error('Incomplete DSH adapter')
  } finally {
    await fs.close(file)
  }
  await fs.rename(staging, root)
  return root
}

export function prepareDsh(ctx: common.UIAbilityContext): Promise<string> {
  if (!preparing) preparing = unpack(ctx)
  return preparing
}
