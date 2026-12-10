# 发布检查

## 0.4.0a45 P1 Alpha 候选

当前整理对象为 **0.4.0a45 P1 Alpha 候选（未发布）**，基于已合入 T1–T4 的 `main@b184b9e4`。本轮只在工作分支统一版本与文档，在隔离临时目录构建 wheel、Mac ZIP 与公开源码 ZIP，并检查 RECORD、SHA-256、完整资源和路径；不推送、不建 PR/tag/Release、不构建 Windows 安装器或操作设备。两种既有 a38 来源继续受原位更新、指纹及回滚保护；具体范围见[候选说明](release-0.4.0a45.md)。

普通使用者入口见[安装与接入](getting-started.md)。源码留在 Git；可执行安装包、源码 ZIP、wheel 与 SHA-256 清单放到 GitHub 的Alpha 预发布 Release。未来获授权发布时，范围只包含项目源码目录和新构建的通用附件，保留开发者现有环境。

- `tools/build_share_bundle.py` 从允许的源码目录创建导出包，排除用户配置、密钥、数据库、日志、应用副本和构建缓存。它检查开发者绝对路径、私钥格式和访问令牌格式；可用仓库外的私有字符串清单进一步检查已知设备信息。检查不代替人工审查。
- Mac ZIP 只包含本项目 wheel、首装／更新命令、依赖版本和说明。现有 0.4.0a38 更新复用其独立环境，备份自有组件、增强 ASAR、签名资源与主程序后替换，保留配置、原版资源和 UUID；失败恢复旧内容。使用者本机生成的 `.app` 属于安装结果，不作为通用附件。
- 公共 Windows 包使用 `--public-release --runtime-source microsoft`，强制 `LocalSubnet`、无指定电脑或预设设备模式，且不捆绑 VC++ 安装文件。0.4.0a33 在运行时核对既有服务后提供保留接入；保留模式不安装运行库。新装时已满足要求的运行库直接复用，否则从固定微软 HTTPS 地址获取并核对 SHA-256 和签名。
- 未取得对应许可时不发布完整原版 GMSSH Mac 程序。0.4.0a34 固定使用 RustDesk `1.5.1+68` nightly 引擎，保持原文件，旁边提供 [AGPL-3.0](https://github.com/rustdesk/rustdesk/blob/53996e3c404ea5083df0775057e4149e49102084/LICENCE) 与[对应源码和构建说明](https://github.com/rustdesk/rustdesk/tree/53996e3c404ea5083df0775057e4149e49102084)，包括引用的子模块。微软运行库的[再分发限制](https://learn.microsoft.com/en-us/cpp/windows/redistributing-visual-cpp-files)是公共包改用官方获取的原因。

本轮 Mac / wheel / 源码候选导出（wheel 先从干净公开源码副本构建，输出目录必须是仓库外的新目录）：

```bash
python tools/build_share_bundle.py --check-only
python tools/build_share_bundle.py \
  --wheel /path/to/clean-wheel/gmssh_windows_bridge-0.4.0a45-py3-none-any.whl \
  --output /path/to/new-a45-candidate
```

以下 Windows 完整包构建命令只供后续单独获授权、备齐固定依赖与验收条件时使用：

```bash
python tools/build_share_bundle.py --check-only
python tools/build_windows_connect.py --output /path/to/new-connect-helper
python tools/build_windows_setup.py --public-release --runtime-source microsoft \
  --openssh-installer /path/to/verified-openssh.msi \
  --rustdesk-installer /path/to/verified-rustdesk.exe --desktop-engine /path/to/verified-engine \
  --connect-helper /path/to/new-connect-helper \
  --output /path/to/new-public-windows.zip
python tools/build_share_bundle.py --wheel /path/to/current-wheel.whl \
  --windows-bundle /path/to/new-public-windows.zip --windows-setup /path/to/current-setup.exe \
  --output /path/to/new-share-folder
```

构建 wheel 应将允许导出的源码放在本机系统临时目录中，避开云同步目录，避免旧 `build/lib` 及同步冲突副本进入包。前端先在该目录重建并核对，再生成 wheel；导出器仍需逐文件拒绝多余内容。公共清单只记录版本、相对文件名和校验值；设备验收的截图、真实连接文件与本机路径留在仓库外。

0.4.0a10 的接入组件由 `tools/windows_connect/` 的标准库 Go 源码编译，构建时核对可执行文件与源码摘要。公开包不得携带 `connect-meta.dat`、`connect-password.dat`、`connect-identity.dat` 或真实连接码。升级只替换程序文件，保留私有状态；先停止本程序的接入任务，失败时回退程序、任务和新增防火墙规则。连接码实机验收与此前的 0.4.0a9 验收分开记录。

## 两端交付

GitHub 应同时提供 Windows 服务端和 Mac 增强控制端。只发 Windows 安装包，原版 GMSSH 用户无法获得新增的首页、桌面标签和文件工具栏。

| 对象 | 交付方式 | 依赖与当前状态 |
|---|---|---|
| Windows 服务端 | `GMSSH-Windows-Setup.exe` 与本项目源码 | 0.4.0a34 保留模式已完成备份升级、实际卸载、重装恢复；原账号、服务、凭据和独立授权保留。重启与改密等设备证据见[验证记录](validation.md)，不把已有系统组件的验收视为纯净系统首装证明 |
| Mac 增强端 | `gmssh-windows-bridge` wheel、前端源码、本地启动器构建工具 | 依赖用户安装的原版 GMSSH 2.0.4；已核对独立验收环境中的 CLI/MCP 和管理端重开恢复，通用安装结果仍依赖用户本机的原版基座与权限 |
| 私有验收包 | 按指定设备生成的启动器或账号工具 | 包含本机路径或设备配置，仅供相应设备使用，不作为通用 Release 附件 |

Mac 构建器从已安装 GMSSH 导入运行框架和未修改的原版 `app.asar`，将后者放在同一个增强 App 的 `Resources/vendor.asar` 中；首构建需要原版，新的增强端运行不再从另一份 App 读取资源。对应解包目录和 ASAR 完整性元数据一起保留，官方登录回调交给包内原逻辑处理，原版更新覆盖保护仍有效。设备配置、Python 运行环境和钥匙串沿用各自路径，不随应用资源合并。旧配置的绝对 `vendorAsar` 路径仍兼容，但它继续依赖对应原版；没有迁移验证时不要移动旧版依赖。

**生成的完整 `.app` 仍包含原版运行组件，不能因为包装代码是 MIT 就视为可以公开再分发。** 应先发布自己的源码和构建/安装工具；公开完整应用前核对原版许可或取得明确授权。此次核对官方仓库的 license 元数据及本机 2.0.4 包元数据，没有据此建立完整应用再分发许可。单 App 的源码检查、离线包检查和真实客户端验收需分别记录，不能以模拟协议回调代替真实网页登录。

增强启动器保留官方版本查询，但首页不再显示顶部版本提示；仍拦截官方升级横幅、包下载、安装请求及 macOS 原生安装器，避免官方 `.app` 替换增强入口。原版 GMSSH 本身不受影响。2026-10-14 官方动态接口和对应安装清单确认 2.0.5 可用，发布于 2026-10-13；基座完整验收记录仍以 2.0.4 为准，较新基座能够启动不代表全面兼容。升级基座需先在隔离目录重新验收本机桥、sudo 分流、终端启动指纹、原生卡片和桌面标签，再发布配套增强包。

Mac 开发预览使用本地 ad-hoc 签名。更新后须在真实应用中验收局域网连接：终端直连成功不能代替应用授权检查，后台子进程也归属启动它的 App。Apple 建议使用其签发的代码签名身份来可靠跟踪应用，并记录了多个版本并存时的权限显示问题；详见 [TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)。保留有效的唯一主程序 UUID，不修改系统隐私数据库，也不通过更换启动主体代替正常授权。

预览构建与应用安装分开处理；同一标识的旧预览版不应一直保持系统注册。2026-10-14 的一次更新在权限已允许时出现应用内 errno 65，按明确授权撤销 5 个旧预览版注册、刷新当前版后恢复，并完成真实界面文件往返验收。回退文件仍可保留；重新打开旧副本会再次注册它，不能把清理注册当作一次性的永久修复。

Windows 内部引擎保留 RustDesk 的原始二进制，不声称自己实现或获得 RustDesk 全部能力。0.4.0a34 的依赖清单固定官方 asset `657923634`、安装文件 SHA-256、104 个文件的清单摘要及实际构建源码 `53996e3c404ea5083df0775057e4149e49102084`。对应上游构建是 [39347293462](https://github.com/rustdesk/rustdesk/actions/runs/39347293462)；`nightly` 标签指向较早源码，不能作为该二进制的源码版本。通过 asset API 取得文件时使用 `Accept: application/octet-stream`；下载结果不匹配时停止，不能更新哈希后直接发布。公开捆绑版本时须保留实际版本的源码获取方式、许可与版权通知。本项目自己的 MIT 许可不替代第三方许可。

公共导出会同时检查 Python 项目版本、wheel 元数据和完整包文件、Windows 配置版本、每份 Windows 脚本与图标/许可、离线 OpenSSH、依赖清单与内置引擎的逐文件哈希，拒绝新版本文件名里夹带旧组件、缺件、重复件或额外文件。保留模式升级仍不覆盖用户原有桌面引擎；旧引擎的自动解锁能力需另行核对和授权升级。

## 本地验收与公开发布

1. 仅从仓库根目录构建和发布，不提交仓库外的设备资料、工作文件和运行环境。
2. 运行单元测试和构建；检查 wheel 包含 `collector.ps1`、`login.ps1`、`powershell.ps1`、`relay.py` 和 `background.py`。0.4 还须包含 `desktop.py`、当前 Web 静态资源及第三方许可。使用干净构建目录，核对 wheel 的哈希资源与当前静态目录一致，避免 `build/lib` 留下旧 JavaScript。安装 wheel 后在独立目录执行 CLI，避免从源码目录导入而掩盖缺失文件。
3. 检查 `git status` 和待提交文件：不得包含账号密码、内网/公网真实资产地址、host_key、known_hosts、现场日志、虚拟环境、GMSSH 二进制或提取材料。
4. README 中区分实机验证与模拟测试。兼容客户端版本变化需要重新实测，不凭测试用假数据宣称兼容。
5. 创建仓库时使用名称 `gmssh-windows-bridge` 或自行选择；添加 MIT 许可证及非官方说明。不要声称获得 GMSSH 官方支持。
6. 开启 GitHub 私密漏洞报告功能，填写维护者信息。当前仍为 Alpha 版本；发布说明必须说明 sudo 标志是终端协议适配、仅验证 GMSSH 2.0.4，以及 SFTP 写权限范围。后台运行不等于开机自启动。

本地验证与构建：

```bash
python -m unittest discover -s tests -v
python -m pip wheel . --no-deps --wheel-dir dist
python -m pip install --force-reinstall --no-deps dist/gmssh_windows_bridge-0.4.0a45-py3-none-any.whl
python -I -m gmssh_windows_bridge --help
python -I -m gmssh_windows_bridge --version
```

本项目代码许可证为 MIT。构建、检查和本地文件交付与 GitHub 推送、创建 tag/Release 分开进行；远端 CI 的结果须从实际运行记录确认。

CI 的 Linux Go 任务还会安装本项目的 Python 桌面依赖，并运行 `python tests/ai_controller_integration.py --go go`，检查真实固定证书 HTTPS 上的两端协议。它只启动本机回环夹具，使用临时合成文件和授权，不连接设备、不读取钥匙串，也不代替 Windows 图形流程或设备权限撤销的验收。

## 候选交付清单

- `GMSSH-Mac-Setup-0.4.0a45.zip`：本项目 wheel、首装／更新命令、固定依赖和使用说明；不包含完整 App 或设备配置。首装入口保留已有同名 App，更新入口仅支持现有 0.4.0a38 独立增强端。
- `GMSSH-Source-0.4.0a45.zip`、同版本 wheel、说明和 `SHA256SUMS`：从允许的源码边界导出，逐项核对版本及内容。
- 本轮候选自检不构建新 Windows 安装器；不得将历史 Windows 附件重命名为 a45。重新发布 Windows 安装器时，另按上方两端依赖和原生验收流程构建核验。

从干净源码目录重建 Web 资源，核对其与提交候选相同，再构建 wheel 和 Windows helper。安装器与源码、离线组件、桌面引擎及隐私检查都通过后，才把附件列为本地可交付候选。源码改动后须重新导出，不能只换旧文件名或校验值。提交、推送、创建标签与 Release 仍按各自授权执行；a45 本轮没有触发远端 CI；此前主线绿色运行不能记为本次候选 CI 通过。
