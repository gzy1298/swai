# Swai 离线 Shell

## 选择依据

- 工作目录只决定相对路径的起点。同 UID 的宿主 Shell 即使清空环境，仍可能访问应用数据、继承的文件描述符和网络。应用的登录目录与 workspace 在同一应用沙箱内。禁止把执行字符串交给应用里的 Node、调试 shell 或 UI 桥。
- [HarmonyOS Native 子进程](https://developer.huawei.com/consumer/cn/doc/harmonyOS-references/capi-native-child-process-h/) 有独立 UID 和沙箱、网络隔离配置。Mate 80 Pro API 26 签名应用内实测两项设置都返回 0，StartNativeChildProcessWithConfigs 返回 16010004。直接 posix_spawn /system/bin/sh 执行固定算术检查返回 EACCES (13)。因此未启用该路径。
- 采用 [wasi-sh 0.11.0](https://github.com/alganet/wasi-sh) 的 BusyBox ash。每个脚本使用独立 Web Worker、WASM 实例、内存文件系统和固定环境。ArkWeb 只加载包内页面，无网络、文件访问、JS 代理、宿主命令、持久存储及 DSH 控制器。脚本作为数据传入。权限检查发生在路径展开之后的 WASI 操作层。没有宿主路径挂载或宿主文件描述符。沙箱依赖 ArkWeb 和 WebAssembly 的实现，不抵御底层运行时漏洞。
- 运行的是可编程的 ash，包含变量、循环、条件、重定向、管道、函数、命令替换及编入的 applet。没有执行任意原生二进制的能力，不提供 Bash 专有语法、作业控制、外部进程或网络。管道按顺序缓冲，不能依赖无限生产者或完整的 fork 语义。脚本后台运行由应用负责。用 command -v 检查具体命令可用性。

## 文件与执行边界

每次运行按原生逐段 O_NOFOLLOW 接口读取应用 workspace。已有文件以只读文本快照提供。跳过隐藏路径、受限名称、敏感内容、链接、非普通文件、过大或不可读文件。每目录最多 100 项，最多检查 256 项，深度 16，单文件 64 KiB，合计最多 196608 个 UTF-16 单元。文件过多时快照不完整。请勿把私密数据放入工作区。

脚本退出码为 0 时，应用校验全部新增内容，再用后台任务按父目录优先的顺序逐项保存。每次最多新建 16 项，限目录及 UTF-8 文本，单文件 16 KiB，合计 64 KiB。任一校验失败，整组取消。原生层通过 mkdirat 和 O_EXCL 排他新建，保存出现同名冲突或存储错误时报告失败和已保存数量。急停会中止后续保存，已提交的文件保留。

越界、删除、链接、重命名和改写快照在虚拟机内拒绝，退出码 126，随后只允许总结。访问已授权的外部目录需要使用 files，由用户逐次核对。覆盖或删除限用户明确要求的一个文件，先移动至同级备份目录。拒绝后停止，不会将指令转发给 DSH。

每次最多 8192 个 UTF-16 单元，执行超时 25 秒，外层轮询另有 30 秒看门狗。线性内存上限 16 MiB，单个临时文件最多 1 MiB，管道累计 2 MiB，累计写入预算 4 MiB。脚本的 stdout 与 stderr 各最多 8192 字节，连同退出码和截断标志回喂。停止会撤销当前任务并终止 Worker。单轮最多 8 次工具调用、5 分钟，连续失败两次后只总结。模型只收到本轮获准的结果片段。日志只记录工具和状态。

## 可复现构建

使用 Node 26。下面的步骤只在新的本地目录下载校验后的项目依赖，不执行 npm 安装脚本。先在仓库根目录运行，然后沿用上级 README 的 New-Probe.ps1 和签名流程。

```powershell
$stage = Join-Path $env:TEMP ("swai-ash-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $stage | Out-Null
$tgz = Join-Path $stage 'wasi-sh.tgz'
Invoke-WebRequest 'https://registry.npmjs.org/wasi-sh/-/wasi-sh-0.11.0.tgz' -OutFile $tgz
$digest = [Convert]::ToBase64String([Security.Cryptography.SHA512]::Create().ComputeHash([IO.File]::ReadAllBytes($tgz)))
if ($digest -cne '2RDu27UZaT0wVj+2bNZ7C6I4gdyUvORMfL/fy9VkGRR/DvVx4dx40lpgRCZCQk0u+8wTKzJh6C/chPxZNfToZQ==') { throw 'wasi-sh integrity' }
tar -xf $tgz -C $stage
$env:WASI_SH_DIR = Join-Path $stage 'package'
node tools/codex-ohos/test-ash.mjs
node tools/codex-ohos/test-terminal-chat.mjs
```

已有独立签名工程还要同步模板并生成资源。执行 `node tools/codex-ohos/ash/bundle.mjs $env:WASI_SH_DIR "$Destination/entry/src/main/resources/rawfile/ash.html"`。生成器单独校验每个输入文件。测试要求支持标准 WebAssembly 异常处理，部分 Node 24 环境需要 --experimental-wasm-exnref。

## 第三方许可

仓库保留 Swai 的 Apache-2.0 许可。构建时加载的 wasi-sh JS 采用 ISC 许可，独立 BusyBox WASM 采用 GPL-2.0。两份许可原文嵌入 ash.html。仓库不分发第三方二进制。依赖包内 build/ 含上游构建脚本、源码包校验和、配置和补丁。worker.js 仅在实例化前给 WASM 内存定义加上上限。如再分发包含 BusyBox 的安装包，请一并提供完整的对应源码、配置、补丁与构建脚本。
