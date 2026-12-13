# AuvGit 架构重构计划（期 0–8）

状态：期 0（本文 + 指标基线）与期 1（Operation 管线）已落地；其余分期为蓝图，
每期独立可验收、行为保持（不改文案/布局/交互），不做大爆炸重写。
现状地图见 [README.md](README.md)，取舍记录见 [decisions.md](decisions.md)，
进度见 [progress.md](progress.md)。

## 基线（2026-12-13，main `6be46f2`）

| 指标 | 基线值 | 度量方式 |
| --- | --- | --- |
| 源码规模 | 189 个 Swift 文件 / 36,655 行（`Sources/`） | `find Sources -name '*.swift'` |
| `AuvGitApp.swift` | 2,468 行，67 个 `@Published` | grep |
| UI 层 `workflowRead` 直调 | 15 处（AuvGitApp 3、MainWindow 3、NetworkOperationsView 3、RebaseWorkflowView 2、其余 4 个文件各 1） | `scripts/check-architecture.py --metrics` |
| `store.operation(...)` 调用点 | 约 45 处（连同定义与内部调用共 48 处匹配） | grep |
| 全量测试 | 1,196 个；上一轮 2 个 GUI/时序 flaky，单独重跑通过 | `swift test` |
| 性能 | 6,001 文件仓库切换 66–93 ms；冲突预览冷布局 346 ms | 既有性能测试/实测 |

指标的机器可读输出：`python3 scripts/check-architecture.py --metrics`
（默认行为不变，仍只做边界检查并以退出码报告违规）。

## 目标分层

```
AppShell            窗口/场景/菜单/快捷键装配，不持有业务状态
  └─ Features       按功能切分的 View + ViewModel（History、Workspace、
  │                 Network、Compare、Settings…），只依赖 Application 层接口
  └─ Application    Operation 管线（期 1）、用例服务、错误 taxonomy、
  │                 SettingsStore 接口
       └─ RepositoryRuntime
  │                 单仓库运行时：单一快照 + generation、增量刷新变更集、
  │                 后台同步、文件观察、读协调
       └─ GitCore   Domain 模型 + 类型化服务 API（禁止 UI 拼 git 参数）
            └─ Infrastructure
                    GitExec（进程/超时/取消/环境/凭据 lease）、文件系统、
                    Keychain、日志脱敏
```

依赖规则（由 `check-architecture.py` 逐步强制）：

- 上层只能依赖相邻下层的公开接口；Features 不直接碰 GitCore 的进程层，
  更不拼 git 参数字面量（`workflowRead([...])` 是当前主要违规形态）。
- GitCore 不依赖 SwiftUI/AppKit（现状已由 FRAMEWORKS 白名单强制）。
- 安全边界下沉：路径校验、修订校验（防选项注入）、凭据 lease、日志脱敏、
  force-with-lease、确认指纹等规则只在 GitCore/Infrastructure 实现一次，
  UI 层不得复制或绕过；新写操作必须经 Operation 管线声明预条件。
- 同一 SwiftPM target 内的子目录先行（`Sources/AuvGit/Application/` 等），
  边界稳定后再拆 target，避免为拆而拆。

## 核心机制

### Operation 管线（期 1 已落地）

所有用户写操作描述为 `OperationIntent`（名称、刷新范围
`RefreshScope.filesOnly(paths)/full/none`、是否等待后台同步、可选超时、
`precondition`、`verify`、body），由 `OperationPipeline` 统一执行：
预条件复核 → 执行 → 结果验证 → 失败分类。
`RepositoryStore.operation(...)` 与 `performRepositoryContextOperation(...)`
保留原公开签名与行为（busy、operationID/progress 日志、recordActivity、
refreshFilesOnly/full refresh、onFailure/onSuccess、切仓隔离、页脚取消），
内部改为构建 intent 经管线执行。带明确预期状态的操作把复核写进
precondition/verify（reset 的 expected context、暂存/取消暂存的确认指纹；
discard 指纹与 force-push lease 的调用点在并行清理的 UI 文件中，管线已就绪，
随期 2 文件解冻后接入）。

### 单一快照 + generation

仓库状态收敛为不可变快照（files/branches/commits/operation 状态…）加单调
递增 generation；UI 只读快照，任何异步结果回写前校验 generation 与仓库
身份，过期结果直接丢弃。替代当前散落在 store 的 67 个 `@Published` 与
多套 version UUID（filesGeneration、diffVersion、historyVersion 等）。

### 增量刷新变更集

刷新产出变更集（新增/删除/修改的路径与引用）而非整表替换；文件状态刷新
按路径合并，历史按 generation 追加。目标是把 6,001 文件切换与大仓库
status 的主线程工作量压到与变更规模成正比。

### 错误 taxonomy

`OperationFailureKind`（preconditionFailed / executionFailed /
verificationFailed / cancelled / timedOut）为起点，逐步扩展到 GitCore：
用户可恢复错误（冲突、非快进、认证）、环境错误（git 缺失、权限）、
内部错误分开建模；UI 文案映射集中一处（现有 `OperationFailure.display`
为雏形），禁止靠字符串匹配分支。

### SettingsStore

偏好读写收敛为类型化 `SettingsStore`（键、默认值、迁移、观察），替代
散落的 `@AppStorage`/`UserDefaults` 直读；Git 运行时偏好
（`GitRuntimePreferences`）作为其 Infrastructure 实现。

### Swift 6 并发

当前 `swiftLanguageModes: [.v5]`。路径：先消除 `@unchecked Sendable` 与
主线程同步 IO，再逐 target 打开 Swift 6 语言模式；Operation 管线执行器
期 1 保持 `@MainActor` 以不改变闭包隔离语义，后续期次再评估下沉。

### 契约 fixture

为 GitCore 类型化 API 与插件 MCP 契约建立 golden fixture（固定仓库状态 →
期望输出），重构每期跑同一套 fixture，保证行为等价；fixture 覆盖
status/log/diff 解析、冲突状态、网络预检等易漂移面。

### 性能基线

以基线表为准入门槛：仓库切换、冲突预览冷布局、status 刷新、历史分页
各保留一个可重复的性能测试；每期报告与基线对比，回归 >10% 需说明。

## 分期与验收

| 期 | 内容 | 验收指标 |
| --- | --- | --- |
| 0 | 本文 + `check-architecture.py --metrics` 基线输出 | 默认检查仍通过；metrics 输出含 workflowRead/git 参数字面量、@Published、最大文件、模块依赖 |
| 1 | Operation 管线（intent/执行器/失败分类/超时取消），store 两入口迁移，reset 与暂存类预条件接入 | 新增管线单测全绿；受影响测试集（操作呈现/保留/日志）全绿；调用点零签名变更 |
| 2 | UI 层 `workflowRead` 清理：GitCore 补类型化 API，UI 不再拼 git 参数 | metrics 中 UI workflowRead 与 git 参数字面量计数归零；check-architecture 增加硬性门禁 |
| 3 | RepositoryStore 拆分：快照+generation、刷新协调、日志、后台同步各自成服务 | AuvGitApp.swift < 800 行；@Published 计数下降 ≥50%；行为测试全绿 |
| 4 | GitRepository 拆分：按域拆服务（History/Workspace/Network/Refs…），GitExec 独立 | 单文件 < 800 行；契约 fixture 全绿；安全边界用例不回归 |
| 5 | 增量刷新变更集 + 单一快照落地 | 6,001 文件切换 ≤ 基线；大仓库 status 主线程耗时下降并有数据 |
| 6 | SettingsStore + 错误 taxonomy 全面化 | UI 无 UserDefaults 直读（metrics 计数归零）；错误分支无字符串匹配 |
| 7 | Swift 6 语言模式逐 target 打开 | 全 target Swift 6 编译无警告（或白名单有据） |
| 8 | Features/AppShell 目录化与 target 拆分收尾 | 依赖图由 check-architecture 强制；全量测试 + 性能基线达标 |

每期纪律：本地检出直接改、串行跑测试、不默认推送；共享文件小步修改；
文案/布局/交互变更不混入重构期次。


## 文件行数硬约束（400 行）

全部 Swift 文件（`Sources` + `Tests`）上限 400 行；本地化 `.strings`、文档、脚本不计。
拆分按职责进行（类型 / 扩展 / 子视图 / 服务，测试按 suite / 场景），禁止机械切碎或压行凑数。
确因生成代码或协议一致性无法拆到 400 行内的，单独列出理由，不静默超限。
每期结束时该期触碰的文件必须 ≤400 行；最终验收全仓零超限并给出拆分前后对照。
`scripts/check-architecture.py` 强制检查：新增超限直接报错；存量超限文件进入只减不增的
baseline allowlist，随各期拆分逐个移除，最终 allowlist 为空。
