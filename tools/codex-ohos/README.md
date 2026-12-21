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
