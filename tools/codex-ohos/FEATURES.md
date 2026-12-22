# Swai 同包版功能核对（v0.5.3）

基线为本地 main 的 e97fd71，依据 [README](../../README.md)、[原生注册表](../../entry/src/main/ets/agent/tools/ToolRegistry.ets)、[UI 动作](../../entry/src/main/ets/agent/tools/UiTool.ets) 与 [上游保活](../../entry/src/main/ets/service/BackgroundKeepAliveManager.ets)。原工程文件仍在。下表检查的是实际打入手机的 probe 工程，并未对远端最新版本做同步。能打开 DSH 首页不代表原生工具桥已经接通。

| 上游能力 | 同包版状态 | 缺口或约束 |
| --- | --- | --- |
| 本地 DSH / libnode | 保留，v0.4.1 已验证切换 | 未逐项验证流式界面、插件、子智能体、SKILL.md、工作区与配置编辑。原 DshToolBridge 尚未接入此包 |
| UI 工具 | 复用无线调试回环、截图、树、点、滑、输入 | v0.5.2 计算器实测 118 节点。v0.5.3 机主实测从 Swai 跨应用自动定位并点击计算器数字 9。另补回本机返回、主页快捷键，后两者只在手机手动触发。尚缺 OCR、等待控件、序列、列举及启动应用、浏览器浮层 |
| 后台运行 | 本版补回模拟定位、模拟下载、关闭及偏好保存 | 手机仅在一次批准的 UI 任务中启用。未接平板 taskKeeping，不常驻 |
| files | 仅沙箱 Download 列表 | 未接公共目录、图库与写入。后续单文件写入或删除逐次审批，禁批量删除 |
| calendar | 未接 | UI 真机验收通过后再接原生日历 |
| bash | 未开放 | 仅固定 UI 命令，通用命令需独立审批边界 |
| run_code / offline_code | 未接 | CPython、JSVM 运行时与代码沙箱尚未打包 |
| remote_bash | 未接 | SSH 多主机路由、主机管理和终端未打包 |
| remote_adb | 未接 | 手机本机回环不提供远程设备控制 |
| torch | 未接 | 无手电筒工具 |
| device | 未接 | 无设备查询工具 |
| location | 未开放给模型 | 低功耗监听只用于保活，不读取、记录或回传经纬度 |
| notify | 未开放给模型 | 仅系统任务通知 |
| Jev System One 与 swai_ui | 未接 | 缺视觉插件和 Python 微内核 |
| ArkWeb、公众号、思考胶囊 | 部分 | 仅 DSH 本机 WebView。缺浏览器抽屉、CDP、公众号草稿、画中画及思考胶囊 |
| 自定义 MCP、ClashBox | 未接原版配置入口 | 不修改网络设置 |
| 其他原生界面 | 未接 | EdgeBeam、更新管理、原版授权管理页及备份扩展未随 probe 移植 |

后台保活、语义点击与导航键是本次可直接复用的功能。其余涉及不同运行时、设备权限或跨服务数据流，仍按里程碑顺序单独接入。英文输出显示层翻译和自动构建属于新增需求，待 UI 验收。图标等待选择。
