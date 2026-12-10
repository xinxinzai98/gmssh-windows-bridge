# 低干扰更新：原生监督进程与后续版本事务

本阶段基于 `2675129b9ef78c3e58bda6c289945a8f58a1d337`，产品版本仍为 `0.4.0a40`。本地开发交付，没有推送、发布、安装到现用 Mac / Windows 225，也没有新增持久任务、生产签名材料、下载源或权限。测试中的 a41 / a42 是合成版本。

## 已实现及真实边界

| 能力 | 代码与行为 | 边界 |
| --- | --- | --- |
| Windows 跨核心重启准入锁 | `tools/windows_connect/maintenance.go` 在确认 commit 前将绑定设备身份的记录写入原有加密私有存储；新 broker 在接收请求前加载。损坏 / 身份不符关闭准入，必须匹配 lease 才能 release。Windows 使用 `MoveFileExW(REPLACE_EXISTING | WRITE_THROUGH)`，POSIX 同步目录 | Linux 测试使用合成加密；Windows DPAPI 与真实断电待本机验收。旧核心不会自动获得新锁能力 |
| Mac 启动拦截 | `maintenance-fence.cjs` 在 vendor import、配对恢复、后端启动前读取持久记录。非本次 nonce 的启动退出；probe 只加载 wrapper，不启动 vendor / bridge / 设备 / 任务 | 不会用模拟 idle 放行真实应用。旧 a40 wrapper 没有这项能力，必须先完成受控 bootstrap |
| Windows 原生进程监督 | `update-native.ps1` 与实际 Go worker 通过有序 stdio RPC 接通 acquire / fence / stop / start / health / release。只接受有标记的隔离目录，拒绝接入凭据目录。使用自己的进程句柄；恢复时核对 PID、出生时间、程序映像，UI 还核对脚本与 nonce | 当前可调用路径是隔离 probe。**没有启用正式计划任务停启、现用完整核心安装或 UI 自动安装入口** |
| Windows UI-only | 更新器仍只允许 `gmssh-agent.ps1` + `controller-panel.ps1`。UI probe 分支在读取 CommonAppData、启动 AI worker 或触碰服务前返回。隔离测试在 Windows 构造 WinForms，并检查 UI 切换 / 回退时独立核心 probe PID 不变 | Linux 不执行 WinForms；探测窗口不等于完整托盘界面验收，也不证明已有远程会话不断连 |
| 核心 probe | 实际 `gmssh-connect.exe maintenance-probe` 核对自身映像 SHA、安装版本 / 协议、nonce 和关闭的锁，输出健康回执；stdin EOF 正常退出 | 不打开监听、不接收控制器任务、不执行终端 / AI / 实验。可验证进程装载，不能证明真实 TLS / DPAPI / 账号 / ConPTY 工作正常 |
| Mac 后续版本 | `macos_native_update.py` 重新调用固定 SHA 的 Go `verify-prepared` 验签并检查缓存；复制实际读取的 wheel 字节再核对摘要、RECORD、版本 AST / METADATA。支持 a40→后续版本、连续事务、重复调用、显式回退 | 只接收源码 wheel；不替换原版 vendor、helper、独立 Python 依赖、用户配置、应用标识或主程序 UUID。新运行时依赖 / 配置迁移不在这条路径内 |
| Mac 失败恢复 | 持久 journal / fence、同步文件与目录、原版字节和运行时摘要、各阶段恢复。实际 codesign + 本次 nonce 的 Electron probe 成功才解锁。前置失败核对完整旧字节后退出；旧版健康检查也失败时保留锁 | 进程中断测试不是物理断电证明；文件系统、codesign、Electron 必须在 Mac 验收 |
| 实验观察 | 实际终端 / 传输（含 committing）/ 备份 / 配对 / 权限草稿 / AI 状态沿用应用接入。新状态明确列出未观察外部实验、原版会话、独立桌面 worker 的限制 | 未知仍阻止维护准入。没有 `assume idle`、配置填零或自动重放终端 / AI / 实验操作 |

Windows 隔离路径控制的是实际子进程和真实组件文件；其无设备 probe 的“没有活动任务”来自被限制的运行方式，不能用于推断正式服务空闲。生产 `maintenance-reserve` 仍因未覆盖外部实验等状态而延后。没有声称所有升级零断连。

## 云端证据

- 完整便携套件通过：Python 248 项（233 通过、15 原生条件跳过）；Node 185 项（182 通过、3 平台跳过）；Windows Go 51 个顶层测试通过、2 子进程辅助入口跳过；更新器 Go 32 个顶层测试通过、3 辅助入口跳过；另有 12 / 55 个子测试。包括构建和生成文件一致性、安装器、10 项合成 AI / SFTP / 权限集成检查。
- Mac 新增 7 项事务测试，含 7 个真实测试子进程退出点、两种标识、a40→a41→a42、重复更新 / 回退、签名和新旧健康检查失败。保留原有 42 项 Mac 更新器测试。这里替代了 codesign / Electron 调用，不能写成 Mac 原生通过。
- 实际 Node / PowerShell 准备模块→Go worker→临时签名的 loopback HTTPS 包通过；原生监督模块在 Linux PowerShell 上以实际 Go 核心 probe 验证更新、重复操作、回退、错误 PID 拒绝。新增真实监督进程退出与新版本健康失败恢复测试通过。Linux 测试进程临时设置 subreaper，仅回收自己的故障测试子进程；没有修改宿主配置。
- 两套 Go `-race`、`go vet` 通过。已交叉构建 Windows、Mac arm64 / amd64、Linux worker 和 Windows 核心；交叉构建不等于原生执行。
- 全量之后的改动另跑 Mac 针对性测试、quick、签名源码 wheel 生成校验、扩展进程故障集成。源包检查通过；所有运行记录、nonce、私有锁均排除导出。

日志位于云端 `/tmp/gmssh-native-final-full.log`、`/tmp/gmssh-native-race.log`、`/tmp/gmssh-native-mac-verified.log`、`/tmp/gmssh-native-final-quick.log`、`/tmp/gmssh-native-integration-acceptance.log`。GitHub CI 本轮没有重跑；这些结果不是 GitHub CI 通过。先前账户计费阻塞没有通过代码修改解除。

## 更新准备的失败反馈

准备失败时，Mac 状态 IPC 的 preparation.code 和 Windows 更新状态保留工作器已有的固定错误码，区分来源 / 签名验证失败、数据无效、不兼容、版本回退、占用、配置缺失、清单过期、需要恢复、取消、超时和其他准备失败。Windows 使用固定中文说明；原始 stderr、路径、地址和异常详情不进入状态或提示。未知、多行或超过 128 字节的诊断统一归为 UPDATE_PREPARE_FAILED，不自动重试。

只有正常退出、完整且格式正确的 release / digest、布尔 canInstall:false 及无错误输出的 prepared 回执才可显示准备完成。Node 保留的 stdout 最多 64 KiB、诊断最多 128 字节；超限或本地等待期限到达后，即使随后收到成功回执也保持失败。显式取消仍优先显示取消状态。已有已校验缓存不会因这些诊断检查被删除；生产安装、签名源和维护门控保持原有边界。

Windows 的提示格式化函数随界面脚本交付，可为旧运行时缺少 code 的状态显示通用说明。对应源码测试保留原有平台跳过条件；便携回归不代表新的 Windows 原生界面或安装行为已验收。

## 最小 Windows 原生隔离验收

### 取消更新准备

开发源码的 Mac 可信主页 IPC 支持 `gmssh-update` 的 `action: "cancel"`；状态的 `preparation.canCancel` 表示当前可提出取消。Windows 在已显式配置更新源时提供“取消本次更新准备”，并显示正在取消、已取消或准备失败的中文状态。

取消只停止该运行时启动的准备工作器，不删除缓存、不调用安装或回退、不停止服务。发出停止请求后先显示 `cancelling`，确认进程退出才变为 `cancelled`；这期间仍拒绝再次准备。停止失败保留进程跟踪并明确报错；准备已经完成时再取消保留 `prepared`。取消后的迟到成功回执不能覆盖取消结果，下一次准备必须手动启动。自动安装继续关闭，未知实验和外部会话仍阻止维护切换。

对应检查沿用 `tests/test_update_runtime.cjs`、`tests/test_launcher_startup.cjs` 和 `tests/windows-controller-ui-checks.ps1`。后者在 Windows 仅新增一个自有、无配置的休眠 PowerShell 子进程并验证取消；不会启动托盘、读取现场配置或操作现有服务。这些检查不替代真实安装、交互桌面或整机重启验收。

需要新代码检出、已有 Python 3.12+（cryptography）、Node、Go 1.27.2、Windows PowerShell 5.1 或 PowerShell 7。用普通账户、临时目录；不需要管理员，不注册任务、不改执行策略或防火墙，不连接 225。缺依赖时先报告，本文不授权安装。

在仓库目录执行：

```powershell
$env:GMSSH_TEST_POWERSHELL = (Get-Command powershell.exe).Source
python tests/update_runtime_integration.py --go go
```

脚本自行生成仅存内存的 Ed25519 测试密钥，临时 TLS CA 仅通过子进程环境使用，HTTPS 仅绑定 `127.0.0.1`，运行结束清理临时目录。Windows 分支使用正式核心构建工具和实际 WinForms probe，检查 UI-only 保持独立核心 probe PID；输出仍明确不是正式安装验收。遇执行策略阻止则报告，不自行设 Bypass。

手动复核入口 `tools/native_update_windows.ps1` 默认仅检查。只有明确提供 `-ApplyIsolated` / `-RecoverIsolated`，才调用监督器；还必须给隔离 root、工作器固定 SHA、准备好的 policy / cache。文件组件、初始 `installed.json` 和两个隔离 marker 由上面的合成脚本创建。不要对 Program Files、CommonAppData 或现用服务目录添加 marker。

通过标准：成功切换 / 重复调用 / 回退均准确报告；新版本健康失败恢复旧文件；监督进程退出后的新监督进程完成恢复；错误 PID 不被终止；UI-only 不改核心 probe PID；目录无真实账号记录或凭据。Windows DPAPI、真实账号 / TLS / 终端和现用计划任务行为需要另行本机验收，当前脚本不会启动它们。

## 最小 Mac 原生隔离验收

先在默认 macOS 临时路径运行合成回归，不设置 `TMPDIR=/private/tmp`：

```bash
python3 -m unittest discover -s tests -p 'test_macos*update.py' -v
node --experimental-vm-modules --test tests/test_maintenance_fence.cjs tests/test_launcher_startup.cjs
```

实际 codesign / Electron 的前提：一个新的、当前用户拥有的验收目录 `GMSSH_ACCEPTANCE_ROOT`，目录初始只有 `runtime/`；其中已备好独立 Python（含本项目 a40、desktop / websockets / paramiko 依赖）。还需要有效深度签名的 a40 标准或 unlock225 来源 App。**不使用正在运行客户端的 runtime / profile，不在本步骤安装运行环境，不复制用户数据库。** 父任务需先协调这些本机文件和隔离目录的写入授权。

以下工具只读取来源 App，复制到新的 `GMSSH Native Acceptance.app`，为复制件写入空 profile / pairing-only 配置和本阶段 wrapper，保留来源标识 / UUID；只对复制件本地 ad-hoc 签名，不启动它。它拒绝非空验收根目录和无效来源签名：

```bash
python3 tools/native_update_mac_fixture.py \
  --isolated-root "$GMSSH_ACCEPTANCE_ROOT" \
  --source-app "$GMSSH_VALID_A40_SOURCE_APP" \
  --isolated-python "$GMSSH_ACCEPTANCE_ROOT/runtime/bin/python"
```

再以明确参数运行原生验收（合成 a41 wheel、临时测试签名、签名缓存、原生事务和 probe、重复调用、回退）：

```bash
python3 tests/update_runtime_integration.py --go go \
  --mac-isolated-root "$GMSSH_ACCEPTANCE_ROOT" \
  --mac-isolated-app "$GMSSH_ACCEPTANCE_ROOT/GMSSH Native Acceptance.app"
```

该脚本不会打开原版界面或设备连接，最后保留 a40 隔离 App、事务 journal 和备份供检查；保留正式客户端运行状态。测试 feed / 测试签名密钥与生产无关，临时目录结束即清理，不能复用为发布源。单独恢复入口：

```bash
python3 -m gmssh_windows_bridge.macos_native_update \
  --isolated-root "$GMSSH_ACCEPTANCE_ROOT" \
  --app "$GMSSH_ACCEPTANCE_ROOT/GMSSH Native Acceptance.app" --recover-isolated
```

通过标准：默认 macOS 路径测试全部通过；两种标识分别在独立复制件验收；更新 / 回退前后配置摘要、vendor 摘要、主程序 UUID 不变；新版本和恢复版本 deep codesign 通过、probe nonce / PID / 版本符合；重复操作不启动额外业务；原版客户端、Keychain、SMB 和配置没有改动。若来源 GPU Helper 仍存在既有签名失败，工具会在复制前拒绝；需要本机提供有效来源，不能改标识或弱化签名检查。

## 完成标准与硬阻塞

本阶段代码、便携故障测试和交接已完成；新增本机验收入口没有在 Linux 冒充原生通过。剩余条件如下：

1. **Mac / Windows OS 验收**：按上文跑默认临时路径、codesign / Electron、Win32 / WinForms / DPAPI。缺原生 OS 和有效签名来源是当前执行环境的硬限制。
2. **首次接入维护锁**：现用旧 wrapper / 核心不能假定认识新锁。受控 bootstrap 与版本 / 协议兼容确认后才能讨论现用安装切换；生产安装未获授权。
3. **实验与外部会话观察**：缺少所有外部实验的可信来源，不具备自动维护准入条件。实际系统必须接入明确的实验观察协议或采用人工确认维护流程；当前没有接受假空闲。
4. **发布信任和持久调度**：未配置生产签名、下载源、后台任务或真实安装路由。需要具体发布政策和新的生产授权后才能启用；目前应用仍仅可准备更新。
5. **真实核心断连 / 恢复**：当前 native probe 不验证已登录服务会话。正式核心重启会有断连边界，需本机单独测试协议兼容、重连、传输提交 / 备份恢复和结果未知状态；绝不重放终端 / AI / 实验副作用操作。
6. **GitHub CI**：账户侧解除限制并真正运行步骤后另记结果，本轮未改账户。

以上边界不是两端自动更新已经可用。当前交付提供默认关闭、可执行的隔离原生适配器及保守准入保护；不应据此直接在正式客户端或 225 开启无人值守升级。
