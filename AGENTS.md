# Swai Codex 手机本地版

- 只在 gzy1298/swai 的 codex-local 分支提交推送，禁止直接修改 main。保留 Apache-2.0 LICENSE 和全部版权声明。
- 在本机编译、签名和使用 hdc。云端 Codex 仅做 PR 审查。目标为 Mate 80 Pro、HarmonyOS 7.0、arm64。HAP 内运行官方 Codex 核心，OpenAI 云端推理。保留可切换 DSH。
- 仅允许官方 Codex 客户端自身 OAuth 或设备码登录。禁止抽取、复制、转发令牌、反代订阅或绕过登录。认证材料只留 App 沙箱，不打印、不记日志、不提交。用户本人登录、确认设备码、办理调试证书，遇到这些步骤停下说明操作。
- 沿用 Hiddify，不修改 DNS 或代理。缺工具先报告，安装须用户确认。
- 删除、发送、付款等危险操作必须弹窗审批。所有工具调用写本地脱敏日志，提供紧急停止入口。
- 禁止批量、递归、通配符删除，包括脚本间接清理和构建产物。优先备份移动。确需删除先检查 git status，保护未提交改动，列出完整路径和理由，逐项获批后逐个处理。不确定就停止询问。
- 里程碑 1 依次实测手机沙箱执行、设备码登录、对话，再接入 files 并真机验证。同类依赖的平台判断、类型分支、缺失函数兼容和未使用代码排除可自主处理。仅改平台适配层，保留严格检查、官方登录和 TLS 校验。每解决一项在结果文件记一行证据。需要改架构、安装新软件或同一问题两轮未解决时停下报告并写 NEED_ASTRAULTRA。只有实测证明不可行且用户确认后才可改走电脑 app-server。里程碑 2 需另行确认。
- 每步用中文简报结果、证据和用户待办。每个里程碑更新 D:\muse-test\swai-codex-result.md（进度、证据、阻塞、下一步），提交并推送 codex-local。

## 本机构建

工程要求 Node 18+，DevEco Studio，兼容 API 22，目标 API 24，arm64-v8a。
上游准备命令为 `node tools/fetch_deps.mjs`。当前脚本含递归清理，禁止直接执行，先解决清理问题并审查其调用链。
依赖就绪后由用户在 DevEco Studio 的 File → Project Structure → Signing Configs 配置调试签名。不要提交签名材料。

```powershell
hvigorw assembleHap --mode module -p product=default -p module=entry@default
hdc list targets
# 仅在核对设备和签名产物后执行，变量须取自实际输出
hdc -t $target install $signedHap
```
