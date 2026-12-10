# Codex 云端开发交接

## 代码入口

仓库：`xinxinzai98/gmssh-windows-bridge`；云端开发入口为默认分支 `main`，新任务从主线建立独立工作分支。当前准备 `0.4.0a45` P1 Alpha 候选，基线 `b184b9e4` 已合入原生桌面入口、Windows 保留服务安装、连接稳定性、Mac 更新器恢复与统一托盘面板。本轮只做本地版本、文档与候选包自检，不代表公开 Release 或设备验收。

已纳入单 App 构建：从使用者已安装的原版导入未修改资源，增强端运行时使用包内 `vendor.asar`。首页已移除极目账号登录、账号云同步、顶部版本提示和独立工作区按钮；设置移到左下角，文件中心按钮颜色已修正。设备认证、终端、桌面和文件功能继续保留。

## 准备环境

按[官方 Codex Cloud 环境指南](https://learn.chatgpt.com/docs/environments/cloud-environments)在设置中创建或选择仓库环境，准备后发布环境供后续任务使用。把下面的安装命令作为环境的 Install script；仓库中的脚本不会自行配置账号侧环境。已安装 Chromium 和 Python Playwright 的云端环境可运行合成浏览器检查和截图；这不提供本机 Computer use，原生界面验收继续在本地进行。

建议 Python 3.12+、Node.js 22.12+ 和 npm。PATH 中需有支持工具链自动选择的 Go（1.21+）；脚本通过 `GOTOOLCHAIN=go1.27.2` 使用与仓库工作流相同的工具链，缺少时由 Go 官方机制获取。安装阶段需要访问 Python/npm 软件源及 Go 工具链源；开发不需要真实设备地址、密码、OpenAI API key 或远程服务 token。

```bash
bash tools/cloud_setup.sh
```

安装会建立 `.venv`、安装 `.[desktop,ai]` 和 `desktop-web/package-lock.json` 锁定的前端依赖。已有环境可用 `GMSSH_SETUP_PYTHON` 指定 Python 可执行文件；依赖不变时复用准备好的环境。

检查命令：

```bash
bash tools/cloud_check.sh quick
bash tools/cloud_check.sh full
```

`quick` 覆盖启动器打包、源码净化、启动/更新拦截、Windows sudo 分流与工作区回归。`full` 增加全量 Python、TypeScript/Vite 构建、串行 Node、Go 解包/接入组件和回环 HTTPS 的 Python/Go AI 联调。可用 `GMSSH_TEST_PYTHON` 指定已有测试解释器。前端构建会重建生成资源，提交前检查生成资源与源码是否同步。

桌面工具栏的浏览器检查另行运行，先完成前端构建；命令不会自行安装浏览器或依赖：

```bash
python3 tests/workspace_toolbar_browser.py --output /tmp/gmssh-workspace-ui
```

该检查使用两个临时回环服务验证工作区与真实构建查看器的跨来源交互，输出合成截图及检查结果。覆盖单行工具栏、窄窗口菜单、视图切换、权限和会话复用，结束后关闭服务；不建立真实桌面连接。

原生 RustDesk 入口另有合成浏览器检查（需要同一 Python 环境可导入项目依赖与预装 Playwright，以及本地 Chromium）：

```bash
node --experimental-vm-modules --test tests/test_native_desktop.cjs tests/test_launcher_startup.cjs
python tests/native_desktop_browser.py --output /tmp/gmssh-native-entry
```

先构建前端。浏览器检查从合成初装 ASAR、现有 `macos_update.py` 原位更新及回退结果中提取入口资源，实际渲染并验证配置、恢复、误唤起、失败、分屏和终端；输出资源摘要、检查记录及宽/窄窗口截图。回退使用本地 Git 对象 `69d09ab2dcfb0c852a7e81a56b53e72a9e5a85a2` 的历史 a38 入口；可用 `--legacy-ref` 指定另一份本地旧提交，不自动拉取。所有设备、签名和原生交接均为夹具；不启动真实 Mac App，不连接设备。更新器仍仅支持原有的两个 a38 标识，未放开 a39/a40 同版本刷新或其他升级来源。

测试使用合成设备、临时文件和回环接口；大文件测试也会在临时目录创建合成数据。Windows PowerShell、DPAPI、真实挂载目录等平台项目在条件不满足时跳过；不要用跳过后的通过结果替代 Windows 或 Mac 实机验收。云端环境还需实际执行这些命令，本轮本机检查不能证明云端已经运行成功。

## 后续边界与待办

- 真实连接配置、密码、钥匙串、证书、主机密钥、现场截图和运行目录保留在本地，不上传到仓库或云端环境。
- 普通开发只改源码、构建和合成检查；不复制完整 App，不安装 Windows 包，不连接或操作任何现用设备。本地仍保留原版作为回退，云端任务不能清理它。
- 用户截图已明确“两行合成一行”指设备工作区导航和 Windows 桌面控制栏；桌面模式使用单行，原生顶部标签和分屏入口保留。云端合成检查与本机验收分别记录。
- Mac 原生菜单仍有原版名称。`CFBundleName` 参与 Electron helper 定位，应先分析并补回归，不能只改字符串。打开增强端不代表所有原版基座版本均已兼容。
- 保留自动更新覆盖保护和认证/权限边界。完整 `.app` 包含原版资源，公开交付仍只提供自有源码与构建工具，不能把当前安装结果直接作为通用下载包。

可直接用于下一次云端任务的交接提示：

> 从 `main` 建立工作分支，继续 GMSSH 增强扩展开发。先读 `AGENTS.md`、`CONTRIBUTING.md`、`docs/cloud-development.md` 和相关验证记录，运行 `bash tools/cloud_check.sh quick` 建立基线。只做源码、构建和合成回归，保持一个增强 App 的架构，不引入本机配置或凭据，不连接真实设备、不部署。桌面工具栏的合并范围已由截图明确，相关改动补跑浏览器检查；Mac 菜单旧名称与 Electron helper 的关系仍待分析。提交前运行相关检查及 `full`，区分通过、平台跳过与待实机验收，更新必要说明并提交 PR，不直接改 `main`。
