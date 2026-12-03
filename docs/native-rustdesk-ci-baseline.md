# 原生入口候选的既有 CI 失败对照

本轮只修复原生入口的显式意图/权限回退问题，不改下列既有测试、PowerShell、Go 或编码逻辑，也不通过跳过、删断言或修改 fail-fast 隐藏失败。

原 main `dafaa219ee2d2426741cd6337fd28f74f8672f5e` 对照：
[run 47030126779](https://github.com/xinxinzai98/gmssh-windows-bridge/actions/runs/47030126779)，Windows 3.13 job `143992644237`。
首个候选 `368ca864bd3f17539beda5975ca5368cc77fc795`：
[push run 47029566004](https://github.com/xinxinzai98/gmssh-windows-bridge/actions/runs/47029566004)，Windows 3.13 job `143990776755`。

本地主代理读取两份完整日志逐项比对，确认下列 11 个用例的名称、类型及错误首行相同。本云环境通过 Actions API 核实了 run/head/job 状态；完整日志下载域受网络策略限制，日志错误明细来自主代理，不冒充本云环境独立下载的结果。

| 类型 | 用例 | 对照错误摘要 |
|---|---|---|
| ERROR | `test_posix_files_stream_resume_without_overwrite` | `OSError: Failure`；`tests/test_linux_files.py` |
| ERROR | `test_public_windows_export_checks_the_embedded_engine_and_dependency_pins` | `build_windows_setup.py` 按 cp1252 读取 UTF-8 文档导致 `UnicodeDecodeError` |
| FAIL | `test_create_lost_commit_response_never_claims_success_or_deletes_destination` | 中文文本编码断言；`tests/test_ai.py` |
| FAIL | `test_replacement_rejects_missing_or_ambiguous_including_overlapping_text` | `SOURCE_CHANGED` 与 `TEXT_NOT_UNIQUE` 不符；`tests/test_ai.py` |
| FAIL | `test_credential_feedback_distinguishes_success_failure_and_cancel` | `Successful save has no explicit confirmation` |
| FAIL | `test_runtime_download_without_real_network_or_installation` | `$PSScriptRoot` 为空，`Join-Path` 报错 |
| FAIL | `test_connection_code_guards_without_changing_system_settings` | `Get-FileHash` 命令不可用 |
| FAIL | `test_preflight_and_readiness_without_changing_system_settings` | `Get-FileHash` 命令不可用 |
| FAIL | `test_preserved_services_and_actions_without_service_changes` | `Get-FileHash` 命令不可用 |
| FAIL | `test_uninstall_and_reinstall_preserve_original_services_and_private_state` | `Get-FileHash` 命令不可用 |
| FAIL | `test_upgrade_and_rollback_touch_only_temporary_fixture_files` | `Get-FileHash` 命令不可用 |

后七项位于 `tests/test_windows_setup.py` 对应的 Windows 夹具。矩阵 fail-fast 连带取消 macOS 作业；这些取消不是 macOS 通过，也不是 macOS 原生验收。

Go 的 `TestRevocationClosesOnlySelectedControllersAndCancelsCommands` 曾在首候选 PR run
[47029709124](https://github.com/xinxinzai98/gmssh-windows-bridge/actions/runs/47029709124) 出现一次 `controllers_test.go:448: selected desktop stayed connected`。同一候选 push 和上述 main 基线的 Go 作业通过，本轮云端 full 也通过。该时序问题未定位，本 PR 未改 Go 文件或断言，不将其称为已修复或基础设施未执行。

若主矩阵仍无法完成 macOS，使用单独临时验证分支的标准 GitHub 托管 runner，固定 checkout 修复后的功能 head，独立运行本功能 Node、Python 打包/更新/回退及 Windows 兼容定向检查。该 workflow 不进入功能分支/main，不部署、不访问用户设备，也不使用项目 Secrets；准确 run URL 与被测 SHA 在 PR 和交接记录中报告。
