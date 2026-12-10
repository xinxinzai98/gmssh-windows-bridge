# Windows 服务端界面改版交接

本次 T4 从脱敏公开源码快照 `6190c4b9` 选择性移植，独立基于 `main@a59d00c5`，不包含 Mac 更新器、后台更新或安装流程变更。该移植已通过 PR #10 合入，现纳入 `0.4.0a45` 候选；此处描述 T4 自身范围。

## 界面与行为

原界面是固定尺寸 PowerShell / Windows Forms 托盘面板，独立授权另开窗口，以 ComboBox 选择控制器，权限在多列复选框中排列。现在仍使用同一技术栈和 `gmssh-connect.exe manage` 接口：

- 顶部始终显示 SSH、桌面、GMSSH 接入三类服务。服务运行与控制器是否获授权分别说明。
- 同一窗口内提供“控制器与权限”“服务与接入”两页；保留原有接入、密码、自检和网络入口，布局按信息 / 日常操作 / 服务操作 / 活动记录分区。
- 控制器列表和权限详情并排显示。每项权限有保存状态或不可用原因；终端关闭直接说明“此控制器不能打开终端或执行命令”。列表只基于独立授权活动通道，不把“已授权”或“暂无通道”当成在线 / 离线探测。
- 勾选只修改草稿，保存前列出开启与关闭的具体权限并确认；更新会结束该控制器的既有通道，这一后果写入确认框。未改变权限不能重复保存，创建成功后切到该控制器，避免连续点击再创建。
- 取消不发送请求，切换控制器 / 手动刷新前可取消丢弃草稿。读取失败保留旧列表与草稿，但标记状态未知、禁用修改；结果不确定不自动重试，必须先刷新核对。确认框期间服务失效也停止提交。
- 文件读写 / 仅读取保持原有互斥语义。键鼠 / 剪贴板依赖查看桌面，但不自动添加查看权限。新建默认仍只有 `view=true`，其余关闭；只有监控 / 只读工具的全 false 策略仍兼容。旧六字段 files 授权不转换为文件只读。
- 剪贴板失败与创建失败分别反馈，已成功创建的码可在本次窗口内重新复制 / 显示二维码，关闭窗口清除暂存授权码。关闭窗口继续保留后台服务。

产品代码只改 `gmssh_windows_bridge/gmssh-agent.ps1` 和 `controller-panel.ps1`。Go helper、连接协议、默认授权、密码 / 凭据存储、配置格式、服务更新流程、依赖和版本号未变；原安装打包 / 维护清单已经包含这两个文件，无需新增安装入口。

## 验证边界

`tests/test_windows_controller_ui.py` 将便携权限状态检查接入常规 Python 测试；Windows 作业另外以 Windows PowerShell 5.1 / STA 运行真实 Windows Forms 合成夹具。Linux 使用隔离的 PowerShell 7 运行同一状态检查，原生控件测试在非 Windows 平台跳过。子进程清除继承的 PowerShell 模块路径，沿用主线的 Windows 兼容保护。

浏览器布局图由生产 PowerShell 状态函数生成合成快照，经 Chromium 渲染。它只用于检查信息层次和不同状态的文案，**不是 Windows 原生截图，也不能证明 WinForms 布局或真实服务接入已验收**。T4 的固定提交 `54a6e841` 与双 CI 9/9 记录见 [PR #10](https://github.com/xinxinzai98/gmssh-windows-bridge/pull/10)；a45 的本地候选检查另行记录。

## 本机下一步：先用合成数据验收真实控件

使用独立源码检出目录，无需安装服务端、管理员权限或启动生产托盘。不要直接执行 `gmssh-agent.ps1`，它会读取本机安装状态并启动正式托盘 / worker；应执行下面的夹具。

```powershell
powershell.exe -NoProfile -STA -File .\tests\windows-controller-ui-checks.ps1
$previewOutput = Join-Path $env:TEMP ('gmssh-ui-review-' + [guid]::NewGuid().ToString('N'))
powershell.exe -NoProfile -STA -File .\tests\windows-controller-ui-preview.ps1 -CheckOnly -OutputDirectory $previewOutput
# 去掉 -CheckOnly 可保留窗口，人工核对大小、文字和键盘导航。
```

`windows-controller-ui-preview.ps1` 解析并调用产品的控件构造块与权限视图，使用临时合成清单、假服务与仅可读的管理请求；不会运行托盘入口、读取正式配置、调用真实 helper、改权限或安装。权限写请求在夹具中拒绝；服务操作按钮没有生产接线。检查结束仅清理自己创建的随机临时目录，输出目录保留供核对。

本机待核对：Windows 10 / 11、PowerShell 5.1，100% / 150% / 200% DPI、窗口缩小后的滚动和按钮可达性、中文长名称 / IPv6、Tab / Space / Enter / Escape 焦点、读屏标签、列表切换取消、服务离线后刷新、缺少或旧 helper 的禁用提示。现有布局保留可滚动详情和最小窗口尺寸；HTML 图不能证明这些条件通过。

真实服务、UAC、剪贴板 / 二维码、创建 / 保存 / 撤销 / 断开所选控制器的端到端验收，需要另行安排隔离 Windows 安装与临时授权；不能用现用控制器试开终端权限，也不能把此次开发直接安装到正在运行的主机。

## 复现浏览器布局核对

云端已有 Chromium 与 Python Playwright 时运行：

```bash
python3 tests/windows_server_ui_review.py --powershell /path/to/pwsh --output /tmp/gmssh-windows-ui-review
```

生成 `windows-server-ui.html` 和 ready / draft / offline / readonly / new / overview 六张 PNG。仅有场景与页签切换，按钮不发送管理请求。实际应用仍为 Windows Forms，没有引入 WebView 或新的运行栈。
