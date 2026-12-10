# 低干扰更新：第一阶段交接（开发组件，未接入应用）

本页保留 a192bd5 阶段事实；后续实际接入、隔离切换与剩余限制见 [第二阶段交接](update-integration.md)。不要用本页的历史“未接入”描述替代最新状态。

2026-10-25。基线为 Windows UI 改版 `bbc6162f26eb6454a8bc8a7ec8429ab44db10b7b`，工作分支 `codex/update-preparation`，沿用之前的 UI 与 Mac 恢复修复。此阶段没有安装、启动或更新现用 App / 服务，没有推送、发布、上传文件、配置生产密钥或下载源，也没有注册后台任务。

## 本轮实际完成

`tools/update_agent/` 是无新增依赖的 Go 工作器和维护门控源码；`tools/build_update_agent.py` 可构建 Windows x64、Mac arm64 / x64 以及用于云端检查的 Linux 版本。已有 Python / Go / Node 运行环境复用，没有给 Windows 增加 Python 或 Node 运行时。

| 能力 | 本轮实现 | 边界 |
| --- | --- | --- |
| 下载准备 | `prepare` 命令可由调用者作为可取消子进程运行；有限时的 HTTPS、固定允许来源、限制重定向、流式写入；取消与超时区分 | Mac 启动器、Windows 托盘**尚未调用它**，没有自动检查周期、生产下载源或实际后台更新 |
| 来源与完整性 | Ed25519 签名验证、平台 / 组件 / 起始版本 / 协议范围 / 配置 schema 绑定；包和每个文件的 SHA-256 / 大小核对 | 无内置可信发布密钥。测试密钥仅在测试进程中随机生成，私钥不落盘，不是生产信任材料 |
| UI 独立包 | `windows-ui` 只允许且必须同时包含 `gmssh-agent.ps1`、`controller-panel.ps1`，拒绝夹带 Connect、配置或其他文件 | 只完成包边界和兼容检查；尚未停止托盘、切换 UI 或验证核心保持连接 |
| 暂存与恢复状态 | 专用缓存、OS 文件锁、原子记录替换、序号下限、重复包重新校验 / 复用；准备中断可识别并重新准备，失败保留上一份已验证 receipt | 不是安装事务，不承诺磁盘断电原子性。部分下载不续传，重试重新下载；中断残留不冒然清理，旧包保留待以后设计配额与清理 |
| 活动门控 | 默认未知即延后，维护窗口、观测时效、五秒 lease、任务进入 / 保留时段使用同一互斥锁；提交前再核对 generation 与有效期 | 仅协作式源代码接口，未接入真实终端、传输、备份、AI 或实验检测；不能用合成观测启动生产切换 |
| 安装与回退 | **没有实现**本阶段安装入口，所有结果固定 `canInstall:false` | 原生签名、退出 / 停服务、版本目录切换、启动健康检查、安装失败回退与真实配置迁移留到后续阶段 |

`prepare` 只操作明确选择的专用缓存，不执行下载内容，不调用 shell、PowerShell、安装器或系统服务。现有 a40 更新器及安装器没有接入此工作器。原有配置、控制器权限和终端默认值不变。

## 清单与信任约定

- 外层 JSON 仅包含 `keyId`、`payload`、`signature`，后两项为无填充标准 Base64。签名覆盖 UTF-8 字节 `GMSSH-UPDATE-MANIFEST-v1\n` 后拼接的**原始 payload 字节**，不依赖跨语言 JSON 重新序列化。拒绝重复 / 未知字段及过深嵌套。
- payload 绑定 `schema:1`、`product:gmssh-windows-bridge`、release、独立发布 sequence、platform、component、fromVersions、protocolMin/Max、configSchema、issued/expires、包 URL / size / SHA-256，以及逐文件 path / size / SHA-256。过期或未来清单、同序号不同内容、低于已接受或已安装序号、相同已安装版本及未知配置 schema 均拒绝。下载结束时再次核对有效期。
- policy 由调用者显式提供已信任的公钥和 HTTPS 来源、当前安装版本 / 序号 / 协议 / 配置 schema；不会从清单获取新公钥，也不从包自带摘要建立发布信任。没有可用 policy 时不联网。生产 policy 的保护、首次可信序号和密钥轮换仍需独立方案；不能把用户可写缓存作为未来管理员安装器的信任根。
- ZIP 必须与清单一一对应；拒绝额外 / 重复条目、大小不符、符号链接、路径穿越、Windows 设备名 / 流名、大小写冲突及不支持的路径。单包及展开总量上限均为 512 MiB、最多 2,000 个文件。缓存再次使用前重新验证签名及文件树，不根据目录存在判定成功。
- 缓存只接受本组件新建的标记目录，并绑定平台 / 组件；不把任意现有目录初始化为更新目录。校验 receipt / floor 损坏时停止，不重置版本下限。网络下载失败不能改写之前的 prepared receipt。更高序号已接受但准备中断时，较旧的可读缓存显示 superseded，不能被当作当前候选。
- 缓存写入使用 `os.Root` 约束相对访问，文件先写入暂存区再提升为按摘要定位的目录，记录先同步再 rename。进程崩溃后系统释放文件锁。Windows ACL、NTFS 持久性和 macOS 文件系统 / 签名原生验收未做；这些实现不等同断电后的安装回退承诺。

## 门控接入合同

`gate.go` 的 core 门控要求 terminal、transfer、backup、pairing、permissions、ai-command、ai-desktop、configuration、ui、external-sessions、experiment 的观测全部已知、无活动且不超过十秒。任务适配器必须把排队、校验、提交、兼容复制等未完成传输都计为活动；不能只统计网络传输字节。

`windows-ui` 的门控仍要求 UI 操作、权限保存、AI desktop worker、配置写入和实验状态已知 / 空闲，但可以在核心通道保持连接时准备独立 UI 切换。`begin` 与 `reserve` 互斥，保留时段内不接受新活动；`withLease` 在同一锁内再次核对 generation、窗口期限和观测，调用一次受控适配器回调，失败不重放。重复回调、失效 lease、确认后实验开始和过期观测均拒绝。

**这不代表已经排空真实应用。** 未来所有新任务入口、跨进程任务与外部实验保护必须遵守同一维护协议；只读一个“空闲”快照并不能阻止之后产生的新任务。现阶段不能把手工报告的 idle 用作生产许可。实验状态缺失继续延后，不以低 CPU、无键鼠输入或无桌面连接推断。终端与 AI / 实验命令绝不自动重放。

## 可复现验证

```bash
(cd tools/update_agent && GO111MODULE=off go test -race -v)
(cd tools/update_agent && GO111MODULE=off go vet)
python3 tools/build_update_agent.py --platform windows-amd64 --output /tmp/gmssh-update-build-windows
python3 tools/build_update_agent.py --platform darwin-arm64 --output /tmp/gmssh-update-build-arm64
python3 tools/build_update_agent.py --platform darwin-amd64 --output /tmp/gmssh-update-build-x64
```

构建要求 Go 1.27.2（与仓库现有工具链相同），输出目录必须尚不存在。`linux-amd64` 仅供云端命令行检查。构建清单记录源摘要与二进制摘要，并标记 productionConfigured / canInstall 均为 false；没有签名或安装动作。

临时 TLS 服务和 Ed25519 签名由 Go 测试在进程中建立，测试私钥不导出。夹具覆盖：签名失败、未知密钥、包 / 文件 / 缓存篡改、ZIP 边界、过期清单、重放、旧配置 schema 兼容 / 未知 schema 拒绝、错误平台 / 版本 / 协议、限时 / 取消、锁冲突、重复准备、写 receipt 失败、各暂存边界中断、真实子进程突然退出、门控未知 / 活动 / 竞态 / 过期、独立 UI 与核心文件隔离。`TestCrashChildFixture` 在普通套件中跳过，但由三个父用例实际启动子进程并在指定写入阶段退出。

`tools/cloud_check.sh full` 已纳入新 Go 套件，额外执行竞态检查。最终执行数量与日志摘要在本轮交付记录中；不把 Windows / Mac 交叉构建当成原生执行，也不把工作区测试当成 GitHub CI。

## 下一阶段完成标准

1. 接入真实客户端 / 托盘的生命周期、下载取消 / 状态展示和全部活动来源；默认仍不安装。确认实验保护由谁提供，未知状态持续延后。
2. 为 Windows 独立 UI 包提供停止托盘 / worker、版本切换、启动确认与回退适配器；验证核心 / SSH / 桌面连接不变，权限保存、UAC、剪贴板与既有配置不受影响。
3. 为 Mac App / Python 环境和 Windows 核心各实现持久安装事务、维护预约、新任务拒绝、健康检查与失败恢复。覆盖实际中断、重复升级 / 回退、签名失败、已运行进程、配置迁移前后兼容和断电恢复；不能复用本阶段下载 receipt 冒充安装提交记录。
4. 实验 / 终端退出或暂停需用户明确决定；重连只恢复连接，文件按现有重新授权 / 校验流程续传，未知命令只查询结果。新旧版本能力协商和证书 pinning 保留。
5. 生产签名身份、可信下载源、policy 保护、自动安装策略、持久任务和真实设备安装仍需另行授权。本轮没有这些材料，也没有将其当成开发阻塞：第一阶段可独立完成，后续原生验证不能由 Linux 合成测试替代。
