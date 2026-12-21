<div align="center">

<img src="docs/images/logo.png" alt="Swai Logo" width="88" height="88" />

# Swai · 枢维智能

**面向 HarmonyOS NEXT 的端侧个人智能体助手与系统自动化平台**  
*Next-Generation Personal AI Agent & System Automation Platform for HarmonyOS NEXT*

[![Website](https://img.shields.io/badge/Website-shuwei--ai.github.io%2Fswai-0A59F7?style=flat-square)](https://shuwei-ai.github.io/swai/)
[![Release](https://img.shields.io/github/v/release/shuwei-ai/swai?style=flat-square&color=0A59F7&label=Release)](https://github.com/shuwei-ai/swai/releases)
[![HarmonyOS](https://img.shields.io/badge/HarmonyOS-6.0.2%2B%20(API%2022%2B)-0A59F7?style=flat-square&logo=huawei)](https://developer.huawei.com)
[![Architecture](https://img.shields.io/badge/Runtime-In--Process%20DSH%20Harness-4F46E5?style=flat-square)](#-系统架构-architecture)
[![License](https://img.shields.io/badge/License-Apache%202.0-0F766E?style=flat-square)](LICENSE)

[产品官网](https://shuwei-ai.github.io/swai/) · [宣传片](https://shuwei-ai.github.io/swai/#video) · [快速开始](#-快速开始-getting-started) · [界面预览](#-界面预览-screenshots) · [使用案例](#-使用案例-use-cases) · [系统架构](#-系统架构-architecture) · [跨应用自动化配置](#-跨应用控制与自动化配置-cross-app-automation-setup) · [下载 Release](https://github.com/shuwei-ai/swai/releases)

</div>

---

## 🌟 项目简介 (Overview)

**Swai**（取自 **S**hu**w**ei + **AI**，发音 `/sweɪ/`）是面向华为 **HarmonyOS NEXT** 的端侧个人智能体应用。

项目将 **DeepSeek Harness (DSH)** 以进程内 `libnode.so` 方式嵌入应用，并桥接 **CPython 3.13 / JSVM V8 离线沙箱**、**Jev System One 视觉协同** 与 **HarmonyOS 原生系统能力**，在单进程内完成本地规划、跨应用自动化与系统数据读写：

| 能力维度 | 核心特性 |
| :--- | :--- |
| 🤖 **进程内 DSH 单引擎** | 直接加载 `libnode.so` (`--jitless`) 运行 DeepSeek Harness，原生支持流式思考链、子智能体、标准 `SKILL.md`、插件管理、多工作区与配置文件直编 |
| ⚡ **Jev System One 快慢协同** | 集成 `@swai/dsh-jev` 插件与 `swai_ui` Python 微内核 SDK，结合控件树与屏幕截图多模态定位，低置信度时自动交由主模型接管 |
| 📱 **免 Root 跨应用自动化** | 基于本机「无线调试」回环通道（`uid 2000`）驱动 `uitest`、CoreVision OCR 与 ArkWeb CDP 9222 网页自动化，支持公众号 Markdown 排版与草稿写入 |
| 📅 **鸿蒙原生 Kit 直连** | 通过 `hmos_service` 网关直连 **Calendar Kit**（日程查询与创建）及 **PublicFileTool**（系统 Download / Documents 与图库读写） |
| 🌐 **画中画浏览器 & 思考胶囊** | 内置右侧抽屉 ArkWeb 浏览器（Cookie 持久化 + 迷你画中画）与思考胶囊（画中画 / 实况窗模式），配合长时任务后台防冻结 |
| 💻 **离线沙箱、终端与原生多机 SSH** | 内置 **CPython 3.13 + HarmonyOS JSVM (V8)** 离线代码沙箱、**xterm.js WebGL** 全屏 Shell 终端，以及 **原生 SSH-2.0 多主机客户端**（支持同时管理 HiSH 本地 Linux 与多台远程服务器，按别名/主机路由并发执行） |
| 🧩 **自定义 MCP 与 ClashBox 协同** | 支持接入自定义 MCP 服务器；可连接 ClashBox 的 AI MCP 服务（Streamable HTTP），在对话中查询 HTTPS 解码抓包、编写与校验模块脚本 |
| 🔒 **端侧隐私优先** | 运行环境、工作区文件与本地凭证均保留在设备端，代码开源可审计 |

---

## ▶️ 宣传片 (Promo Video)

<div align="center">

[![Swai 宣传片封面：52 秒看懂 Swai](docs/video/poster.jpg)](https://shuwei-ai.github.io/swai/#video)

**52 秒 · 1080p · 真机实拍 + 端侧代码演示 + 旁白字幕**

[▶ 在线观看](https://shuwei-ai.github.io/swai/#video) · [下载 MP4](docs/video/swai-promo.mp4)

</div>

---

## 🖼️ 界面预览 (Screenshots)

<div align="center">
<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/images/settings.jpg" alt="设置页：工作区、调试与保活" width="260" /><br />
      <sub><b>设置与运行状态</b><br />Shell 终端、内置浏览器与开发者调试 / 后台保活</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/images/ssh-list.jpg" alt="本地 Linux / SSH 主机列表" width="260" /><br />
      <sub><b>本地 Linux / SSH</b><br />多台主机启用状态、测试连接与默认切换</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/images/ssh-add.jpg" alt="新增 SSH 服务器与一键预填 HiSH" width="260" /><br />
      <sub><b>新增 SSH 服务器</b><br />一键预填 HiSH 本地 Linux，密码或 PEM 私钥</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/images/jev-system-one.jpg" alt="Jev System One 加速插件" width="260" /><br />
      <sub><b>Jev System One 加速</b><br />快速决策与微循环引擎，低置信度自动交回主模型</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/images/clashbox.jpg" alt="ClashBox HTTPS 解码与模块" width="260" /><br />
      <sub><b>ClashBox 解码与模块</b><br />HTTPS 解码、模块脚本与 AI MCP 服务</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/images/about.jpg" alt="关于 Swai" width="260" /><br />
      <sub><b>关于 Swai</b><br />版本更新、更新记录与开源仓库入口</sub>
    </td>
  </tr>
</table>
</div>

---

## 🎬 使用案例 (Use Cases)

| 场景 | 一句话指令示例 | 说明 | 实测视频 |
| :--- | :--- | :--- | :--- |
| 🎵 **汽水音乐搜歌播放** | “打开汽水音乐，搜索晴天并播放” | 拉起汽水音乐，通过 `swai_ui` 定位搜索框输入歌名并触发播放 | [小红书实测](https://xhslink.cn/o/7VVzIQj4GAK) |
| 🎁 **汽水音乐看广告领会员** | “帮我把汽水音乐的广告看完，领会员” | 自动进入福利页播放激励视频，识别倒计时与关闭按钮循环领奖 | [小红书实测](https://xhslink.cn/o/A69fqmdlujV) |
| 📅 **系统日历查询与建日程** | “查明天下午日程，3 点加个评审提醒” | 通过 `hmos_service` 直连 Calendar Kit 查询空闲时段并写入提醒 | — |
| 🗂️ **文件管理与图库协同** | “把报告存进系统文档，再看相册最新截图” | 导出文件至系统 Documents 目录并读取相册最新截图进行多模态分析 | — |
| 📝 **撰写并发布小红书** | “把今天的开发记录整理成一篇小红书发出去” | 生成标题、正文与标签，拉起小红书选图填写并提交 | — |
| 📰 **公众号写作与排版** | “把这篇技术文章排版好，存到公众号草稿箱” | Markdown 转公众号样式，复用持久化 Cookie 写入后台草稿箱 | — |

---

## 🏗️ 系统架构 (Architecture)

<div align="center">
  <img src="docs/images/architecture.svg" alt="Swai 系统架构图" width="100%" />
</div>

DSH 插件层（`swai-tools.mjs` / `swai-jev.mjs`）注册 15 个统一工具与 Jev 快慢协同链路，通过本地回环桥接（`127.0.0.1:38081` / C ABI）交由 `DshToolBridge` → `ToolRegistry.executeRaw()` 收口至 6 个 ArkTS 原生特权工具（`bash`、`ui`、`offline_code`、`remote_bash`、`calendar`、`files`）。

完整模块职责与桥接链路见：[DSH 已落地架构说明](docs/design/dsh_migration_plan.md)。

---

## 🚀 快速开始 (Getting Started)

### 方式一：直接下载预编译未签名 HAP

前往 [GitHub Releases](https://github.com/shuwei-ai/swai/releases) 下载最新版本的 `Swai-x.x.x-unsigned.hap`，使用自己的 HarmonyOS 调试证书与 Profile 签名后安装即可。

### 方式二：从源码编译构建

#### 环境要求
- **DevEco Studio**：支持 HarmonyOS **6.0.2+（API 22+）** 的版本（工程配置 `compatibleSdkVersion: 6.0.2(22)`，`targetSdkVersion: 6.1.1(24)`）
- **Node.js**：18+（用于执行依赖拉取与 DSH 运行时打包脚本）
- **目标设备**：HarmonyOS NEXT `arm64-v8a` 真机

#### 构建步骤
1. 克隆仓库并准备外部运行时依赖（首次会自动下载校验 `libnode.so` 并构建 `dsh-runtime.zip`，本地已存在时自动跳过）：
   ```bash
   git clone https://github.com/shuwei-ai/swai.git
   cd swai
   node tools/fetch_deps.mjs
   ```
2. 使用 DevEco Studio 打开项目，进入 `File -> Project Structure -> Signing Configs`，勾选 `Automatically generate signature` 生成本地调试签名。
3. 编译打包：
   ```bash
   hvigorw assembleHap --mode module -p product=default -p module=entry@default
   ```
   或直接运行一键编译安装脚本（默认适配 macOS 下 DevEco Studio 路径；会自动安装 HAP、授予日历/存储/后台定位权限并建立 CDP `tcp:9222` 转发；可通过环境变量 `HDC=/path/to/hdc` 指定 `hdc` 路径）：
   ```bash
   ./tools/install.sh
   ```
4. （可选）运行宿主机 C++ 原生层单元测试（需要本地 `clang++`）：
   ```bash
   ./tools/run_tests.sh
   ```

---

## 📱 跨应用控制与自动化配置 (Cross-App Automation Setup)

若需要让 Swai 执行跨应用自动化操作（UI 树解析、模拟点击、系统级指令等），请开启系统「无线调试」以建立本地特权通道：

1. **开启开发者模式与无线调试**
   - 打开「**设置** → **系统** → **关于手机**」，连续点击「版本号」激活开发者选项。
   - 进入「**设置** → **系统** → **开发者选项**」，开启「**无线调试**」。
2. **连接本地调试服务**
   - 打开 Swai，从左侧拉出导航抽屉并点击「**开发者调试**」卡片（或进入「**Shell 终端**」）。
   - 应用会自动扫描本地无线调试端口，也可手动输入端口后点击连接。
3. **授予持久化调试权限**
   - 首次连接时，在系统弹出的「**允许无线调试**」弹窗中勾选「**始终允许**」并确认。
4. **按需授予系统服务权限**
   - 使用日历、公共文件或后台保活能力时，按系统弹窗授予对应权限即可。

---

## 🖥️ 多 SSH 主机管理与 `remote_bash` 用法 (Multi-Host SSH)

Swai 内置原生 C++ SSH-2.0 客户端，支持同时配置并并行调用多台 Linux / macOS 服务器（含本机 **HiSH** 环境）。

### 1. 主机管理（全屏配置页）
进入 **设置 → 本地 Linux / SSH**（`RemoteSshPage`）：
- **多主机 CRUD**：支持添加、编辑、删除多台 SSH 主机，独立控制每台主机的启停开关，并指定一台作为默认主机；首次升级会自动无损迁移旧版单机配置。
- **快捷预填与高级凭据**：支持一键预填本机 HiSH（`127.0.0.1:2222`），支持密码、RSA PEM 私钥及预期主机指纹（`SHA256:...`）配置，并可随时单机测试连通性。
- **AI 语义选机**：为每台主机填写**名称 / 别名**（如 `HiSH`、`GPU-L20`）与**用途说明**后，智能体可结合任务内容自动选择目标机。

### 2. `remote_bash` 工具协议与 `server` 路由
DSH 智能体通过统一的 `remote_bash` 工具操作远程主机（原生 C++ 引擎每次调用独立建连，支持同轮并发执行）：

| `action` | 关键参数 | 说明 |
| :--- | :--- | :--- |
| `list` | 无 | 返回全部已配置主机元数据（`id` / `name` / `host` / `port` / `username` / `defaultWorkDir` / `description` / `enabled` / `isDefault` / `authMode`），**严格脱敏**不暴露密码或私钥 |
| `test` | `server?`, `timeout_seconds?` | 探测指定主机连通性；省略 `server` 时并发探测所有已启用主机并汇总在线状态 |
| `exec`（默认） | `command`, `server?`, `work_dir?`, `timeout_seconds?` | 在目标主机执行 Shell 命令；输出自动附带 `[SSH <name> (<host>:<port>) \| id: <id> \| Exit: <code>]` 标识，方便多机并发时区分来源 |

**`server` 寻址优先级**：`id`（精确）→ `name`（忽略大小写）→ `user@host:port` / `user@host` → `host:port` → `host`（多台同 Host 命中时返回歧义提示）。省略 `server` 时优先路由至已启用的默认主机（或唯一已启用主机）。

```jsonc
// 1) 查询已配置的 SSH 主机列表
{ "action": "list" }

// 2) 并发检测全部已启用主机连通性
{ "action": "test" }

// 3) 在指定主机执行命令（可同轮并发调用多台主机）
{ "action": "exec", "server": "GPU-L20", "command": "nvidia-smi", "work_dir": "/workspace" }
```

---

## 📄 开源许可证 (License)

本项目遵循 [Apache 2.0 License](LICENSE) 开源协议。
