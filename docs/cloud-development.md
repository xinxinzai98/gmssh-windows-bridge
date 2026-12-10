# Codex 云端开发交接

## 代码入口

仓库：`xinxinzai98/gmssh-windows-bridge`；云端开发入口为默认分支 `main`。截至 2026-10-25，PR #1/#2/#3 已合并，`v0.4.0a40` 已发布，main 为 `dafaa219`。新任务先核实最新远端状态，再从 main 建立工作分支；后续本地源码修复见 Changelog 的 Unreleased，不代表新 Release 或本机应用已经更新。

已纳入单 App 构建：从使用者已安装的原版导入未修改资源，增强端运行时使用包内 `vendor.asar`。首页已移除极目账号登录、账号云同步、顶部版本提示和独立工作区按钮；设置移到左下角，文件中心按钮颜色已修正。设备认证、终端、桌面和文件功能继续保留。

## 准备环境

低干扰更新源码在 `tools/update_agent/`。两端源码已接准备 / 状态，开发副本支持隔离事务；原生安装监督进程仍未接通，自动安装关闭。`full` 包含 Go 套件和两端实际适配层 → Go 工作器 → 临时签名 / 回环 HTTPS 的联调；可额外运行 `GO111MODULE=off go test -race`。最新接入边界和原生隔离步骤见 [update-integration.md](update-integration.md)。不配置生产源 / 密钥，不停启现用应用。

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

测试使用合成设备、临时文件和回环接口；大文件测试也会在临时目录创建合成数据。Windows PowerShell、DPAPI、真实挂载目录等平台项目在条件不满足时跳过；不要用跳过后的通过结果替代 Windows 或 Mac 实机验收。云端环境还需实际执行这些命令，本轮本机检查不能证明云端已经运行成功。

## 后续边界与待办

- 真实连接配置、密码、钥匙串、证书、主机密钥、现场截图和运行目录保留在本地，不上传到仓库或云端环境。
- 普通开发只改源码、构建和合成检查；不复制完整 App，不安装 Windows 包，不连接或操作任何现用设备。本地仍保留原版作为回退，云端任务不能清理它。
- 用户截图已明确“两行合成一行”指设备工作区导航和 Windows 桌面控制栏；桌面模式使用单行，原生顶部标签和分屏入口保留。云端合成检查与本机验收分别记录。
- Mac 原生菜单仍有原版名称。`CFBundleName` 参与 Electron helper 定位，应先分析并补回归，不能只改字符串。打开增强端不代表所有原版基座版本均已兼容。
- 保留自动更新覆盖保护和认证/权限边界。完整 `.app` 包含原版资源，公开交付仍只提供自有源码与构建工具，不能把当前安装结果直接作为通用下载包。

可直接用于下一次云端任务的交接提示：

> 从 `main` 建立工作分支，继续 GMSSH 增强扩展开发。先读 `AGENTS.md`、`CONTRIBUTING.md`、`docs/cloud-development.md` 和相关验证记录，运行 `bash tools/cloud_check.sh quick` 建立基线。只做源码、构建和合成回归，保持一个增强 App 的架构，不引入本机配置或凭据，不连接真实设备、不部署。桌面工具栏的合并范围已由截图明确，相关改动补跑浏览器检查；Mac 菜单旧名称与 Electron helper 的关系仍待分析。提交前运行相关检查及 `full`，区分通过、平台跳过与待实机验收，更新必要说明并提交 PR，不直接改 `main`。
