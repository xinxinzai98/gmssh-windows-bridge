# v0.4.0a45 · Mac 增强端与 P1 收口 Alpha 预发布

本预发布汇总自 a40 以来 PR #4–#11 的主线修复、P1 功能与统一版本文档。附件从触发发布的源码提交干净构建，实际发布状态和下载以 [v0.4.0a45 发布页](https://github.com/xinxinzai98/gmssh-windows-bridge/releases/tag/v0.4.0a45) 为准；历史公开附件保持原样，不换名当作 a45。

## 主要变化

- 原生 RustDesk：按设备 ID 与当前身份显式保存目标，只有具备查看权限的桌面点击才唤起本机官方独立窗口；刷新、恢复与终端操作不唤起，未配置设备继续内嵌。保留 IPv4 端口和 IPv6 的合法冒号／方括号，修复设置弹窗居中及暗色按钮；外部窗口不提供嵌入分屏，交接不等于远端已连接。
- Windows 保留服务安装：经显式管理员确认创建并绑定专用 `gmssh` SID，验证独立双凭据，保留原 SSH/RustDesk/ToDesk 与原用户；NoUI 仅从严格 UTF-8 stdin 读取凭据。可选防火墙保留模式要求精确 RFC1918 控制端地址、真实配置记录与漂移校验；只读 SSH 上下文评估使用归属可核验的一次性 SYSTEM 任务。
- 连接与恢复：默认 SSH 超时统一为 30 秒并保留用户设置；监控租约与诊断区分超时、不可用、认证及身份异常；兼容拷贝暂停后可改名或换路径续传。启动尾次超时不覆盖已确认的忙碌状态，且保持总 deadline 与认证前零文件操作。
- Mac 更新：初装和原位更新保留完整五个原生入口资源；运行包／元数据指纹、旧 RECORD 静态核验、原子摘要与幂等中断恢复加强回滚，保留损坏／冲突拒绝与签名检查。
- Windows 托盘：统一可调整窗口内的服务卡片、控制器列表与权限详情，区分活动通道与授权，明确只读／不可用／未保存状态，确认后才提交，关闭窗口清除暂存授权码。
- CI 兼容：保留 Windows Python 3.10/3.13 的 UTF-8、PowerShell 模块环境、SFTP 与转发夹具修复；测试断言及安全边界不降低。逐项变更见 [CHANGELOG](../CHANGELOG.md)。

## 交付与校验

本版提供五个附件：`GMSSH-Mac-Setup-0.4.0a45.zip`、`gmssh_windows_bridge-0.4.0a45-py3-none-any.whl`、`GMSSH-Source-0.4.0a45.zip`、`README.txt` 和 `SHA256SUMS`。Mac ZIP 只包含自有 wheel、首装／更新命令、固定依赖清单和说明，不含完整 App、官方基座、Python 安装结果或设备资料。**本版暂不包含 Windows a45 `.exe`**；新 Windows 安装器须另行构建与验收，现用服务端沿用已有安装。

从干净公开源码副本构建 wheel，核对元数据、全部 RECORD 项、包文件与源码逐字节一致；用现有导出工具构建两个 ZIP，复核源文件摘要、内外 SHA256SUMS、安全相对路径和脚本执行位。验证命令与后续发布条件见[发布检查](releasing.md)，当前操作见[安装指南](getting-started.md)。

## Mac 更新边界与验收

仍只支持 `0.4.0a38` 的 `local.gmssh.windows.launcher` 和已知 `local.gmssh.windows.launcher.preview.unlock225` 两个标识，更新目标为 `0.4.0a45`；不增加已安装 a39、a40 或任意其他预览版来源。精确版本／身份、所有者、独立运行环境、原版资源、配置、UUID、签名、ASAR 和回滚完整性检查全部保留，不通过修改标识或版本绕过。回退只针对本版本事务，备份目录为 `.gmssh-updates/0.4.0a45`。详见[兼容与恢复说明](macos-updater-compatibility.md)。

云端只做源码、打包和合成测试。基座仍以 GMSSH 2.0.4、Apple Silicon Mac 与 Windows 11 x64 的既有验收范围为准；历史实机结果不自动扩展为 a45 已验收。a45 的真实 Mac 安装／签名／更新／回退、Windows 安装器及 DPI／UAC／服务流程需单独验收。源码 CI、打包校验、平台跳过和真实设备结果分别记录；预发布工作流不执行本机 App 安装或真实设备连接。没有引入后台自动更新模块或新路由。
