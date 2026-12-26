# Codex 的 OHOS 进程内适配

**v0.9.0 构建前请先[准备隔离 Shell](ash/README.md)**，设置 WASI_SH_DIR 后再执行 New-Probe.ps1。后文旧版本小节保留当时的构建和验证记录。当前功能与限制见[对照表](FEATURES.md)。

- Codex 优先在后台依次调用 terminal、files、calendar。每轮最多 8 步或 5 分钟。终端回传两路各 8 KiB 以内的输出、退出码和截断标志。错误可以反馈给下一步。超时、越界或连续两次失败只允许总结。每次成功运行可排他保存小型新文本和目录。已有文件用 files 逐项审批后操作。
- 选择器授权范围只对 files 生效。重启后默认回到沙箱，用户点「使用授权目录」才在有效授权内继续。日历、外部目录、删除和覆盖都要核准。删除限单个文件，仅移到同级隐藏备份目录。
- 跨应用操作留在独立 UI 面板。可以暂存 8 条待办。空闲时逐项发起并批准，用户自己切换目标，前台包名不符就停。应用不会抢前台。
- DSH 仍用包内 Node 和原有 HOME。启动时把适配插件装入版本化运行时，工具使用独立的匿名套接字。工具调用需留在 DSH 页面批准，离开后旧请求失效。DSH 的工作区为 dsh-workspace/workspace，不能借用 Codex 的选择器授权。不同引擎仍在同一应用进程，任意第三方 Node 插件不在 WASI 隔离范围内。
- 额度面板只展示官方返回的数据。自动翻译仅处理公开摘要及已回传的工具片段，可展开原文，最多另用一次订阅请求。不要在工具中放入凭据。

本机测试使用 Node 26。设置 SWAI_DSH_RUNTIME 指向打包前的 mobile 目录，里面应含 node_modules。运行 test-terminal-chat.mjs、test-ash.mjs、test-dsh-bridge.mjs、test-local-tools.mjs、test-ui-actions.mjs 和 test-ui-node.mjs。模拟模型和设备接口的测试不能证明真机联网或数据持久化成功。

补丁对应 [openai/codex 的 6d54857](https://github.com/openai/codex/tree/6d5485746bb95778e985fd7045971805cf0fa73e)，目标为 `aarch64-unknown-linux-ohos`。请在该版本的独立源码目录和开发分支上应用一次。保留上游 Apache-2.0 许可和版权声明。

`posix_child.rs` 在 Linux 上编译，但原先只对 GNU 和 musl 定义了 `addchdir`。OHOS 的 Rust 环境标识为 `ohos`。补丁让它使用已有的 GNU 运行时检测。若 libc 没有 `posix_spawn_file_actions_addchdir_np`，原生尝试返回 `Ok(None)`，由 `child_command.rs` 通过原 Tokio 命令启动子进程，保留其工作目录和进程管理设置。

从 Swai 根目录运行以下 PowerShell 命令，`$CodexSource` 指向上述版本的干净源码目录。

```powershell
$patch = (Resolve-Path 'tools/codex-ohos/0001-pty-ohos-addchdir.patch').Path
git -C $CodexSource apply --check $patch
if ($LASTEXITCODE -eq 0) { git -C $CodexSource apply $patch }
```

## 共享库入口

在 Swai 根目录给同一 Codex 构建副本添加仅在 OHOS 编译的模块。原有 Codex 登录、HTTP 客户端及 TLS 实现保持原样。

```powershell
$patch = (Resolve-Path 'tools/codex-ohos/0005-codex-ohos-library.patch').Path
git -C $CodexSource apply --check $patch
if ($LASTEXITCODE -ne 0) { throw 'Check Codex revision or existing patch' }
git -C $CodexSource apply $patch
if ($LASTEXITCODE -ne 0) { throw 'Patch failed' }
[IO.File]::Copy((Resolve-Path 'tools/codex-ohos/swai_ohos.rs').Path, (Join-Path $CodexSource 'codex-rs/cli/src/swai_ohos.rs'), $false)
$turnPatch = (Resolve-Path 'tools/codex-ohos/0006-ohos-turn.patch').Path
git -C $CodexSource apply --check $turnPatch
if ($LASTEXITCODE -ne 0) { throw 'Check Codex revision or existing turn patch' }
git -C $CodexSource apply $turnPatch
if ($LASTEXITCODE -ne 0) { throw 'Turn patch failed' }
[IO.File]::Copy((Resolve-Path 'tools/codex-ohos/swai_turn.rs').Path, (Join-Path $CodexSource 'codex-rs/core/src/swai_turn.rs'), $false)
```

先完成下方两版 nix 的适配，配置 DevEco Native Clang、OHOS sysroot、CMake 和目标 OpenSSL 静态库。从 Codex 的 `codex-rs` 目录使用下方 Cargo 配置构建。

```powershell
cargo rustc --locked --offline --config $ConfigPath --target aarch64-unknown-linux-ohos -p codex-cli --lib --crate-type cdylib -j 4 -- -C link-arg=-Wl,-soname,libcodex_ohos.so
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

从 Swai 仓库根目录运行。将 `$Binary` 指向已交叉编译的 `libcodex_cli.so`，`$NativeSdk` 指向 SDK 的 openharmony/native，`$Destination` 使用仓库外尚不存在的绝对路径。脚本使用上游图标，将许可证和 NOTICE 加入包内，另存去符号的共享库。先按下方 0.4.0 步骤准备 $DshPrepared。

```powershell
.\tools\codex-ohos\New-Probe.ps1 -CodexRoot $CodexSource -Binary $Binary -NativeSdk $NativeSdk -DshPrepared $DshPrepared -Destination $Destination
Set-Location -LiteralPath $Destination
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon
```

独立包名为 `com.gzy1298.swaicodexprobe`。只在外部项目内由本人配置调试签名。确认包内 `libs/arm64-v8a/libcodex_ohos.so` 与去符号后的库 SHA-256 一致。旧版独立可执行文件不应进入新包。

1. 「验证本地核心」经 NAPI 后台线程加载共享库，调用 Codex 的消息处理、启动配置和构建信息接口。将界面上的 PID 和 hdc shell pidof com.gzy1298.swaicodexprobe 对照。
2. 「检查官方连接」使用系统 CA 目录，在 Codex 官方登录站点执行无凭据的 HTTPS HEAD 检查。HTTP 状态只反映该次请求，不代表登录成功。
3. 仅本人点击「获取官方设备码」。官方 codex-login 管理请求、轮询和凭据存储，目录为应用私有 files/.codex。设备码只显示在手机界面，等待授权期间禁止截屏、抓取界面树或转录设备码。应用不得把授权材料、原始错误或登录响应写入日志。

日志只记录动作类别与开始、结束、停止。紧急停止请求取消当前异步任务。初次登录时请先展开「登录与诊断」。

### 设备码诊断（0.2.2）

「检查官方连接」使用登录页 HEAD，不带账号凭据。即使返回 403，也只说明该网页请求遭拒。若响应明确带有 Cloudflare 的 challenge 标记，界面将单列提示。TLS 握手成功后仍允许用户亲自发起设备授权。

「获取官方设备码」调用官方 `codex_login::request_device_code` 一次。OHOS 适配层只从其固定格式错误中读取三位 HTTP 状态码，或显示超时、连接、数据格式等类别。界面不展示原始错误、响应体或请求头。申请成功后仅在手机显示官方验证地址和一次性设备码，由本人完成登录。授权轮询期间的 403 或 404 由官方库按等待状态处理，不能当作申请失败。

排查时只反馈两项状态和是否有网页验证提示。不要发送设备码、含码截图或凭据。未确认失败阶段前保持同一网络条件。

### 单轮对话与只读 files（0.3.0）

共享库及 NAPI 参数同时更新，必须成对打包。沿用原包名和签名，使用 hdc install -r 覆盖安装。无需手动迁移凭据。

1. 点击「发送消息」，核对弹窗文字后本人确认。看到「Codex 回复」与模型文本，才说明已验证官方订阅对话。普通消息没有工具权限。
2. 点击「请 Codex 列出应用下载目录」，核对固定请求后确认。此请求只声明无参数的 files。必须收到单次合法函数调用和流完成事件才会进入 ArkTS。纯文本回复不会触发工具。
3. 若系统提示，请本人确认访问应用下载目录。沿用 Swai PublicFileTool 的 CoreFileKit DOWNLOAD 逻辑，不执行可写探测。只显示前 50 项或目录为空，不递归，不把结果发回模型。工具开始、结果类别与停止记录在沙箱 probe.log，不含文件名、消息或凭据。
4. 紧急停止会取消等待，已发送的消息不能撤回。系统选择器可手动返回，迟到结果会丢弃。

0.3.0 是单独的 Codex 验证包。下方的 0.4.0 沿用它的包名和签名。

### 同包切换（0.4.0）

构建使用本目录下的 probe 工程和仓库原有的 dsh_host.cpp、dsh_host.h、dsh_state.h。主工程保留完整 Swai。双引擎包只声明 INTERNET，默认进入 Codex，首次点「切换到 DSH」才解压并启动 Node。返回 Codex 后保留 DSH 进程内会话，不会反复启动 Node。点「全部停止」结束本应用的进程。切换不会撤回已发出的请求。

- 两个引擎共用应用沙箱，DSH 使用独立的 dsh-workspace，Codex 的登录状态由官方库管理。不同目录不提供操作系统级隔离。不要给 DSH 配置可读取应用私有目录的插件。
- 仅把 DSH 的浏览器启动适配到进程内匿名套接字和隐私 WebView，从 0.4.1 起由 DSH 使用 --port 0 在 127.0.0.1 绑定系统分配的空闲端口，WebView 主页面只允许本次启动的同一来源。关掉入口网址打印，不使用原 AgentWorkspace 的认证跳过补丁。禁止抓取 WebView 地址、登录页或设备码。
- 已保留原 DSH 运行时和网页。双引擎包拒绝 DSH 发往 Swai 原生工具桥的请求并记录拒绝事件。Codex 只开放经弹窗确认的单轮对话和只读 files。DSH 模型账号、其他工具和跨应用能力不在本次验收范围内。

使用新的仓库外目录作为 $DshPrepared。根据 deps.json 下载并核对 libnode 的压缩包与解包后的 libnode.so 两个 SHA-256。把 libnode.so 放入 $DshPrepared。仅在获得安装许可后在两个空子目录中准备项目依赖。runtime 的 package.json 依赖为 @deepseek-ai/dsh 0.3.0-rc.4、debug 4.4.3、ms 2.1.3、zod 4.6.6，genui 依赖为 @changfenhuang/dsh-genui 0.18.0。在两个目录分别运行 npm install --no-audit --no-fund --ignore-scripts --omit=optional --install-strategy=hoisted --no-bin-links，genui 追加 --legacy-peer-deps。保留各自锁文件。

从仓库根目录执行下列两步，再运行上文 New-Probe.ps1。仅使用 --prepared，原默认脚本含递归清理。此路径保留输入和暂存目录，跳过在电脑执行 DSH 插件的预打包优化。

```powershell
node tools/build_dsh_runtime.mjs --prepared $DshPrepared
if ($LASTEXITCODE) { throw 'DSH staging failed' }
.\tools\codex-ohos\New-DshArchive.ps1 -Prepared $DshPrepared
```

真机验收使用相同签名和 hdc install -r。确认 Codex → DSH 首页 → 返回 Codex，再由本人确认发送一条测试消息。若出现登录要求、超时或白屏，只记录步骤与错误类别。

### 里程碑 1 真机验收通过

验收版本为 v0.4.1（versionCode 8），代码提交 8a5b1e3。用户在 Mate 80 Pro 上确认以下结果。

- v0.2.2 通过 Codex 官方设备码完成订阅登录。
- v0.3.0 收到中文回复，模型调用只读 files，应用下载目录显示为空，符合预期。
- v0.4.1 覆盖安装后可进入同包 DSH 首页。返回 Codex 无需重新登录，发送消息后收到中文回复。

本次 DSH 验收覆盖首页和双向切换。DSH 模型对话及原生工具没有纳入此次验证。里程碑 2 等待用户确认。

### 里程碑 2 · UI 工具真机验证（0.5.0）

构建仍使用 New-Probe.ps1。它通过 Copy-UiHost.ps1 复用 Swai 的 DeviceSession、HDC 客户端和 UiLayoutParser。仅允许填入本机无线调试端口，不需要把 IP 或配对码发给任何人。系统的调试许可由机主本人确认。USB 安装成功不能证明无线调试已经授权。

1. 在系统开发者选项中打开无线调试。预先打开一个不含私人信息的应用，再切回 Swai。
2. 展开「UI 工具 · 本机无线调试」，填写端口并点「连接」。确认系统授权，等待连接成功。
3. 核对目标包名。默认是华为计算器 com.huawei.hmos.calculator。填写单步指令，点「请 Codex 调用 UI」。第一次弹窗批准向官方模型发送目标包名和该条指令，第二次核对目标应用和本次动作。点击「仅此次」后在 6 秒内手动切换至目标全屏应用。回到 Swai 查看结果。
4. 在无敏感信息的界面分别验证控件树和截图。再使用树中的物理坐标验证点击与滑动，输入仅在已聚焦的普通测试文本框使用。不要在认证、支付、聊天、隐私或删除确认页面测试。另测一次拒绝、停止和目标不一致。工具返回成功只表示指令已提交，操作效果需由机主确认。
5. 采集文件用独立名称保存在手机 /data/local/tmp，不自动清理，不会发回模型。截图包含整个屏幕与可能的通知。沙箱 probe.log 只记时间、动作和状态，不含坐标、输入、页面或登录材料。紧急停止会中断等待并请求终止当前通道，已经发出的手势无法撤回。

此版本不开放任意 shell、批处理、日历、文件写入或删除。UI 真机验收通过后再继续后续功能。

### v0.5.1 采集超时复测

分别发送「请读取控件树」和「请截取当前屏幕」。两次审批核对同一包名。切换后保持计算器全屏，先等 20 秒再返回，若提示采集后前台不一致，请延长停留时间。控件树应显示节点数量与摘要，截图应显示图片。

UI 总时限 330 秒。采集限时 90 秒，文件回传限时 120 秒，后台接收和解析分别限时 30 秒和 45 秒。模型请求单独计时。点「查看 UI 诊断」刷新，按请求序号、相对毫秒、阶段和结果定位失败。反馈只需最后几条阶段记录，请勿附带屏幕内容或凭据。
### v0.5.2 单次后台传输

仅在「仅此次」后为本机无线调试指令及结果申请 dataTransfer 长时任务。首次请允许通知，等倒计时出现再切到计算器。系统拒绝申请时不会执行操作。保持目标全屏，等传输通知结束再返回查看结果。诊断应依次出现「后台传输 已获准」、前台核对、采集、回传和「后台传输 已释放」。传输结束即释放，解析与预览无需保活。另测一次倒计时内紧急停止，检查通知消失与释放记录。若两次释放均失败，请从系统结束 Swai 并报告。

设置中搜索「应用启动管理」，如可用，将 Swai 改为手动管理，允许后台活动，自启动按需选择。搜索「电池优化」，如可用，在所有应用中将 Swai 设为不允许优化。这些系统设置持续有效，可在验收后恢复。无需定位、模拟下载或常驻服务。没有对应选项时先按默认设置验证。

### v0.5.3 文字点击与手机保活

见 [功能核对清单](FEATURES.md)。当前版本覆盖前两版关于模式与数据范围的说明。保活默认模拟定位，使用真实低功耗定位监听，回调丢弃位置。模拟下载更新保活通知，无文件下载。关闭模式不申请保活。选择会在本机保存，任务完成、紧急停止或超时即释放。

预先打开全屏计算器，在 Swai 的 UI 工具中连接本机无线调试，目标填写 com.huawei.hmos.calculator，直接输入「点9」。批准发送包名和指令，再核对「9」的读取、匹配摘要回传与单次点击审批。按系统提示本人授权，看到倒计时后在 6 秒内切回计算器。等待按键生效再返回 Swai。可改用模拟下载验证无定位路径。使用无敏感信息的界面，采集文件保留在手机 /data/local/tmp。

仅文字点击回传匹配的按钮文字、包名和中心点。普通读树或截图不发送界面内容。完整树在手机上匹配，模型只能确认相同文字。第二次读取时校验包名、窗口、文字、唯一性和中心点，随后在本机执行一次点击。操作分阶段记录，模型回喂限时 120 秒，节点匹配 45 秒，整次操作在倒计时后限时 330 秒。请核对实际计算器结果，系统接收手势不等于生效。

在仓库根目录用 Node 24+ 执行 node tools/codex-ohos/test-ui-node.mjs 可离线验证节点匹配、回喂与复核。

### v0.5.3 跨应用回归

Mate 80 Pro 机主已验证从 Swai 对计算器执行「点9」，自动定位中心点并点击成功。以下测试需使用手机本人逐次批准的 UI 流程。物理坐标适用于本次 1280 × 2832 竖屏全屏环境。

1. 在设置首页测试，目标包名 com.huawei.hmos.settings。请求「从 (640,1900) 滑到 (640,850)」，核对两次弹窗，在倒计时内切回目标。以列表内容上移为通过条件。
2. 手动聚焦设置搜索框，确认空白。回 Swai 请求「仅在已聚焦的搜索框输入 Swai729，不回车，不发送」。核对文字后批准，在倒计时内切回搜索框。仅当文字准确出现且没有自动提交才算通过。请勿使用账号、聊天或支付页面。
3. 失败时仅反馈动作、阶段、耗时和错误码。不要提供搜索历史或完整页面。若前台与审批包名不一致，应停止执行。

仓库根目录执行 node tools/codex-ohos/test-ui-actions.mjs，离线核查两个动作的审批和参数传递。此测试模拟原生接口，无法证明实际触摸和输入生效。

### v0.6.0 日历、真实文件和沙箱终端

机主决定 UI 阶段验收通过。滑动与输入仅有离线测试。展开「日历 · 文件 · 工作区终端」使用新功能。

- 日历与文件指令由嵌入式 Codex 解析。先核对待发送文字，再核对单次操作。标题、时间、路径和内容以第二次审批为准，查询结果和文件内容只在本机展示。默认日历使用普通 READ_CALENDAR、WRITE_CALENDAR，不保证能看到其他应用创建的日程。创建成功显示日程编号。
- files 默认使用沙箱 workspace。选择一个专用文档目录后申请持久读写授权，保存本地 URI，再次使用前检查并激活。授权失败时会提示临时状态。可解除关联。一次列前 100 项，文本读取上限 64 KiB，新建只接受单个文件且拒绝覆盖。隐藏路径、凭据名、通配符、父目录及符号链接受限。不提供删除。调试读取默认关闭，开启后只在已持久授权的公共目录直接读取失败时尝试根目录下的单个文本文件，需要已有回环连接和逐次批准。
- 本机终端使用后台线程和任务期保活。仅提供 pwd、ls、cat、echo、sleep、mkdir、touch 和 write 内建命令，无系统 shell、网络、管道或程序执行。每次最多 12 行、一次新建，轮询间隔 120 毫秒，支持紧急停止。已提交的系统写入不能撤销。终端不经过模型。
- 测试用 Node 24+ 在仓库根目录运行 node tools/codex-ohos/test-local-tools.mjs。系统日历、选择器及后台效果需要机主在手机上验证。

### v0.6.1 主聊天自主调用终端与文件

直接在主聊天框发送「显示工作区路径，等两秒，再列出文件」。确认发送后，预期看到「工作区终端 · 自动只读」、工作区路径、目录内容和「执行结束」。首次保活可能需要本人批准系统权限。看到「正在运行」即可切后台。可用「输出开始，等待十秒，再输出结束」测试紧急停止。

- 主聊天支持直接回答或一次结构化的 terminal / files 调用。terminal 可在一轮内执行最多 12 行内建命令。结果只在手机展示，不自动发回模型。普通回复文本不会被解释成命令。UI 仍需本人从独立入口发起。
- 终端只使用应用沙箱 workspace。沙箱只读自动运行，涉及新建需批准整组命令，最多一项新建。禁止覆盖、删除、外部程序和任意 Shell。files 使用界面显示的目录，新建和访问外部授权目录均须另行批准。手动命令入口仍逐次审批。
- ArkTS 和原生层在执行前分别校验整组命令，日志只记录时间、工具、允许的操作名和状态。停止会中断等待并阻止余下命令，已经提交的写入无法撤回。
- 在仓库根目录执行 node tools/codex-ohos/test-terminal-chat.mjs，使用替身接口验证分流、权限、输出和停止。另有 test-local-tools.mjs、test-ui-actions.mjs 和 test-ui-node.mjs 覆盖已有流程。
