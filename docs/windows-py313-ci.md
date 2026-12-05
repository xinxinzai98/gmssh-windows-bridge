# Windows Python 3.13 CI 修复候选

基线为远端 main `df255d9ed37579d10b8f20cfc6c1d41a96bb424e`，从该提交建立本地分支 `fix/windows-py313-ci`。
失败明细由用户提供，来源为 [run 47033626796](https://github.com/xinxinzai98/gmssh-windows-bridge/actions/runs/47033626796)、Windows 3.13 job `144004289958`；云端没有下载 Actions 完整日志。
本阶段只提交本地候选，不推送、不建 PR、不改工作流或 main。

## 11 项对应关系

| 用户序号 | 原因与处理 | 文件 |
|---|---|---|
| 1 | POSIX 远端名 `report:?.bin` 无法直接落在 Windows 文件系统。SFTP 合成服务可逆编码本地存储名，列表仍返回原名；回归用例在各平台均启用该存储模式，保留续传、提交、下载及符号链接检查。保留原目标名称和无覆盖断言。 | `tests/linux_sftp_fixture.py`、`tests/test_linux_files.py` |
| 2 | 打包器按主机默认编码读取 UTF-8 中文文档。为文档及同一构建路径的 JSON/版本源码显式指定 UTF-8，保留输出 BOM、固定摘要和载荷校验。新增公共/非公共指南的 cp1252 默认值回归。 | `tools/build_windows_setup.py`、`tests/test_share_bundle.py` |
| 3 | 创建接口写入 UTF-8 字节，夹具却按 Windows 默认编码读取。改为逐字节核对 UTF-8，保留结果未知、摘要及不得删除目标的断言。 | `tests/test_ai.py` |
| 4 | `write_text()` 在 Windows 把 LF 转成 CRLF，夹具仍提交 LF 字节的摘要，生产校验因此正确返回 `SOURCE_CHANGED`。改为写入/核对确切字节，并同时覆盖 LF、CRLF、重叠匹配和缺失匹配；不放宽摘要检查。 | `tests/test_ai.py` |
| 5、7、8、10、11 | Actions 的 pwsh 父进程模块路径被间接传给 `powershell.exe`，影响 Windows PowerShell 5.1 的模块发现。测试子进程只移除继承的 `PSModulePath`，让 5.1 建立默认路径；不修改父进程或产品端模块限制。新增环境隔离检查及 Windows 原生哈希/凭据命令加载检查。 | `tests/test_windows_setup.py` |
| 6 | 原成功断言把底层异常和缺少提示合为一个错误，摘要不足以确定 5.1 的实际异常。凭据夹具同样使用上述独立模块环境，并拆出原始异常诊断；成功、拒绝、已保存但服务未就绪、取消及 SecureString 释放断言均保留。具体 Windows 异常及修复效果须由下一阶段实测确认。 | `tests/test_windows_setup.py`、`tests/windows-credential-feedback-checks.ps1` |
| 9 | 从文本创建脚本块会丢失生产文件的 `$PSScriptRoot`，使相对依赖加载失败。默认改为按真实文件路径 dot-source，保留显式 `ChecksSource` 注入接口和原下载/签名/安装模拟。 | `tests/windows-runtime-checks.ps1` |

没有修改生产文件流、AI 编辑逻辑、权限、固定主机身份、撤销、凭据存储、Windows 安装/代理模块白名单或任何测试跳过条件。前端源码与生成镜像未变。

## 云端验证

完整环境使用 Python 3.12.14、Node 24.19.0 和仓库指定 Go 1.27.2；复用现有依赖。
主机另有 Python 3.13.5，但没有项目依赖，本次未向它安装依赖，只运行其可执行的打包/环境定向用例。

| 检查 | 退出码与实际结果 |
|---|---|
| 修改前 quick | 0；40 通过、0 失败、0 跳过 |
| 相关 Python：AI、文件流、Linux SFTP、公开打包、Windows 测试入口 | 0；50 通过、0 失败、13 平台跳过 |
| cp1252/CRLF 主机默认值模拟，原有 3 个失败用例 | 修改前 1（2 FAIL / 1 ERROR）；修改后 0（3 通过） |
| Python 3.13.5 打包/测试环境定向 | 0；8 通过、0 失败、11 Windows 平台跳过 |
| 修改后 quick | 0；41 通过、0 失败、0 跳过 |
| 修改后 full | 0；Python 215 通过 / 15 平台跳过；Node 188 通过 / 3 真实挂载跳过；Go 接入组件 45 通过 / 1 按需夹具跳过，解包测试通过；Python/Go 回环联调 10 项通过；前端构建及源码包检查通过 |
| `.venv/bin/python tools/build_share_bundle.py --check-only` | 0；403 个公开源码文件检查通过，不生成安装包 |
| `git diff --check`，前端源码/镜像和工作流差异核对 | 0；无空白错误，前端及工作流无差异 |

补充探针使用独立目录中的官方 PowerShell 7.4.13 Linux 工具，下载包 SHA256 为 `59e5df675dacbfe45374c32c1bf2480168a33243423c9b19252d0476fd1b748c`。
实际解析两个改动的 PowerShell 夹具，执行默认加载分支并核对生产函数仍关联真实文件，再执行原运行库及凭据反馈断言，退出码为 0。
运行库的 Linux 探针仅为可注入源码补上源文件目录，并把不存在的 Windows SystemDirectory 映射至工具目录；下载、安装、签名和 UI 均沿用原模拟。该证据不是 Windows PowerShell 5.1、真实安装器或真实设备验收。

## 下一阶段

获准推送/开 PR 后，必须在固定候选 SHA 上执行标准 GitHub 托管 Windows Python 3.13（及其余常规矩阵），重点确认原 11 项全部通过，特别是第 6 项实际异常和模块环境处理效果。不能以本地通过或平台跳过声称主线 CI 已全绿。
Go 曾有的撤销时序偶发失败不属于本次改动；不修改或屏蔽它，若常规 CI 再现须单列。
本次不发包、不部署、不操作真实设备。
