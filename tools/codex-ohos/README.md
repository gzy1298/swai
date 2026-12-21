# Codex 子进程的 OHOS 适配

补丁对应 [openai/codex 的 6d54857](https://github.com/openai/codex/tree/6d5485746bb95778e985fd7045971805cf0fa73e)，目标为 `aarch64-unknown-linux-ohos`。请在该版本的独立源码目录和开发分支上应用一次。保留上游 Apache-2.0 许可和版权声明。

`posix_child.rs` 在 Linux 上编译，但原先只对 GNU 和 musl 定义了 `addchdir`。OHOS 的 Rust 环境标识为 `ohos`。补丁让它使用已有的 GNU 运行时检测。若 libc 没有 `posix_spawn_file_actions_addchdir_np`，原生尝试返回 `Ok(None)`，由 `child_command.rs` 通过原 Tokio 命令启动子进程，保留其工作目录和进程管理设置。

从 Swai 根目录运行以下 PowerShell 命令，`$CodexSource` 指向上述版本的干净源码目录。

```powershell
$patch = (Resolve-Path 'tools/codex-ohos/0001-pty-ohos-addchdir.patch').Path
git -C $CodexSource apply --check $patch
if ($LASTEXITCODE -eq 0) { git -C $CodexSource apply $patch }
```

先完成下方两版 nix 的适配，配置 DevEco Native Clang、OHOS sysroot、CMake 和目标 OpenSSL 静态库。从 Codex 的 `codex-rs` 目录使用下方 Cargo 配置构建。

```powershell
cargo build --locked --offline --config $ConfigPath --target aarch64-unknown-linux-ohos -p codex-cli --bin codex -j 4
```

可用 SDK 的 `llvm-nm -u` 检查目标 `libcodex_utils_pty-*.rlib`，应引用 `dlsym`，不应直接依赖 `posix_spawn_file_actions_addchdir_np`。仍需在手机沙箱验证子进程能启动并使用指定的工作目录。

## nix 0.29.0 的 OHOS 长度类型

`0002-nix-0.29.0-ohos-cmsg.patch` 仅调整 `src/sys/socket/mod.rs` 中两个互补的平台条件。OHOS 复用 `libc::c_uint` 分支。其他平台沿用原条件，不新增类型转换。

请先按 Codex 锁文件校验 crates.io 的 nix 0.29.0 源码包，SHA-256 为 `71e2746dc3a24dd78b3cfcb7be93368c6de9963d30f43a6a73998a9cf4b17b46`。将补丁应用到单独解包的 nix 0.29.0 根目录，保留 LICENSE。不要直接编辑 Cargo 缓存。

本地路径依赖仍启用 `#![deny(unused)]`。在同一 nix 0.29.0 源码目录依次应用 0002 和 `0003-nix-0.29.0-ohos-getcstring.patch` 后再编译。0003 仅在 OHOS 排除只有 Apple 平台使用的 `GetCString`、对应实现和专用导入。已生成 OHOS 目标库。

## nix 0.28.0 的 OHOS ioctl 参数

rustyline 14.0.0 使用 nix 0.28.0。校验该版本的源码包 SHA-256 为 `ab2156c4fce2f8df6c499cc1c763e4394b7482525bf2a9701c9d79d215f519e4`，单独解包并应用 `0004-nix-0.28.0-ohos-ioctl.patch`。OHOS 与 musl 共用原有的 `c_int` 请求类型。

在独立构建副本外保存以下 TOML，将路径替换为本机的两份源码目录，令 `$ConfigPath` 指向该文件。

```toml
[patch.crates-io]
nix = { path = "D:/projects/swai-ohos-probe/nix-0.29.0" }
nix028 = { package = "nix", path = "D:/projects/swai-ohos-probe/nix-0.28.0" }
```

首次在构建副本中省略 `--locked` 以记录本地来源，检查锁文件仅少了这两个包原来的 source 和 checksum 四行。后续使用 `--locked`。离线构建需要本地已有依赖缓存。不要改注册表缓存或原始工作树的锁文件。

## 手机执行验证

从 Swai 仓库根目录运行。将 `$Binary` 指向已交叉编译的 codex，`$NativeSdk` 指向 SDK 的 openharmony/native，`$Destination` 使用仓库外尚不存在的绝对路径。脚本使用上游图标，将许可证和 NOTICE 加入包内，另存去符号的可执行文件。

```powershell
.\tools\codex-ohos\New-Probe.ps1 -CodexRoot $CodexSource -Binary $Binary -NativeSdk $NativeSdk -Destination $Destination
Set-Location -LiteralPath $Destination
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon
```

独立包名为 `com.gzy1298.swaicodexprobe`。只在外部项目内由本人配置调试签名。检查 HAP 中的 `libs/arm64-v8a/libcodex.so` 与打包前文件的 SHA-256 一致。该文件是 PIE 可执行文件，名称用于放进原生库目录。此探针不请求网络权限，只允许在应用进程内通过 posix_spawn 启动固定的 `codex --version` 子进程。界面可停止，20 秒超时，沙箱 files/probe.log 仅记录时间、固定动作、状态和数字版本。须真机运行后才能判断沙箱是否允许执行。
