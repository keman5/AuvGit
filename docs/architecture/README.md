# AuvGit 架构地图

盘点基线为 `9db0f6d`。本页记录现状、计划中的边界和需要实测的契约，供不同开发者选择彼此独立的改动。每批结果记录在 [进度](progress.md)，取舍记录在 [决策](decisions.md)，剩余工作列在 [任务池](backlog.md)。

## 运行边界

```mermaid
flowchart LR
  Workspace["macOS AuvGit · SwiftUI / AppKit"] --> Core["GitCore · Git 操作与领域规则"]
  Workspace --> Localization["AuvGitLocalization · strings 资源"]
  Workspace --> SwiftTerm["SwiftTerm · 本机 PTY"]
  Core --> Git["系统 Git · 索引 / refs / 工作树"]
  Core --> Native["文件系统 / 进程环境 / 本机配置"]
  Codex["Codex 宿主"] --> Web["MCP App · CodeMirror / xterm"]
  Web --> Tools["MCP stdio · 工具及参数契约"]
  Tools --> Plugin["Node · Git / 比较 / 项目 / 终端"]
  Plugin --> Git
  Plugin --> Local["插件本地配置 / node-pty"]
  Plugin --> CodexCLI["Codex CLI · project/list"]
```

SwiftPM 目标图由 [Package.swift](../../Package.swift) 定义。桌面端和 Codex 插件独立发布，运行时对接的共同契约是 Git 仓库。插件通过 stdio 向宿主暴露工具与资源，启动入口、包清单及兼容格式属于独立的发布契约。项目列表可经 Codex CLI 读取，插件自身配置由服务端管理。插件角色和行为见 [插件说明](../../plugins/auvgit/README.md)。

## 状态所有权

| 状态或规则 | 当前所有者 | 边界与观察点 |
| --- | --- | --- |
| HEAD、refs、工作区、索引与冲突阶段 | 系统 Git 和本地文件系统，桌面以 `GitRepository` 读取、修改 | 所有写入必须对预期状态做相应复核。不同操作可有不同的复核范围 |
| 命令执行、环境及进度 | `GitProcess`、有界进程与流式读取路径，`GitRuntimePreferences` | 需分别审计原始输出、用户日志、超时和进度。凭据处理独立核对 |
| 远端、重试、认证 | GitCore 负责远端和 Git 操作，`RemoteAuthenticationCoordinator` 负责桌面凭据选择与认证交互，Store 负责首次推送流程 | Keychain、Git credential helper、SSH agent 与临时凭据的生命周期分别验证 |
| 当前项目、文件和历史选择 | `WorkspaceProjects` 管活跃项目；`RepositoryStore` 管各工作区和 Log 的视图状态 | 使用项目切换、大仓库响应、外部刷新测试约束。缓存和选择写入仍集中于大 Store |
| 会话及展示缓存 | `RepositorySession` 持久化结构、`RepositoryPresentationCache` 冷启动、Store 的历史快照、`RepositoryReadCoordinator` 合并读取 | 持久化会话与可丢弃缓存有各自的恢复、失效与期限语义 |
| 文件事件监听与自动刷新 | `RepositoryFileRefresh` 管监听与事件批次，`RepositoryStore` 决定读取范围和发布时机 | 切换或关闭仓库会停止旧监听。应用失活时取消待处理批次 |
| 对比源、草稿、撤销和冲突 | GitCore 的 `FileComparisonSnapshot` 与路径检查，`FileCompareSession` 管编辑草稿，TextKit 管撤销/光标 | Git blob 身份、磁盘字节、用户显示编码、暂存与标记解决分别验证 |
| 视觉、焦点、键位和本地化 | `AuvGitStyle`、原生列表/比较组件、`KeyboardShortcuts`、`ShortcutRules`、`L10n` | 原生焦点和离屏布局测试约束控件行为。打包有预检，资源按语言表维护 |
| 插件项目、命令、终端、工具契约 | `projects.mjs`、`commands.mjs`、`terminal.mjs`、`tools.mjs` | 本机配置路径、面板上下文、项目隔离、MCP schema 和写入预检均有调用方 |
| 构建、安装和验证 | `scripts/build.sh` 管桌面应用及测试预设；插件使用 npm、Node 与各自发布脚本 | 隔离迁移阶段使用后台测试，安装及真实宿主验收作为独立验证 |

## 边界演进

桌面 UI 通过领域 API 操作 Git，保留展示、选择和草稿状态。领域 API 负责解释版本、预条件与 Git 输出。Git CLI、磁盘、Keychain 和宿主属于基础设施端口。插件在 Node 内采用同样的依赖方向，并用跨实现契约说明产品共同语义。未来的共享实现先以同样的输入、输出、前置条件和发布可行性为依据。

每批改动列出旧入口、调用方、刻意保留的差异和防回归证据。把纯展示规则留在组件，把跨视图一致性规则移到其所属模块，避免为单个调用方增加一层转发。
