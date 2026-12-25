// SPDX-License-Identifier: Apache-2.0
// Concatenated after the pinned wasi-sh shim in a fresh Worker per command.
// No host mounts, custom applets, request ports, network adapters or inherited env.
(() => {
  const root = '/workspace'
  const encoder = new TextEncoder()
  const MiB = 1024 * 1024
  class Blocked extends Error {}
  class Limit extends Error {}
  class ExportFailure extends Error {}
  const reject = () => { throw new Blocked() }
  const requireSpace = ok => { if (!ok) throw new Limit() }

  function boundedModule(bytes) {
    // The pinned 0.11.0 wasm has one defined memory with min=2 and no maximum.
    // Add a max of 256 x 64KiB (LEB128 0x80 0x02). Fail closed on layout change.
    const offset = 2646
    const original = [5, 3, 1, 0, 2]
    if (!(bytes instanceof Uint8Array) || bytes.length !== 375884 ||
      original.some((x, i) => bytes[offset + i] !== x)) throw new Error('wasm')
    const capped = new Uint8Array(bytes.length + 2)
    capped.set(bytes.subarray(0, offset))
    capped.set([5, 5, 1, 1, 2, 0x80, 2], offset)
    capped.set(bytes.subarray(offset + original.length), offset + 7)
    return new WebAssembly.Module(capped)
  }

  // Flush the first chunk promptly. Bound both data and message count even for
  // a script writing single bytes. Keep room for the truncation notice.
  function channel(name) {
    const marker = '\n[输出已截断]\n'
    const cap = 8192
    const streamingCap = cap - encoder.encode(marker).length
    const decoder = new TextDecoder()
    let received = 0, size = 0, sent = 0, posts = 0, last = 0, clipped = false
    let pending = ''
    function append(text) {
      // Invalid UTF-8 can expand to three-byte replacement characters. Bound
      // the delivered text too, without splitting Unicode scalar values.
      for (const ch of text) {
        const cp = ch.codePointAt(0)
        const width = cp < 128 ? 1 : cp < 2048 ? 2 : cp < 65536 ? 3 : 4
        if (size + width > cap) {
          clipped = true
          break
        }
        size += width
        pending += ch
      }
    }
    function flush(final) {
      const limit = final && !clipped ? cap : streamingCap
      const buffer = new Uint8Array(limit - sent)
      const {read,written} = encoder.encodeInto(pending,buffer)
      const text = new TextDecoder('utf-8',{ignoreBOM:true}).decode(buffer.subarray(0,written))
      pending = pending.slice(read)
      sent += written
      if (text || (final && clipped)) {
        self.postMessage({ [name]: text + (final && clipped ? marker : '') })
        posts++
        last = Date.now()
      }
    }
    return {
      write(chunk) {
        if (clipped || !chunk.length) return
        const n = Math.min(chunk.length,cap - received)
        received += n
        append(decoder.decode(chunk.subarray(0,n),{stream:true}))
        if (n < chunk.length) clipped = true
        if (!posts || size - sent >= 512 || (posts < 40 && Date.now() - last >= 60)) flush(false)
      },
      finish() {
        if (!clipped) append(decoder.decode())
        flush(true)
      }
    }
  }

  function snapshot(files) {
    requireSpace(Array.isArray(files) && files.length <= 512)
    const fs = memoryFs()
    fs.mkdirSync(root)
    let remaining = MiB
    const dirs = new Set([root])
    const fixed = new Set([root])
    for (const item of files) {
      if (!item || typeof item.path !== 'string' || !item.path || item.path.length > 512 ||
          typeof item.dir !== 'boolean' || typeof item.content !== 'string') reject()
      const parts = item.path.split('/')
      if (parts.length > 16 || parts.some(x => !x || x === '.' || x === '..' ||
        /[\\\x00-\x1f\x7f]/.test(x) || /^(?:\.codex|\.ssh|\.git|\.env(?:\..*)?|auth\.json)$/i.test(x))) reject()
      let path = root
      if (!item.dir) parts.pop()
      for (const part of parts) {
        path += '/' + part
        if (dirs.has(path)) continue
        requireSpace(fixed.size < 1024)
        fs.mkdirSync(path)
        dirs.add(path)
        fixed.add(path)
      }
      if (item.dir) continue
      path = root + '/' + item.path
      requireSpace(item.content.length <= remaining)
      const content = encoder.encode(item.content)
      remaining -= content.length
      requireSpace(remaining >= 0)
      fs.createFileSync(path)
      fs.writeSync(path, content, 0)
      fixed.add(path)
    }
    return { fs, fixed }
  }

  // Only materialize new entries after a successful exit, never a live mount.
  // Walk breadth-first so every new parent is created before its children.
  function additions(fs, fixed) {
    const dirs = [root]
    const entries = []
    const decoder = new TextDecoder('utf-8', {fatal:true, ignoreBOM:true})
    let remaining = 65536
    for (const dir of dirs) {
      for (const name of fs.readdirSync(dir)) {
        const full = dir + '/' + name
        const stat = fs.statSync(full)
        const folder = isDir(stat.mode)
        if (folder) dirs.push(full)
        if (fixed.has(full)) continue
        const path = full.slice(root.length + 1)
        if (entries.length >= 16 || stat.size > 16384 || stat.size > remaining) {
          throw new ExportFailure('工作区每次最多新建 16 项，单文件限 16 KiB，合计限 64 KiB。')
        }
        if (!name || name.trim() !== name || name.startsWith('.') ||
            /[\\/:*?\x00-\x1f\x7f\ufffd\u202a-\u202e\u2066-\u2069]/.test(name) ||
            /auth\.json|credential|token|id_rsa|id_ed25519|\.pem|\.p12|\.key|password|cookie|secret/i.test(name) ||
            path.length > 512 || path.split('/').length > 16 ||
            encoder.encode(name).length > 255 || encoder.encode(path).length > 1024) reject()
        let content = ''
        if (!folder) {
          if ((stat.mode & 0o170000) !== S_IFREG || stat.nlink !== 1) reject()
          remaining -= stat.size
          const bytes = new Uint8Array(stat.size)
          fs.readSync(full, bytes, 0, stat.size)
          try {
            content = decoder.decode(bytes)
          } catch {
            throw new ExportFailure('仅能保存 UTF-8 文本。')
          }
          if (/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(content)) {
            throw new ExportFailure('文本含二进制控制字符。')
          }
        }
        entries.push({path, dir:folder, content})
      }
    }
    return entries
  }

  class Workspace extends WasiShim {
    constructor(options, fixed) {
      super(options)
      this.fixed = fixed
      this.writeBudget = 4 * MiB
      this.pipeBudget = 2 * MiB
      this.pipeChunks = 32768
      this.creations = 512
      this.devices.delete('/dev/host')
      this.devices.delete('/dev/hostreq')
    }
    resolve(fd, raw) {
      const path = super.resolve(fd, raw)
      if (path === '/dev/null') return path
      if (path !== root && !path.startsWith(root + '/')) reject()
      requireSpace(path.length <= 1024)
      return path
    }
    writeFd(fd, bytes) {
      const f = this.fds.get(fd)
      this.writeBudget -= bytes.length
      requireSpace(this.writeBudget >= 0)
      if (f && f.type === 'pipe') {
        this.pipeBudget -= bytes.length
        requireSpace(this.pipeBudget >= 0 && --this.pipeChunks >= 0)
      }
      if (f && f.type === 'file' && !f.device) {
        if (this.fixed.has(f.path)) reject()
        const start = f.append ? this.sizeOf(f) : this.pos(f).v
        requireSpace(Number.isSafeInteger(start) && start >= 0 && start + bytes.length <= MiB)
      }
      return super.writeFd(fd,bytes)
    }
    imports() {
      const imports = super.imports()
      const p = imports.wasi_snapshot_preview1
      // Enforce at WASI operations, after shell expansions and normalization.
      // A denied operation exits the VM even if the script would ignore errno.
      for (const key of ['path_unlink_file','path_remove_directory','path_link','path_symlink','path_rename']) {
        p[key] = reject
      }
      const open = p.path_open
      p.path_open = (...a) => {
        const path = this.resolve(a[0],this.str(a[2],a[3]))
        const writing = (a[4] & 9) || (a[5] & 64n) || (a[7] & 1)
        if (writing && this.fixed.has(path)) reject()
        // Existing scratch data cannot be truncated silently either.
        if ((a[4] & 8) && path !== '/dev/null' && this.statAt(path)) reject()
        if ((a[4] & 1) && !this.statAt(path)) requireSpace(--this.creations >= 0)
        return open(...a)
      }
      const touch = p.path_filestat_set_times
      p.path_filestat_set_times = (...a) => {
        if (this.fixed.has(this.resolve(a[0],this.str(a[2],a[3])))) reject()
        return touch(...a)
      }
      const mkdir = p.path_create_directory
      p.path_create_directory = (...a) => {
        requireSpace(--this.creations >= 0)
        return mkdir(...a)
      }
      const readdir = p.fd_readdir
      p.fd_readdir = (...a) => {
        // Descriptor 3 is the WASI preopen, not an authorized listing.
        if (this.fds.get(a[0])?.path === '/') reject()
        return readdir(...a)
      }
      for (const [table, name] of [[p,'path_open'],[imports.env,'__host_pipe'],
          [imports.env,'__host_dup'],[imports.env,'__host_dup2']]) {
        const original = table[name]
        table[name] = (...a) => {
          requireSpace(this.fds.size < 256 && this.pipes.length < 4096)
          return original(...a)
        }
      }
      return imports
    }
  }

  self.onmessage = ({data}) => {
    self.onmessage = null
    const out = channel('out'), err = channel('err')
    let code = 0
    let created = []
    try {
      const { script, wasm, files } = data
      if (typeof script !== 'string' || !script.trim() || script.includes('\0')) reject()
      requireSpace(script.length <= 8192)
      const {fs,fixed} = snapshot(files)
      const guest = new Workspace({
        args: ['busybox','sh','-c','cd /workspace || exit 125\n' + script],
        env: {HOME:root, PATH:root, TMPDIR:root, LANG:'C.UTF-8'},
        input: {read:()=>new Uint8Array(0),pollReadable:()=>true,closed:()=>true},
        fs, stdout:out.write, stderr:err.write
      },fixed)
      const instance = new WebAssembly.Instance(boundedModule(wasm), guest.imports())
      guest.bindMemory(instance.exports.memory)
      try {
        instance.exports._start()
      } catch (e) {
        if (!(e instanceof WasiExit)) throw e
        code = e.code & 255
      }
      if (code === 0) created = additions(fs, fixed)
    } catch (e) {
      code = e instanceof Blocked ? 126 : 125
      let message = 'Shell 虚拟机启动失败或异常退出。'
      if (e instanceof Blocked) message = '已拦截越界访问、受限路径、删除、链接或改写原文件。请走 files 单项审批，禁止批量删除。'
      if (e instanceof Limit) message = 'Shell 资源超限，已停止。'
      if (e instanceof ExportFailure) message = '未写入工作区。' + e.message
      err.write(encoder.encode(message + '\n'))
    }
    out.finish()
    err.finish()
    self.postMessage({code,created})
  }
})()
