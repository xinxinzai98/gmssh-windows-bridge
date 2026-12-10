# 低干扰更新：应用接入与隔离切换交接

此文记录 `2675129` 阶段。后续已补原生隔离监督器、跨重启锁和 Mac 后续版本事务；当前交付与本机验收入口见 [update-native-acceptance.md](update-native-acceptance.md)。下文未接入项是当时状态，生产自动安装仍未启用。

本轮从 `a192bd548d6d84166f7ad1de2f958c111c6b9493` 继续，版本仍为 a40。准备下载和活动观察已进入两端应用源码；Windows UI / 核心文件切换已在隔离目录和真实子进程上执行。**原生安装监督进程尚未接入，不能称为两端自动安装已可用。** 产品状态继续返回 `automaticInstall:false` / `canInstall:false`。

## 已接到应用的路径

| 路径 | 实际行为 | 未完成的边界 |
| --- | --- | --- |
| Mac `launcher.cjs` → `update-runtime.cjs` | 可信首页 IPC 增加 `gmssh-update` 的 `status` / `prepare`；显式配置后启动固定 SHA-256 的 Go 工作器，异步下载与校验。renderer 不能传路径、policy、空闲状态或安装命令。所有原 `render-to-main` 请求在 await 前进入计数，完成后释放 | 暂无新可视化更新面板或安装入口 |
| Mac 实际对象 | 汇总 `Workspace.live` 终端、`FileTasks.activeCount()`（含 queued / committing）、queries / 选择器、兼容传输、备份 busy / writing、配对 busy、AI 设置子进程及待确认配置 | 原版终端、独立 MCP、远端 AI / 实验不能由本地计数推断为空闲；未实现观察始终未知 |
| Windows 托盘 → `update-runtime.ps1` | 增加更新状态；显式开发配置才出现准备入口。后台子进程由已有 UI 生命周期管理，拒绝重复点击，退出结束准备；没有计划任务 | 未调用原生安装监督进程 |
| Windows 实际 UI | 读取权限草稿、待分享码、busy 和服务 / 配置操作；权限操作在确认前后检查 maintenance 状态 | maintenance 标志不是全系统持久锁，默认权限不变 |
| Windows Go `/v2/manage` | 本机 owner 认证增加 maintenance-status / reserve / commit / release；远端控制器无此授权。原控制器请求在同一 mutex 下准入，解锁等待的 I/O 仍计数；旧配对也计数 | UI、备份 / 配置、外部 SSH / RustDesk、实验、桌面 AI worker 的完整观察未接通，运行态 reserve 因未知而延后 |
| Windows 实际任务 | 包括 terminal / files / desktop 的 closing 会话；读取加密持久 AI 记录，重启前运行的任务显示 OUTCOME_UNKNOWN 并阻止升级 | 请求超时不证明桌面 worker 已停，因此 ai-desktop 未知。没有重放命令 |

原协议、授权默认值、证书固定校验和身份边界保留。旧 helper 没有维护接口时显示未知。文件日志损坏或配对未初始化也不能判为空闲。Mac 和 Windows 更新观察都不读取业务文件内容。

## 开发配置

没有默认密钥、源或自动检查周期。Mac 开发 wrapper 的 `launcher-config.json` 可包含 `updatePreparation`；Windows 开发源码目录可放 `update-development.json`。结构相同：

```json
{
  "enabled": false,
  "worker": "ABSOLUTE_PATH_TO_VERIFIED_WORKER",
  "workerSHA256": "SHA256_FROM_LOCAL_BUILD_METADATA",
  "policy": "ABSOLUTE_PATH_TO_DEVELOPMENT_POLICY",
  "cache": "ABSOLUTE_PATH_TO_NEW_COMPONENT_CACHE",
  "manifestURL": "https://EXPLICITLY_APPROVED_SOURCE/manifest"
}
```

此示例不能直接运行。policy 格式沿用 [第一阶段](update-preparation.md)。生产 policy 的保护、从真实安装派生版本 / 协议、首次可信序号和密钥轮换尚未完成；不能把可写开发配置作为管理员安装信任根。Mac 正常构建不自动启用该字段；Windows bundle 带接入脚本，不带配置或工作器二进制。

## 已执行的隔离切换

`transaction.go` 操作真实文件，`supervisor.go` 用继承的 stdin / stdout 和临时监督进程交互。不是仅返回计划或用空回调报告成功。

- `switch-development --target DIR --cache CACHE --policy POLICY` 仅接受有精确 `development-kind` 标记及 `installed.json` 的开发副本。CLI / 应用 / 安装器都不创建标记；不能把标记放到现用目录绕过保护。
- 副本身份、平台、组件、基线版本 / 序号、协议、配置 schema、旧文件摘要必须匹配；缓存再验签并核对序号下限和文件树，取得准入锁后再检查签名有效期。
- UI 清单恰好包含 `gmssh-agent.ps1` 和 `controller-panel.ps1`；核心清单恰好包含 `gmssh-connect.exe` 和 `connect-payload.json`。不接受其他脚本、配置、控制器注册表、数据或任意命令。此开发副本一次维护一个组件，不替代完整安装器。
- 先保存并核验 backup / next、记录 staged，再 acquire / fence / stop；停止后复验旧文件、逐文件 rename、更新记录、start、health。UI 更新只请求 UI 生命周期，核心更新只请求核心生命周期。
- 监督协议仅传固定操作、组件、期望版本和一次性 lease，没有“假定空闲”字段。监督进程必须用真实入口阻止新任务直到健康或恢复完成。五秒预约提交后不会因过期自动开放入口。
- 切换或启动失败恢复已核验备份、启动旧组件并检查健康。回退失败保留日志和锁，返回 `UPDATE_RECOVERY_REQUIRED`；发现其他开发者并发修改旧文件时不自动覆盖。
- `recover-development --target DIR` 在重启工作器后继续恢复，也能显式回退已成功版本。损坏备份先失败；重复完成同一操作不会重复停启组件。
- `development-status --target DIR` 返回事务状态；文件已提交但锁未确认释放时报告 `UPDATE_FENCE_HELD`。这不是生产安装授权。
- 单副本保留本次事务与备份，不自动清除旧事务去安装下一包。连续多版本归档、空间配额仍未实现。

健康回退恢复文件和组件进程，不恢复旧终端会话，不重跑终端、AI 或实验操作。核心切换仍会断连。

## 仍缺的原生接入

1. **真实监督进程和启动前准入锁**：需要实现并原生验证托盘退出、AI worker 排空、Connect 停止、新版以禁止新连接的状态启动、健康后释放的完整链。当前应用只接准备 / 状态，未调用 `switch-development`；broker 维护锁是进程内锁，不能充当跨核心重启的持久锁。
2. **完整状态观察**：原版 Mac / 旧 SSH / RustDesk / 独立 MCP / 实验入口未完整覆盖，正常运行必须未知即延后。测试 observer 和合成 supervisor 只在测试中使用，不能作为运行态依据。
3. **Mac 原生事务**：保留 `macos_update.py` 已知 a38 → a40 离线更新和恢复；未将它改为任意后续版的后台 App / 运行时事务。开发切换拒绝 Mac 组件。标识、UUID、Keychain、签名仍须沿原生链验收，不能只换 app.asar。
4. **签名与持久性**：临时 Ed25519 验证已执行；Authenticode、codesign、公证、ACL / 文件占用、APFS / NTFS 断电持久性未执行。真实进程退出测试不等于断电验证。
5. **生产范围**：未配置真实密钥、下载源、受保护 policy、生产安装或持久调度。源码和原生 supervisor 可继续隔离开发；实际启用生产项前另行确定具体对象与授权。

## 云端证据

- 原准备套件保留签名 / 包篡改、路径逃逸、版本 / schema、取消 / 超时、重复准备、失效 lease、并发准入、真实进程中断回归。
- `tests/update_runtime_integration.py` 使用两端实际接入模块、实际构建的 Go 工作器、临时 Ed25519 密钥和回环 HTTPS，验证下载、重复操作拒绝及缓存复用。Windows 模块由 PowerShell 7 实际调用工作器；没有启动托盘或安装。TLS CA 仅传给测试子进程，未安装到系统。
- 切换测试实际启动两个独立进程代表 UI / 核心，真实读写副本。UI 更新 / 回退核心 PID 不变，核心更新 UI PID 不变；覆盖健康失败、重复操作、忙碌延后、配置不兼容、签名 / 文件 / 备份篡改、停止失败及并发修改。
- 六个边界使用子进程 `os.Exit(37)`，包括只换一个文件、启动记录、提交后未释放锁；重新启动工作器恢复，不是只抛异常。
- 完整检查、race / vet、最终构建摘要及平台跳过见 [验证记录](validation.md) 和本轮 delivery JSON。GitHub CI 没有重跑，云端工作区通过不算 GitHub CI 通过。

## Mac / Windows 原生隔离验收

检出本轮提交到独立源码目录，保留现用 App / 安装目录、运行环境、配置、UUID、授权和 SMB 数据。以下只操作仓库及新建临时子目录。保持默认临时目录，不把 TMPDIR 改成 `/private/tmp`。不要运行 installer、服务注册、真实更新 apply 或设备连接，也不要给现用目录加开发标记。

Mac：

```bash
python -m unittest discover -s tests -p test_macos_update.py -v
node --experimental-vm-modules --test tests/test_update_runtime.cjs tests/test_launcher_startup.cjs
cd tools/update_agent
GO111MODULE=off go test -v
GO111MODULE=off go test -race
cd ../..
python tests/update_runtime_integration.py --go go
```

目标：旧更新器两种标识共 42 项合成测试在默认 `/var/folders` 通过；真实主进程入口拒绝不可信页面、路径 / 空闲注入，忙碌与未知实验阻止切换；在临时目录准备及恢复合成文件。无 PowerShell 时脚本明确跳过 Windows 适配层，不算通过。

Windows 开发机器（不使用 225 的安装目录）：

```powershell
powershell.exe -NoProfile -File tests\windows-controller-ui-checks.ps1
powershell.exe -NoProfile -STA -File tests\windows-controller-ui-preview.ps1 -CheckOnly
$env:GO111MODULE='off'
go test -v ./tools/update_agent ./tools/windows_connect
go test -race ./tools/update_agent ./tools/windows_connect
python tests/update_runtime_integration.py --go go
```

目标：PowerShell 5.1 状态 / 解析和 WinForms 构造通过；宽窄窗口与 DPI 另开 preview 目视验收。事务测试在 Windows 临时目录验证子进程、rename、锁释放与恢复。race 需本机 C 工具链，否则列为未执行，不为了测试修改生产配置。已有 DPAPI 测试仅写临时目录。

真正安装链验收需先补齐上述源码缺口，再由本机协调任务确定隔离对象及允许停启范围。本交付不提供用合成空闲操作现用 Mac 或 225 的命令。
