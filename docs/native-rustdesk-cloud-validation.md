# 原生 RustDesk 入口云端候选验证

本候选以 `dafaa219ee2d2426741cd6337fd28f74f8672f5e`（origin/main）为基线，选择性适配 11 月 3 日历史入口和合成夹具。没有移植旧 `macos_native_update.py`、更新维护模块或自建服务器路由，也没有提交附件原包。保留 0.4.0a40 源码版本，本阶段不发布安装包或 Release。

## 实际检查

环境为 Linux x86_64、Python 3.12.14、Node.js 24.19.0、Go 1.27.2。使用既有 `.venv`、锁定前端依赖、Chromium 和预装 Playwright；没有安装或启动 Mac/Windows 应用。所有设备和原生调用均为合成夹具。

| 检查 | 实际结果 |
|---|---|
| `bash tools/cloud_check.sh quick` | 退出 0；Python 11、Node 29 项通过，无失败或跳过 |
| `bash tools/cloud_check.sh full` | 退出 0；Python 213 通过、14 跳过；Node 188 通过、3 跳过；Go 连接组件 45 个顶层用例通过、1 个 fixture 跳过，解包用例通过；Python/Go 回环联调 10 项检查通过 |
| 原生模块、工作区和启动器定向 Node 测试 | 42 项通过；含实际工作区模块的 7 项显式意图/权限回退回归，以及来源/主 frame、参数、身份、权限、URI、失败和并发交接 |
| Mac 初装/更新定向测试 | 初装 5 项通过；更新 30 项通过（两个既有 a38 标识），含缺资源拒绝、签名失败恢复和显式回退；初装断言另行重跑，避免依赖 POSIX API 的跨平台测试问题 |
| `tests/native_desktop_browser.py` | 初装/升级各 33 项交互检查通过，历史回退界面 3 项通过；1440×900、420×700、360×400 的实际渲染、按钮可达性与横向溢出检查通过 |
| `tests/native_desktop_payloads.py` | 用 a38 Git 对象补齐旧 ASAR 保留模块/资源，确认更新后非选择资源逐字节保留；新 launcher 的相对 require 图完整，9 份 CJS 均经 Node 语法解析 |
| `python3 tests/workspace_toolbar_browser.py --output /tmp/gmssh-native-toolbar-final` | 62 项通过；保留原内嵌工具栏、窄窗口、跨来源消息和会话复用 |
| 前端构建/镜像 | TypeScript/Vite 构建通过；三份 public 入口脚本与随包镜像逐字节相同 |
| 本地 wheel | 使用现有构建工具构建，经过更新器的 RECORD/版本/路径校验，五份原生入口资源与源码逐字节相同；未发布 |
| `python tools/build_share_bundle.py --check-only` / `git diff --check` | 通过；目标注册表加入忽略及源码包排除规则 |

`full` 的 Python 跳过项需要 Windows/macOS；Node 三项需要真实 SMB 挂载。Go 的独立回环 fixture 在普通套件中跳过，由后续跨语言联调显式使用。Windows 专属 Go 文件受构建标签约束，没有在 Linux 执行。不把这些结果记为原生平台验收。

## 可重复的渲染检查

先 `source /workspace/.gmssh-cloud/activate.sh`，在仓库根目录构建前端。浏览器脚本需要同一个解释器同时能导入项目依赖和 Playwright；本次复用云环境预装的 Playwright：

```bash
npm run build --prefix desktop-web
PYTHONPATH=/opt/codex/runtimes/codex-primary-runtime/dependencies/python/lib/python3.12/site-packages \
  .venv/bin/python tests/native_desktop_browser.py --output /tmp/gmssh-native-entry-final
python3 tests/workspace_toolbar_browser.py --output /tmp/gmssh-native-toolbar-final
```

原生脚本执行实际的初装 ASAR 构建、现有原位更新和回退事务，模拟签名、运行环境与操作系统调用，再把提取出的真实入口资源交给 Chromium。历史回退脚本来自本地 `69d09ab2dcfb0c852a7e81a56b53e72a9e5a85a2` Git 对象。`payloads.json` 记录资源摘要；`results.json` 和截图记录交互及布局结果。没有真实设备、媒体连接或原生 RustDesk 启动。

## 已修复问题与边界

- 修复历史入口关闭 dialog 后异步 `close` 事件可能清除新设备选择的竞态；取消和保存同步使旧状态失效。
- 修复独立复审指出的权限回退阻合：在改写 mode 前保留调用者的显式桌面意图。保存的 terminal/split 在终端权限撤销时及非桌面操作权限回退进入概览；明确桌面请求仍检查 view。仅在最终解析布局为 desktop/split 时降级，获准的 saved terminal 必须恢复原终端且保留 terminal 偏好。新增 Node 回归在旧 `368ca86` 上复现误唤起、在旧 `dddfe08` 上复现获准终端被覆盖（7 项中 1 项失败）；最终 7 项通过。浏览器初装/升级分别覆盖两面、零误唤起与明确桌面恰好一次。
- 外部模式的 `show()` 不发起交接，恢复旧 desktop/split 布局转到概览；只有显式打开或保存并打开调用原生入口。
- 绑定摘要包含主机指纹、账号、SSH 端口和控制器 ID，并使用准确 machineId。只有主页面主 frame 可调用入口，权限和请求字段在主进程检查。失败不回退为媒体连接，也不记录为已连。
- 更新仅替换 launcher、原生模块及三个入口脚本，保留配置、vendor、其他 ASAR 条目和原回退事务。原有两个 a38 标识及版本限制保持不变，不支持把同版本 a40 客户端直接重复刷新；其他迁移来源需另行处理。
- 本轮功能合成检查通过。主工作流既有 Windows 9 failures/2 errors、fail-fast 取消及 Go 偶发撤销断言逐项见 [CI 基线对照](native-rustdesk-ci-baseline.md)，不冒充全平台 CI 成功。Mac LaunchServices 冷/热启动、官方客户端 URI 接收、真实身份/认证与画面、真实签名和安装升级仍待用户本机单独验收；独立托管 runner 的定向验证在 PR 中报告。

本候选交付固定 PR head 供独立复审，暂不合并；没有发布或操作真实设备。
