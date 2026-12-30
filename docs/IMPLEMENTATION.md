---
type: reference
title: "Windows 实现说明"
tags: [project-docs, reference]
intent: "Windows 实现说明"
---

# Windows 实现说明

本文描述当前私有补丁版的 Windows x64 运行契约。仓库只构建和发布
`x86_64-pc-windows-msvc`；`src-tauri/shared/` 只承载真正中性的文件格式、协议和
账号生命周期逻辑，Windows 行为放在 `src-tauri/win/`。

## 数据位置

- Codex 根目录：`%CODEX_HOME%`；未设置时使用 `%USERPROFILE%\.codex`。
- 当前账号：`%CODEX_HOME%\auth.json` 与 `%CODEX_HOME%\profile.json`。
- 账号备份：`%CODEX_HOME%\account_backup\<profile>\`。
- 当前账号提示：`account_backup\.current_profile`；profile 活跃提示：各 profile 下的
  `.active_profile`。两者都只是路由提示，不是账号身份证明。
- 自动快照：`account_backup\_autosave\<timestamp>\auth.json`。
- Windows runtime：`account_backup\windows\`，包括 `install_state.json`、
  `quota_cache.json`、`login_runtime`、`refresh_runtime`、`codex_switch_cli.exe` 和重启日志
  `restart_log.jsonl`（满 64 KiB 轮转为 `restart_log.1.jsonl`）。
- Windows 命令 shim：`%CODEX_HOME%\bin\codex.cmd`。
- 已停用统计功能的历史数据可能仍位于 `account_backup\openai_usage.sqlite`、归因 JSONL
  和 `%CODEX_HOME%\usage_evidence\`。当前运行时不读取、不更新也不自动删除这些文件；
  历史系统目录仍从 profile 扫描中排除。

`account_backup\macos` 仍被 `paths.rs` 排除，是为了让旧数据目录不会重新显示为账号；
它是兼容旧数据的过滤项，不是当前运行时目录，也不会被创建或写入。

## 运行时边界

- Windows UI 壳位于 `src-tauri/win/front/`，共享前端桥接位于 `src-tauri/shared/front/`。
- Windows runtime adapter 位于 `src-tauri/win/runtime/`，负责安装、CLI spawn、登录、
  Store 进程生命周期和窗口控制。
- `src-tauri/shared/runtime/` 负责 profile、metadata、路径、ChatGPT API、app-server、
  quota cache 和错误模型；`src-tauri/shared/commands/` 是 Tauri command
  边界。
- 应用不启动本地 HTTP backend；更新检查使用 Windows PowerShell 请求版本 JSON。

## 首次安装与初始化

`codex_switch.exe install` 和桌面首次启动都会确保 `account_backup` 存在，创建默认
`a`–`d` profile，并从 `examples/account_backup/demo/auth.json.example` 填充占位文件。
若 live `%CODEX_HOME%\auth.json` 存在，会先保存到 `a\auth.json`，再以身份检查结果设置
当前 profile。安装过程记录可运行的真实 Codex CLI 到 `install_state.json`，不会把管理的
shim 当成真实 CLI。

## Profile 切换

切换前必须满足：profile 名称通过 `validate_profile_name`；目录是真实目录而非 symlink
或 Windows reparse point；目标含普通文件 `auth.json`；被管理文件不是目录或其他特殊文件。

事务顺序如下：

1. 通过原生 Win32 进程快照按 Store 包身份与 AppUserModelId（仅 `!App` / `!Skydive`，
   排除浏览器托管的 `!CodexChromeNativeHost` 与外部别名 `!CodexCoreCommandRunner`）发现
   Codex 桌面进程，并在操作前用已打开句柄复核包身份与 AUMID。对已验证的 `ChatGPT.exe` 先发
   `WM_CLOSE`，在有界等待后按 UI 宿主优先顺序处理剩余受管句柄；退出和初始空状态都要求连续
   两个空快照。
2. 读取 live `auth.json` 身份，按 `account_id` / 规范化 email 查找实际所属 profile。
   marker 只有在身份匹配、或确实是空占位槽位时才可使用；身份已知但未管理时拒绝写回并
   清理活动提示。
3. 快照 root 的 `auth.json`、`profile.json`、`config.toml`、markers、profiles index 和
   目标 profile 的受管文件。
4. 把旧账号态写回身份解析出的 profile，保存时间戳 autosave；再把目标 profile 的
   `auth.json` / `profile.json` 覆盖到 live root，并同步其 Base URL 和 markers。
5. 提交后再次观察 Store 进程。若进程在提交期间重现，在有界重试内重新静默并写入目标态；
   超出预算返回 `APP_RESTART_RACE`。
6. 任一步失败时先再次静默，再恢复完整快照和 profiles index。恢复不完整返回
   `SWITCH_RECOVERY_FAILED`，不自动重开 Codex；成功提交或完整回滚后最多调用一次 relaunch。

profile 切换只管理 `auth.json`、`profile.json` 和按 profile 配置的 Base URL。不会整棵复制
`skills`、插件/cache/sqlite、sessions/jsonl、`AGENTS.md`、`rules`、`memories` 或其他
全局运行态；profile 中残留这些条目也会被忽略。login/refresh runtime 可以重建，但必须
保留上游共享的 `plugins`、`cache`、`sqlite`，自动 prune 只清理隔离状态。

## 登录、CLI 与 quota

- `login_browser: "edge"` 是唯一的定向浏览器开关：通过 `codex app-server` 打开用户正常
  Edge 状态，不传 `--user-data-dir` / `--new-window`，写入前必须比较 OAuth 身份，防止
  浏览器当前账号覆盖已知 profile。
- 浏览器或设备码授权成功后把实际路径写入 `last_authorization_method`，账号卡片据此显示
  最近授权方式。该字段只在成功提交后更新；旧 metadata 缺字段时保持未知，不能从
  `login_browser` 反推；可取得 `account_id` 时同时绑定 workspace，避免同邮箱的身份漂移
  沿用旧徽标。
- 未设置 Edge metadata 的 profile 使用普通 `codex login`，保留上游默认行为。
- CLI resolver 按手动 override、`install_state`、PATH、nvm-windows、fnm、asdf 和常见
  Windows runtime 顺序探测，每个候选都用 `codex --version` 验证；失效的缓存 shim 不会
  继续使用。版本管理器扫描只读取受限的直接版本目录，不做全盘递归。
- ChatGPT API 以及 `codex login` / `codex app-server` 子进程共用代理解析：
  `CODEX_SWITCH_PROXY_URL` 优先，其次依次读取大小写形式的 `HTTPS_PROXY`、`ALL_PROXY`、
  `HTTP_PROXY`；空值跳过，全部缺失时使用 `http://127.0.0.1:10808`。Rust HTTP client
  收到非法代理 URL 时返回 `CODEX_SWITCH_PROXY_INVALID`，不会静默改为直连。内嵌 WebView
  的 `--proxy-server` 仍是 `tauri.conf.json` 中的构建时参数，不随该环境变量动态变化。
- plan 持久化来源：官方 `/wham/usage` 的 `plan_type` 是首选 live 值，app-server 返回的套餐
  只可作为没有官方 API 套餐时的 fallback；OAuth `id_token` claim 只用于初始或没有 live 结果时。
  已确认的 ChatGPT API 套餐不会被 app-server 或后续 metadata hydration 中滞后的 `id_token` 覆盖。
  卡片刷新和后台 bulk refresh 保持 OAuth
  惰性，只在 access token 过期、临近过期或 usage 返回 401 时轮换授权。quota 优先走 ChatGPT
  Web API，必要时使用 app-server `account/rateLimits/read` fallback。UI 显示 provenance 和
  观测时间，低于阈值只告警，不自动切换。`/wham/usage` 的 5 小时与周额度按
  `window_minutes` 或 `limit_window_seconds` 的实际窗口时长归位，不依赖 primary/secondary
  槽位顺序。
- `/wham/usage` 提供重置卡可用数量，`/wham/rate-limit-reset-credits` 补充每张卡的
  `granted_at` / `expires_at`；前端固定按 `Asia/Shanghai` 显示到秒。session JSONL 快照只能在当前
  profile 激活后且严格更新时才能合并；即使它缺少重置卡字段，也不能覆盖已存的官方重置卡。切换前写回遵循同一合并规则。
  详情接口失败不丢弃已成功取得的主 quota，401 明确归因为凭证失效或 Authorization header 无效。响应中的
  卡片 ID 不进入模型、缓存或日志。
- 账号页支持本地搜索、动态套餐筛选和显示数/总数；additional/model-specific 配额保留
  unknown/stale 语义，Spark 噪声行默认隐藏，显示偏好只写浏览器 localStorage，不写入账号
  凭据或 profile 配置。服务端没有报告 additional 配额时不显示空占位状态。

## 更新检查

`check_update` 只请求版本 JSON，比较语义化版本并返回 `release_url`、notes 和
`local_patch_required`。Windows 请求默认尝试 `pwsh`、再尝试 `powershell`，可由
`CODEX_SWITCH_POWERSHELL` 指定路径。

更新弹窗只提供“稍后”和“查看发布说明”。本地补丁版发现上游新版本时明确提示：先把上游
tag 合并到本地源码、保留补丁并重新构建，再替换已安装文件。应用没有 updater 依赖，不
下载公共 exe，不安装或覆盖上游二进制。

## Codex 手动重启

仪表盘前列的“重启 Codex”、CLI `restart` 与桌面「重启 Codex.lnk」共用同一套 Windows Store
包作用域生命周期锁。后端先验证并退出受管包进程，确认稳定空快照后只启动一次，并等待受管进程
重新出现；任一步失败都返回明确错误。前端执行期间禁用按钮并设置 busy 状态，防止重复点击。

无窗口入口走 `codex_switch_cli.exe restart`（与 GUI 同一 exe，靠 argv 分发）。成功无输出、
退出码 0；失败弹系统 MessageBox（含原始错误码）并退出 1。`install-shortcut` 在桌面写入固定名
快捷方式，目标为 `%CODEX_HOME%\account_backup\windows\codex_switch_cli.exe restart`；
`install` 不会自动创建。`uninstall` 删除该快捷方式。已初始化的 Codex home 不要为补快捷方式
再跑完整 `install`（会把 live `auth.json` 覆盖到 profile `a`）。

每次重启都向 `account_backup\windows\restart_log.jsonl` 追加一行 JSON，记录实际运行的 exe
路径与版本、走到的阶段（`lock` / `exit` / `launch` / `start` / `done`）、成败与错误码、
是否动用了强制结束（`forced_termination`）和耗时。重启失败时先看最后一行：`exe` 说明跑的是
安装目录的 exe 还是 runtime CLI 副本（同版本的本地重编不改版本号，是否同一构建要比对文件
哈希），`stage` 指出卡在哪一步。日志写入失败不影响重启结果。

日志只记上面三个入口发起的重启。Codex 的商店包自动更新时会强制关闭旧版（AppX 部署选项
`ForceTargetApplicationShutdownOption`），随后新版启动；这种重启不经过切换器，日志里没有记录。
遇到日志里找不到的重启，到事件日志 `Microsoft-Windows-AppXDeploymentServer/Operational` 按时间查
`OpenAI.Codex` 的 Register 记录核对（2026-11-07 实测一次）。

## Windows 构建与远端部署

本机替换安装版的主路径是：

```powershell
npm run build
npm run tauri:build:windows:portable
```

构建脚本会确认 `rustc -vV` 的 host 为 `x86_64-pc-windows-msvc`。替换安装版用
`npm run install:windows:local`：同一构建的 `codex_switch.exe` 和匹配的 x64
`WebView2Loader.dll` 一起写入安装目录，存在时同时覆盖 runtime CLI
`%CODEX_HOME%\account_backup\windows\codex_switch_cli.exe`（「重启 Codex.lnk」与 shim 运行它），
失败整套恢复；loader 通常位于
`target\x86_64-pc-windows-msvc\release\build\webview2-com-sys-*\out\x64\`。

远端桌面入口可能是 `.lnk` 而非 exe。部署必须先以 `-InspectOnly` 解析实时 `TargetPath`
和 `WorkingDirectory`，确认旧哈希后再把 exe + loader 上传到 staging，替换目标目录里的两份
文件和远端存在的 runtime CLI。正式替换只停止路径等于目标的 `codex_switch` 进程，runtime CLI
在运行时整次拒绝；复制或哈希校验失败会恢复部署前的整套备份，每次 `scp` 记入传输账本。通用参数
契约和回滚细节见 [`LOCAL_PATCHES.md`](../LOCAL_PATCHES.md)，设备快照见
[`windows-dual-host.md`](environments/windows-dual-host.md)。

本地 `npm run deploy:windows:remote-desktop` 默认通过 PATH 中的 `pwsh`（PowerShell 7）执行；
远端默认通过其 PATH 中的 `pwsh.exe` 执行部署脚本；没有该入口的设备必须显式传入
`-RemotePowerShellPath`，或设置 `CODEX_SWITCH_REMOTE_POWERSHELL_PATH`。不要把某台设备的
PowerShell 绝对路径写回通用发布脚本。
