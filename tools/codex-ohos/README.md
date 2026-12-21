# Codex 子进程的 OHOS 适配

补丁对应 [openai/codex 的 6d54857](https://github.com/openai/codex/tree/6d5485746bb95778e985fd7045971805cf0fa73e)，目标为 `aarch64-unknown-linux-ohos`。请在该版本的独立源码目录和开发分支上应用一次。保留上游 Apache-2.0 许可和版权声明。

`posix_child.rs` 在 Linux 上编译，但原先只对 GNU 和 musl 定义了 `addchdir`。OHOS 的 Rust 环境标识为 `ohos`。补丁让它使用已有的 GNU 运行时检测。若 libc 没有 `posix_spawn_file_actions_addchdir_np`，原生尝试返回 `Ok(None)`，由 `child_command.rs` 通过原 Tokio 命令启动子进程，保留其工作目录和进程管理设置。

从 Swai 根目录运行以下 PowerShell 命令，`$CodexSource` 指向上述版本的干净源码目录。

```powershell
$patch = (Resolve-Path 'tools/codex-ohos/0001-pty-ohos-addchdir.patch').Path
git -C $CodexSource apply --check $patch
if ($LASTEXITCODE -eq 0) { git -C $CodexSource apply $patch }
```

在已配好 DevEco Native Clang、OHOS sysroot、CMake 和目标 OpenSSL 静态库的环境中，从 Codex 的 `codex-rs` 目录运行以下命令。

```powershell
cargo build --locked --target aarch64-unknown-linux-ohos -p codex-cli --bin codex -j 4
```

可用 SDK 的 `llvm-nm -u` 检查目标 `libcodex_utils_pty-*.rlib`，应引用 `dlsym`，不应直接依赖 `posix_spawn_file_actions_addchdir_np`。仍需在手机沙箱验证子进程能启动并使用指定的工作目录。

## nix 0.29.0 的 OHOS 长度类型

`0002-nix-0.29.0-ohos-cmsg.patch` 仅调整 `src/sys/socket/mod.rs` 中两个互补的平台条件。OHOS 复用 `libc::c_uint` 分支。其他平台沿用原条件，不新增类型转换。

请先按 Codex 锁文件校验 crates.io 的 nix 0.29.0 源码包，SHA-256 为 `71e2746dc3a24dd78b3cfcb7be93368c6de9963d30f43a6a73998a9cf4b17b46`。将补丁应用到单独解包的 nix 0.29.0 根目录，保留 LICENSE。不要直接编辑 Cargo 缓存。

在已应用子进程补丁的独立 Codex 构建副本中，用 Cargo 的 `patch.crates-io.nix.path` 指向该目录。核对构建副本的 Cargo.lock 只改变 nix 0.29.0 的来源，其他版本保持不变。以下是本次编译命令，需在副本的锁文件已适配本地路径后运行。

```powershell
$cfg = 'patch.crates-io.nix.path="D:/projects/swai-ohos-probe/nix-0.29.0"'
cargo build --locked --offline --config $cfg --target aarch64-unknown-linux-ohos -p codex-cli --bin codex -j 4
```

本地路径依赖仍启用 `#![deny(unused)]`。在同一 nix 0.29.0 源码目录依次应用 0002 和 `0003-nix-0.29.0-ohos-getcstring.patch` 后再编译。0003 仅在 OHOS 排除只有 Apple 平台使用的 `GetCString`、对应实现和专用导入。已生成 OHOS 目标库。
