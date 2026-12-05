# Git 操作与 UI 覆盖记录（初审 2026-12-04，更新至 2026-12-05）

## 审计口径

操作清单来自当前 `Sources/AuvGit` 的实际界面与 action handler，以及 `Sources/GitCore` 中由界面调用的仓库操作。旧功能清单仅作参考，不据此判定功能是否存在。

验证分三类：

- **UI 交互测试**：后台 XCTest 直接验证菜单模型、选择状态、action 路由、确认状态和视图交互规则；不代表桌面上真实鼠标点击。
- **Git 集成测试**：后台使用临时 Git 仓库执行真实命令并检查结果。
- **桌面点击**：本轮没有完成。桌面自动化 helper 启动时报 `failed to start helper: No such file or directory`。测试保持后台运行，没有切换当前窗口，也没有对用户打开的仓库做写操作。
- **后台真实控件点击**：新增测试宿主，在真实 `MainWindow` 的未置前窗口中调用原生 `Local Branches` disclosure 按钮两次，并检查分支表折叠/展开；应用没有激活。SwiftUI 复合控件未能从该后台宿主的 AppKit 子视图树中稳定映射到按钮，不能把这一项外推为全应用按钮点击覆盖。

## 操作清单与验证结果

| UI 区域 | 当前代码提供的操作 | 本轮证据 |
|---|---|---|
| 打开/项目 | 打开本地仓库；初始化 Git；克隆 HTTPS/SSH 仓库；打开最近仓库；从最近列表移除；Finder 定位及复制仓库路径 | `RepositoryCreationOperationTests`、`WorkspaceProjectsTests` 在组合组中通过；没有桌面点击 |
| 工具栏/网络 | 刷新；Fetch；Pull；Push；提交；暂存后提交；Amend；首个分支推送；Push dry-run 预览；guarded force push（固定远端 hash 的 `--force-with-lease`）；Fetch/Pull/Push 认证及进度 | 68 项后台按钮组合测试（67 通过、1 项 toolbar AX 明确跳过）；17 项强推与确认测试；没有真实远端凭据或真实网络点击 |
| 工作区文件 | 比较文件；打开；Finder 定位；文件历史；Stage/Unstage 单个和全部；丢弃工作区变更；重命名；加入 ignore；移至废纸篓；永久删除；复制名称/路径/文件；筛选未跟踪和 ignored 文件 | 组合组 137 项通过；`FileManagementTests` 7 项在 Git 集成组通过 |
| 冲突与差异 | 选择 ours/theirs/both；重建冲突文件；编辑并保存结果；部分暂存/取消暂存；按块采纳差异；撤销；比较分支/引用 | 冲突菜单及工作区编辑组通过；Git 集成组中差异测试持续通过 |
| 分支 | 创建、切换、从分支/提交创建；重命名；删除；保护当前分支及未合并分支的 force 确认；删除远端分支；Fetch/Pull 远端分支；创建/设置/停止 tracking；合并到当前分支 | 删除/切换专项 22 项通过；含分支/仓库切换的工作区组合组 137 项通过；后台宿主实际按下 Local Branches disclosure 并验证折叠/展开；远端分支删除另有 GitCore 专项测试 |
| Stash | 保存工作区；部分文件 stash（包含 untracked）；查看 diff/历史；Apply；Drop 单项及多选；重命名；重新编号后拒绝对错误对象操作 | 批量删除/菜单专项 37 项通过；工作区组合组中 stash 菜单和选择测试通过；GitCore 有 apply/drop/rename 集成用例 |
| 提交历史 | 按分支/远端/作者/日期/文本查看；提交详情；图形导航和分页；复制 hash/说明；从提交建分支/标签；checkout（detached）；Cherry-pick；Revert；Reset（含历史菜单和高级 Reset）；将提交说明送入提交框；Rebase 与交互式计划 | workspace contract 137 项通过（含历史重置、选择、快捷键）；GitCore/历史工作流组 445 项 XCTest 和 2 项 Swift Testing 通过 |
| 合并/操作恢复 | Merge；Merge Continue/Abort；Rebase Continue/Abort；Cherry-pick Continue/Abort；Revert Continue/Abort；reset soft/mixed/hard | 合并冲突 Continue/Abort、交互式 rebase、reset 在 GitCore 工作流测试中覆盖；组合组覆盖相关弹窗/状态路由 |
| Repository Tools | 引用差异；Reflog；Blame；列出/新增/删除 remote；设置 upstream/tracking；Ahead/Behind；push preview；guarded force push；partial stash | 40 路由逐项矩阵；新增只读/预览、交互式 rebase、stash 重命名、分支 tracking、reset 与冲突恢复集成测试 |
| Tag Management | 创建轻量/annotated/signed tag；列出和筛选；Fetch tags；推送预览及确认发布；本地删除；远端删除预览和确认 | 本地 bare remote 集成测试；11 项 tag/强推保护测试；5 项隐藏 sheet 按钮测试含实际 guarded push |
| 子模块与 LFS | 查看/更新/添加 submodule；查看 LFS 状态；安装本地 LFS hooks；track 文件模式 | submodule add/status/deinit/update 真实集成覆盖；本机未安装 git-lfs，测试覆盖其缺失时失败且仓库不变；未找到 remove submodule 或 untrack LFS 的 UI 操作 |
| Git 配置工作流 | 设置 commit template；设置 signing key；开关 commit.gpgsign；提交签名与 Signed-off-by | 当前 Repository Tools、提交区 handler 有入口；本轮以对应 GitCore 与界面测试覆盖为准 |

## 本轮测试记录

### 后台隔离应用的真实 Accessibility 点击（2026-12-04）

目标是 `/tmp/AuvGit-UIAudit/AuvGitFresh.app`（PID 83661），只使用 `/tmp/AuvGit-UIAudit/repository` 和其本地 bare remote。Accessibility `AXPress` 返回成功后，均再检查 Git 状态或应用控件树；成功码本身不当作操作成功证据。

| 实际点击 | 点击后核对 | 结果 |
|---|---|---|
| “取消暂存” | `staged.txt` 从 index 移回 untracked；`tracked.txt` 工作区修改仍在 | Git 状态符合预期 |
| “暂存” | `staged.txt` 回到 index；其他两个路径没有被暂存 | Git 状态符合预期 |
| “全部 / 已修改 / 新增 / 已删除 / 冲突 / 未跟踪 / 已暂存”筛选 | 每个按钮 AXPress 成功；未改变 Git 状态 | 点击通过；筛选列表内容未逐项做像素级核对 |
| “显示隐藏文件”“显示忽略文件（只读）”“文件视图” | 点击后控件树仍可访问；Git 状态不变 | 点击通过；忽略文件视图没有专门的 ignored fixture |
| “并排”“合并”差异视图 | 两个 RadioButton 均可点击；Git 状态不变 | 点击通过；未做截图视觉对比 |
| “刷新”“拉取”“推送” | pull 后状态不变；push 前后 `main` 与 `origin/main` 都为 `242160a2bc80cbda9509d60cc98f064fe06a0882`； remote 是测试用本地 bare repo | 操作结果符合该 fixture 预期 |
| “显示/隐藏终端”及“隐藏终端（保留运行中的会话）” | 终端面板控件出现后可隐藏；Git 状态不变 | 点击通过 |
| “展开历史记录” | 打开独立的 `repository — 日志` 窗口；出现引用、作者、提交 hash 和 stash 的日志筛选控件 | UI 路由通过；未更改仓库 |
| “搜索比较内容” | 展开查找/替换控件；区分大小写和正则选项可切换并恢复；Git 状态不变 | UI 路由通过；未执行替换 |
| “操作记录” | `MainWindow` action 设置 `showActivity = true`，不负责打开独立日志窗口 | AXPress 返回成功；隐藏状态下未确认面板展示 |
| “更多”→“被忽略文件” | AXPress 成功；Git 状态不变 | 点击通过；没有 ignored 文件用于内容断言 |
| “提交选项”→“AI 提交设置…” | 菜单 AXPick 成功，但应用 AX 树仍只有主窗口，没有设置面板/窗口 | **后台可见性限制，无法判定设置 UI 是否实际打开** |
| “贮藏” | AXPress 成功，但仓库状态及两条 stash 记录均不变；AX 树没有出现确认弹窗 | **无法判定**：隐藏 app 环境未观察到确认界面；不据此判产品失败 |
| “本地分支” disclosure（隐藏隔离 app 的 AXPress） | Accessibility 返回 success，但两次点击后 `已展开` 状态都未变化 | **AX 自动化没有激活这个 SwiftUI 控件**；不能据此判断前台用户点击 |
| 真实 `MainWindow` 内 “Local Branches” disclosure 两次 | 后台 XCTest 直接按下 AppKit 按钮，分支表从 2 行收缩至 1 行再恢复 2 行 | 1 项通过；未激活应用 |

点击前后隔离仓库最终仍为 `A staged.txt`、`M tracked.txt`、`?? untracked.txt`，与点击测试前的状态一致。已安装 app PID 84139 未被测试脚本操作。第二轮尝试打开隔离 app 时，`open -g -j` 仍短暂将 AuvGit 置为前台；随即隐藏后前台恢复为 ChatGPT，故此轮停止，没有继续开面板。AXPress success 不保证 SwiftUI 控件收到有效点击，分支 disclosure 是明确例子。桌面级全按钮覆盖仍受 CUA helper 缺失影响，后台 AX 不会完整暴露所有 SwiftUI 菜单、弹窗和复合控件；表格中的“无法判定”与未点击项都没有冒充通过。

| 命令/测试组 | 结果 | 说明 |
|---|---:|---|
| `./scripts/build.sh --test-batch-stash-drop` | 37 项通过，0 失败 | 含分支表菜单、stash 多选、drop 目标防错和历史选择 |
| `./scripts/build.sh --test-worktree-deletion` | 22 项通过，0 失败 | 独立复跑；包含分支切换、当前/未合并分支删除保护和 worktree 注册 |
| `./scripts/build.sh --test-workspace-contracts`（默认环境） | 137 项中 1 项失败 | 本机全局 `safe.bareRepository=explicit` 拒绝测试自己创建的临时 bare remote，失败用例为 `NetworkAuthenticationPolicyTests.testFirstPushDispatchUsesChosenBranchAndReportsCompletion` |
| `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all ./scripts/build.sh --test-workspace-contracts` | 137 项通过，0 失败 | 仅对该测试进程临时覆盖 Git 设置，没有改写全局配置 |
| `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all ./scripts/build.sh --test-git-workflow-audit` | 422 项 XCTest + 2 项 Swift Testing 通过，0 失败 | 覆盖 GitCore、历史图/分页/范围、网络同步、commit、stash、branch、冲突与 tag 工作流 |
| `AUVGIT_DIALOG_AUDIT_FILTER='WorkspaceContextEligibilityTests|WorkspaceContextMenuTests|WorkspaceFileActionTargetsTests|ConflictResolutionMenuTests|FileCompareSessionTests|ComparisonParitySessionTests|RepositoryCreationOperationTests|WorkspaceCommitTests|NetworkAuthenticationPolicyTests|FetchResultNoticeTests|PullResultNoticeTests' GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all ./scripts/build.sh --test-dialog-audit` | 67 项 XCTest + 5 项 Swift Testing 通过，0 失败 | 补上文件菜单资格与路径选择、冲突菜单、compare 写入、克隆/提交/网络结果；排除了会激活前台窗口的 DialogOperationAuditTests |
| `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all ./scripts/build.sh --test-ui-operation-audit`（首次修复前） | 5 项问题复现用例通过，0 失败 | 历史结果：当时只证明问题可复现，不计作功能安全通过；当前已转为下列保护回归 |
| `./scripts/build.sh --test-ui-operation-audit`（2026-12-05 修复后） | 11 项保护回归通过，0 失败 | Tag 按 object hash / endpoint 捕获目标；远端删除 exact lease，本地删除 compare-and-swap；旧同步 API 兼容；Tools 强推要求 guarded preview |
| `./scripts/build.sh --test-main-window-button-clicks`（2026-12-04 历史结果） | 1 项通过，0 失败 | 后续加入 toolbar AX 缺口探测与 action route 后的 3 项复测记在本轮主窗口补充章节 |
| `AUVGIT_DIALOG_AUDIT_FILTER=HiddenSheetButtonClickTests ./scripts/build.sh --test-dialog-audit` | 5 项真实后台控件测试通过，0 失败 | 2026-12-05 00:42：15 次原生按钮点击，首次推送、强推确认、AI 范围及 untracked-only 提交；详见下节 |
| `./scripts/build.sh --test-background-ui-buttons` | 68 项执行，67 项通过，1 项明确跳过，0 失败 | 2026-12-05 01:35 串行复跑；主窗口 native disclosure 完全未显示，生产 toolbar route 核对 index/files/mode，SwiftUI widget AX 缺口按 XCTSkip 保留 |

### 2026-12-05 串行复验

所有命令均通过 `scripts/build.sh` 的测试预设运行；Git 配置覆盖只作用于该测试进程，没有修改用户级 Git 配置。

| 命令 | 结果 | 核验范围 |
|---|---:|---|
| `GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all GIT_CONFIG_KEY_1=protocol.file.allow GIT_CONFIG_VALUE_1=always ./scripts/build.sh --test-repository-workflow-coverage` | 11 项通过，0 失败 | 40 路由新增/补充覆盖、LFS 可用性分支、子模块更新、签名提交/tag、reset 目标保护；第 1 次未设 `protocol.file.allow` 的运行在本地 submodule add 被 Git 安全策略拒绝，进程级设置后复跑通过 |
| `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all ./scripts/build.sh --test-ui-operation-audit` | 11 项通过，0 失败 | Tag 本地删除 CAS、推送对象/endpoint 固定、远端删除 exact lease、旧 API 兼容路径、Tools 强推旧预览失效 |
| `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all ./scripts/build.sh --test-tools-confirmations` | 17 项通过，0 失败 | guarded force push、Repository Tools tag/stash/reset 确认目标、远端前进后旧确认被拒绝 |
| `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all ./scripts/build.sh --test-background-ui-buttons`（2026-12-05 前序结果） | 66 项通过，0 失败 | 后续加入主窗口 toolbar AX 缺口探测与 action route 验证后的结果为 68 执行、67 通过、1 跳过 |
| `GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all GIT_CONFIG_KEY_1=protocol.file.allow GIT_CONFIG_VALUE_1=always ./scripts/build.sh --test-git-workflow-audit` | 445 项 XCTest + 2 项 Swift Testing 通过，0 失败 | GitCore、历史图/分页/范围、网络同步、提交、stash、branch、冲突、tag 与新增 route 测试 |
| `GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all GIT_CONFIG_KEY_1=protocol.file.allow GIT_CONFIG_VALUE_1=always ./scripts/build.sh --test-workspace-contracts` | 137 项 XCTest + 5 项 Swift Testing 通过，0 失败 | 仓库切换、冲突文件编辑、历史选择、网络与工作区 action 合同 |
| `./scripts/build.sh --test-localizations` | 7 项通过，0 失败 | 4 种语言、47 张表、1,840 个 key 一致 |

## 缺陷与未覆盖项

- **测试环境问题，已绕过并复测通过**：全局 `safe.bareRepository=explicit` 与首次推送测试的本地 bare remote fixture 不兼容。当前产品代码没有因此判定为 bug；测试通过单次进程级配置复跑。
- **待查 UI 警告**：`WorkspaceConflictEditingTests.testOnlyMiddlePaneAcceptsTypingAndSavingKeepsIndexUnmerged` 输出 `ComparisonEditor.swift:1278` 的 `Conflicting constraints detected`；用例仍通过。需要后续在 UI 宿主中定位布局约束来源。
- **测试宿主警告**：若干 SwiftUI/AppKit 测试在 View 环境未安装时读取 `Environment` 值；对应断言通过，未观察到功能失败。
- **本机缺少 git-lfs**：`git lfs version` 返回 `git: 'lfs' is not a git command`。覆盖测试走了依赖缺失分支，确认 LFS 三个操作报告错误且临时仓库状态不变；本机无法验证安装 git-lfs 后的成功路径。
- **本地子模块 fixture 需要进程级 Git 设置**：Git 默认拒绝由子模块递归 clone 使用 `file` URL。测试命令临时设置 `protocol.file.allow=always` 和 `safe.bareRepository=all`，范围仅限测试进程；没有修改用户的 Git 配置。
- **已修复并回归通过：Tag 确认目标可在预览后改变**：预览现在捕获 repository、tag object hash 和 push endpoint，确认时拒绝 local tag 或 URL 改变；推送直接使用批准的 object hash，远端删除使用 `--force-with-lease=refs/tags/<name>:<hash>`，本地删除使用 `update-ref -d <ref> <expected-hash>` 的 compare-and-swap。旧同步 API 也委托该快照实现。回归包括同名 tag 替换、URL 更换、多 push URL、annotated tag object 与 peeled commit 区分、禁止跟推其他 tag，以及正常推送/删除成功路径。`UITagForcePushAuditTests` 当前 11 项全部通过。
- **已修复并回归通过：Repository Tools 强推绕过专用强推预览保护**：Tools 确认请求改为捕获 `prepareForcePush()` 的固定预览，并在执行时调用 guarded `forcePush(preview)`；直接 `.forcePush` 高级命令拒绝执行。远端前进且本地 tracking 刷新后，旧预览不能覆盖新提交；该保护由 `UITagForcePushAuditTests.testToolsForcePushRequiresGuardedConfirmationAfterTrackingRefresh` 与 `RepositoryToolsConfirmationTests.testForcePushConfirmationPinsRemoteHashAcrossTrackingRefresh` 覆盖。独立后台真实确认按钮测试也验证取消不改远端、批准后只推送固定 commit。
- **UI 按钮点击覆盖仍不完整**：后台隔离 app 已执行一批实际 AXPress，且对暂存、取消暂存、pull/push 结果核对 Git 状态；CUA helper 无法启动。全局鼠标事件无法用未置前窗口安全模拟，SwiftUI 工具栏控件也没有稳定暴露为可 `performClick` 的 NSButton。报告中的其他“UI 交互测试”是菜单/action 测试，不是对每一个 SwiftUI 按钮完成点击验收。
- **真实桌面 UI 点击未测**：CUA helper 缺失；所以本报告不把后台视图/菜单测试描述成点击验收。
- **当前未提供的 UI 操作**：未在 `RepositoryWorkflow` / 当前视图 action 中找到移除 submodule、取消 LFS track、bisect、notes 或任意 Git 命令终端入口。这里记录为“当前未发现 UI 入口”，并非断言 Git 本身不支持。

## 2026-12-05 新增：从未显示窗口的真实对话框控件点击

`HiddenSheetButtonClickTests` 直接装载生产 SwiftUI sheet（未替换控件或 action），找到它们实际生成的 `KeyViewProxy.Button`，调用原生 `performClick`。测试宿主不会调用 `orderFront`、`makeKey` 或 `activate`，每项结束都断言 `window.isVisible == false` 且应用活跃状态未变。仓库、bare remote 和提交都在本轮临时目录，测试后删除；AI 选择偏好会恢复原值。

| 界面 / 实际点击 | 点击后的绑定或 Git 结果检查 | 覆盖边界 |
|---|---|---|
| `FirstBranchPushSheet` 的 Push | 输入空白目标时禁用；输入带首尾空白的 `release/ui-click` 后点击，真实推送到临时 bare remote；远端 commit 等于本地 HEAD，upstream 为 `origin/release/ui-click`，工作区干净 | 真实 UI 点击 + Git 集成；本地 remote，无外部认证 |
| `FirstBranchPushSheet` 的 Cancel / 旧窗口 Push | Cancel 只调用关闭回调，不提交推送；替换当前 repository 后点击旧窗口 Push，不分派提交回调 | 真实 UI 点击 + 捕获目标资格；未测试真实系统文件选择器 |
| `ForcePushConfirmation` 的 Cancel / Force Push | Cancel 仍为默认按钮，点击后远端 commit 不变；再点击执行，使用该预览的 `forcePush(preview)` 实际发布固定 commit，远端等于本地新 commit | 真实 UI 点击 + guarded push 集成；对话框回调连接到生产 Git API，未经过主窗口的弹出路由 |
| `AICommitScopeSheet` 的两组单选、Remember、Generate、Cancel | 选择 Workspace 后 Staged 关闭；关闭 Remember 后生成回调收到 `.workspace` 且不保存偏好；再选择 Staged 并打开 Remember，回调收到 `.staged` 且偏好保存；Cancel 不生成；Git status 完全不变 | 真实 UI 点击 + 绑定/回调；没有请求 AI 服务 |
| `WorkspaceCommitSheet` 的 Include untracked / Commit | 只有未跟踪文件时取消勾选会禁用提交；重新勾选后点击提交，真实新 commit 包含 `new.txt` 的正确内容，索引和工作区干净 | 真实 UI 点击 + Git 集成；补充已有“只提交 tracked、保留 untracked”的隐藏宿主用例 |

额外观察：`FirstBranchPushSheet` 给 Cancel 写了 `.disabled(store.isBusy)`，但共用 `DialogButton` 以 `role == .cancel || isEnabled` 保持取消按钮可用；实际忙碌状态是 Push 禁用、Cancel 启用。这里按现有共享规则记录，未将其改成产品缺陷或修改该策略。

这些是对实际生产控件的后台点击验证；主窗口工具栏如何打开这些 sheet、原生菜单展开、系统打开/保存面板、真实凭据/Keychain、外部工具与视觉像素对比仍是独立覆盖项。原有菜单/action 测试只算逻辑路由，不能折算为上述未测控件的点击通过。

## 2026-12-05：RepositoryWorkflow 的 40 个路由逐项证据

此表逐项对应当前 `RepositoryWorkflow.allCases`；`RepositoryTools` 的操作选择器直接展示这些 case。表内“执行用例”指测试直接调用该路由后检查真实临时仓库；“共享 API”表示存在底层证据但不能替代该路由的执行。此表不折算成 UI 按钮点击覆盖。新增的 `RepositoryWorkflowRouteAuditTests` 共 4 项，补充只读路由、交互式 rebase、fetchTags 与非空 submodule update；4 项均在 `--test-repository-workflow-coverage` 中通过。LFS 缺少本机依赖的路径也通过，具体限制见上文。

为便于表格阅读，`Workflow` = `RepositoryWorkflowTests`，`Coverage` = `RepositoryWorkflowCoverageTests`，`RouteAudit` = `RepositoryWorkflowRouteAuditTests`，`Confirmations` = `RepositoryToolsConfirmationTests`。这些均是 `Tests/GitCoreTests` 或 `Tests/AuvGitTests` 内真实测试类。

| # | 路由 | 实际 Git 行为 | 执行用例 / 覆盖边界 |
|---:|---|---|---|
| 1 | `rebasePlan` | 由 Git 生成交互式 rebase todo，预览后保持 HEAD | `Workflow.testMergeConflictAbortAndContinue`；`InteractiveRebaseTests` 另检验拓扑、ORIG_HEAD、active-operation 拒绝 |
| 2 | `interactiveRebase` | 校验并执行编辑后的计划 | 新增 `RouteAudit.testInteractiveRebaseRouteExecutesTheEditedPlan`，实际保留一个提交、删除另一个提交并检查文件与 history；共享 API 的 reword/edit/drop/fixup/merge 计划已有测试 |
| 3 | `stashRename` | 修改选中 stash 的 reflog message | `Coverage.testRepositoryToolsRemoteTrackingTagAndStashRenameActions`；`Confirmations.testStashRenameConfirmationRejectsRenumberedObject` 保护 UI 确认目标 |
| 4 | `compare` | 比较两个 revision 的真实差异 | 新增 `RouteAudit.testInspectionAndPushPreviewRoutesReadActualGitStateWithoutWriting` 检查增删行且状态不变；底层 `compareReferences` 已有 rename/path 测试 |
| 5 | `reflog` | `reflog --date=iso --all` | 同一新增 RouteAudit 检查刚创建的提交在输出中；`HistoryInspectionTests` 另测结构化 reflog 日期 |
| 6 | `blame` | 指定 path/revision 的 blame | 同一新增 RouteAudit 检查作者和正确文件内容；`Workflow.testReferenceCompareBlamePartialStashAndReset` 另测空格路径与越界路径拒绝 |
| 7 | `remoteList` | `remote -v` | `Workflow.testCloneAndRemotePreviewWithLocalBareRepository` 检查 origin、新增和移除 remote 的输出 |
| 8 | `remoteAdd` | `remote add <name> <URL>` | 同上，新增 second remote；`RepositoryContextTests` 另测完整 URL/refspec 配置与陈旧快照 |
| 9 | `remoteRemove` | `remote remove <name>` | 同上，移除 second 后读回不存在 |
| 10 | `upstream` | 当前分支 `branch --set-upstream-to` | `Coverage.testRepositoryToolsRemoteTrackingTagAndStashRenameActions` 检查 upstream 从 remote-topic 改为 origin/main |
| 11 | `trackingBranch` | `switch --track -c` | 同上，创建 tracking-copy 并核对当前分支及远端 upstream |
| 12 | `tags` | `tag -n99` | 新增 `RouteAudit.testInspectionAndPushPreviewRoutesReadActualGitStateWithoutWriting` 检查 tag 名和 annotation |
| 13 | `tagDelete` | 删除本地 tag | Coverage 的成功路径；`Confirmations.testTagDeleteConfirmationRejectsReplacementObject` 与 `UITagForcePushAuditTests` 检查陈旧确认不得删除替代对象；UI 确认走 hash 保护 |
| 14 | `annotatedTag` | `tag -a -m` | Coverage 创建后用 managedTags 读回 annotation；signed tag 是独立 Tag Management 操作 |
| 15 | `aheadBehind` | 当前 upstream 的 ahead/behind 计数 | `GitRepositoryTests.testLocalRemoteFetchPullPushAndDivergence` 对真实本地 remote 核对计数 |
| 16 | `pushPreview` | `push --dry-run --porcelain` | 新增 `RouteAudit.testInspectionAndPushPreviewRoutesReadActualGitStateWithoutWriting`：本地领先一提交，预览包含 main，但 bare remote 仍是旧 commit |
| 17 | `forcePush` | 直接高级调用拒绝，UI 必须走 guarded preview | `UITagForcePushAuditTests.testToolsForcePushRequiresGuardedConfirmationAfterTrackingRefresh` 与 `Confirmations.testForcePushConfirmationPinsRemoteHashAcrossTrackingRefresh`；旧 preview 不得覆盖更新后的 remote |
| 18 | `merge` | `merge --no-edit` | `Workflow.testMergeConflictAbortAndContinue` 对真实冲突执行后验证 index、继续后双父提交 |
| 19 | `resetSoft` | `reset --soft` | `Workflow.testReferenceCompareBlamePartialStashAndReset` 检查 HEAD 回退且内容仍 staged；`HistoryResetTests` 比较五种模式 |
| 20 | `resetMixed` | `reset --mixed` | `Coverage.testRepositoryToolsMixedAndHardResetApplyExpectedGitSemantics` 检查新增文件回到 untracked |
| 21 | `resetHard` | `reset --hard` | 同上，检查 tracked 内容恢复、提交后新增文件消失、状态干净；Confirmations 另测确认目标分支改变后拒绝 |
| 22 | `mergeContinue` | 无交互 editor 的 `merge --continue` | `Workflow.testMergeConflictAbortAndContinue` 解决冲突后继续，检查 clean status 与 merge parents |
| 23 | `mergeAbort` | `merge --abort` | 同上；`RepositoryOperationStateTests` 另检查回到原 HEAD |
| 24 | `rebaseContinue` | 使用 message editor 继续 rebase 并清理工具目录 | `Workflow.testInteractiveRebaseRewordAndEditStopContinue` 实际 edit 停止后继续 |
| 25 | `rebaseAbort` | abort 后清理 rebase 工具目录 | `InteractiveRebaseTests.testEmptyCommitGeneratedPlanCanExecuteAndActiveOperationIsRejected`；operation-state 测试覆盖两种 backend |
| 26 | `cherryContinue` | 无交互 editor 的 `cherry-pick --continue` | `Coverage.testCherryPickContinueAndAbortThroughRepositoryToolsOperations`：制造冲突，解决并继续，检查新 HEAD、文件和 marker 清理 |
| 27 | `cherryAbort` | `cherry-pick --abort` | 同上，检查原 HEAD 恢复和 CHERRY_PICK_HEAD 清理 |
| 28 | `revertContinue` | 无交互 editor 的 `revert --continue` | `Coverage.testRevertContinueAndAbortThroughRepositoryToolsOperations`：制造冲突并继续，检查新 HEAD、内容和 marker 清理 |
| 29 | `revertAbort` | `revert --abort` | 同上，检查原 HEAD 恢复和 REVERT_HEAD 清理 |
| 30 | `partialStash` | 按路径 `stash push --include-untracked` | `Workflow.testReferenceCompareBlamePartialStashAndReset` 检查指定文件被保存，未选文件保留 |
| 31 | `submodules` | 递归显示子模块状态 | Coverage 检查添加后的路径；新增 `RouteAudit.testSubmoduleUpdateRouteRepopulatesADeinitializedWorktree` 检查 deinit 前后状态前缀及精确 child hash |
| 32 | `submoduleUpdate` | `submodule update --init --recursive` | Coverage 的已初始化路径；新增 RouteAudit 先 deinit 再更新，检查 child.txt 确实重新出现且 parent 状态干净，覆盖非空工作；只在临时 parent 仓库本地配置 `protocol.file.allow=always` 允许 fixture 的本地 child |
| 33 | `submoduleAdd` | 添加 URL 到指定安全路径 | `Coverage.testRepositoryToolsSubmoduleFlowAndLocalGitConfiguration` 使用临时本地 child，检查目录、内容、status |
| 34 | `lfsStatus` | `git lfs status` | 同一 Coverage；安装了 git-lfs 时执行成功路径，否则验证错误非空且仓库不变；依赖可用性必须随实际运行结果记录 |
| 35 | `lfsInstall` | `git lfs install --local` | 同上；只在临时仓库安装 hooks，不改变全局 Git 配置 |
| 36 | `lfsTrack` | `git lfs track -- <pattern>` | 同上；可用时检查 `.gitattributes` 中的 `*.bin filter=lfs`，未安装时检查失败不修改仓库 |
| 37 | `flowStart` | 从指定 base 创建 `feature/<name>` 并切换 | 同一 Coverage 检查 currentBranch 和 base hash；完整 Feature/Release/Hotfix start/finish 的共享 API 另有 `GitExtensionsTests` |
| 38 | `commitTemplate` | 写本地 `commit.template` | 同一 Coverage 写入后 `config --local --get` 读回；只验证配置写入，不代表 `commit -m` 使用模板 |
| 39 | `signingKey` | 写本地 `user.signingkey` | 同一 Coverage 读回值；临时 SSH key 的真实签名另由 `Coverage.testSignedCommitAndSignedTagWithTemporarySSHKey` 验证 |
| 40 | `signingEnable` | 写本地 `commit.gpgsign` true/false | 同一 Coverage 核对开关读回；临时 SSH key 测试执行签名 commit 与 signed tag 并运行 verify-commit/verify-tag |

`fetchTags` 不属于这 40 个 case，但 Tag Management 提供该按钮。新增 `RouteAudit.testFetchTagsRetrievesAnnotatedObjectAndLeavesLocalHeadUnchanged`：从本地 bare remote 获取 annotated tag，检查原始 tag object、peeled commit 和 annotation 与发布者一致，接收者的 HEAD 与工作区不变。全部 fixture 都位于临时目录，测试后删除；没有网络服务、用户仓库、用户签名 key 或 Keychain 依赖。

## 2026-12-05 主窗口工具栏覆盖补充

`MainWindowGitButtonClickTests` 已移除原生分支测试里的 `orderBack`：`Local Branches` 的原生 `NSButton.performClick` 仍能让分支表 2→1→2 行，整个窗口从未显示。新增工具栏检查同样只创建未显示的 `NSHostingView` / `NSWindow`，没有激活应用、前置窗口或发送全局鼠标事件。

隐藏主窗口的 shell toolbar 生成了 **253 个 native views**。根 `NSHostingView.accessibilityChildren()` 为 **0**；从各 native descendants 汇集得到 **405 个 AX 条目**，其中 menu cell 多为无标签，找不到 Stage / Unstage / Refresh / Commit 的语义标签。因此 `testUnshownShellToolbarButtonAccessibilityBoundary` 明确 `XCTSkip`：本项**没有完成 SwiftUI 工具栏按钮点击**，不能靠盲按无标签菜单或前台窗口绕过后台约束。

| shellCommands 中的 18 个命令 | 当前真实 action（`MainWindow.swift`） | 本轮后台主窗口证据 |
|---|---|---|
| `pull` | network preflight 后设置 Pull prompt | 工具栏 widget 未实点；Pull/Git 工作流和对话框测试另列 |
| `push` | `prepareToolbarPush()` | 工具栏 widget 未实点；首次推送与强推确认 sheet 已实际按钮点击并核对远端 |
| `stage` | `fileAction(.stage, toolbarSelection)` | **生产 action route 通过**：临时仓库的 `tracked.txt` 进入 index；不是工具栏按钮实点 |
| `unstage` | `fileAction(.unstage, toolbarSelection)` | **生产 action route 通过**：同一文件从 index 回到未暂存；不是工具栏按钮实点 |
| `discard` | `fileAction(.discard, toolbarSelection)`，进入确认 | 隐藏工具栏 widget 未实点；目标资格/Git 集成测试另列 |
| `stash` | 确认后 `repository.stash` | 隐藏工具栏 widget 未实点；stash 集成与 native sidebar 逻辑测试另列 |
| `applyStash` | 选择首条 stash，确认后 apply；分裂菜单可选择指定 stash | 隐藏工具栏 widget / split menu 未实点；stash 捕获目标与 Git apply 测试另列 |
| `refresh` | `Task { await store.refresh() }` | **生产 action route 通过**：创建 `new.txt` 后刷新将其读入 `store.files`，不修改 Git index |
| `create` | `store.creationOperation.present()` | 隐藏工具栏 widget 未实点；creation operation 模型测试另列 |
| `tools` | `shellCommandControl` 的 Menu 打开 Tools / Network / Tags / Search / Finder / AI Settings | 未显示宿主只有无语义标签的 menu cell，未盲按；主菜单/面板呈现链仍有缺口 |
| `open` | `store.chooseRepository()` | 系统文件选择器链未实点；不可在此任务中前置系统面板 |
| `fetch` | `runToolbarNetwork(.fetch)` | 隐藏工具栏 widget 未实点；网络/Git fetch 工作流测试另列 |
| `commit` | `store.mode = "workspace"; commitFocused = true` | **生产 action route 通过**：切回 workspace editor，HEAD 不变；真实提交按钮另由 WorkspaceCommitSheet 测试覆盖 |
| `newBranch` | `askName` 后创建分支 | 隐藏工具栏 widget / 名称 prompt 呈现链未实点；分支 Git 工作流另列 |
| `network` | `showNetwork = true` | 隐藏工具栏 widget / sheet 呈现链未实点；网络模型和 Git 结果另列 |
| `tags` | `showTags = true` | 隐藏工具栏 widget / sheet 呈现链未实点；tag 确认 hash/URL/lease 回归另列 |
| `search` | `showWorkspaceSearch = true` | 隐藏工具栏 widget / search sheet 呈现链未实点 |
| `language` | `shellCommandControl` 的 Menu 写入 `languageCode` | 语言菜单未实点；localization checks 不算语言菜单按钮实点 |

`testUnshownShellToolbarActionRoutesChangeIndexRefreshFilesAndSelectCommitMode` 使用真实 `BorderlessToolbarModel.commands` 中由 `MainWindow` 生成的 action 回调。它验证 Stage、Unstage、Refresh、Commit 的 view/store/Git 连接，并断言隐藏窗口未显示、active state 和 key window 不变；此项只计 **action route / Git 集成**。`shellCommands` 共 18 个，`tools` 与 `language` 由 `shellCommandControl` 的专用菜单实现，其余通过 `performToolbarCommand` 路由。

专项命令 `./scripts/build.sh --test-main-window-button-clicks`：**3 项执行，2 项通过，1 项明确跳过，0 失败**（2026-12-05 01:32）。此类已包含在 `--test-background-ui-buttons`，跳过项保留为实际工具栏点击缺口。

最终组合复跑 `./scripts/build.sh --test-background-ui-buttons`：**68 项执行，67 项通过，1 项跳过，0 失败**（2026-12-05 01:35，20.630 秒）。其中隐藏工具栏 AX 用例的跳过不计入按钮实点通过；其余组同时覆盖实际 sheet 按钮、native disclosure / diff rail / overview、文件与历史菜单目标逻辑、对话框禁用规则和确认目标保护。测试日志保存在本机临时文件 `/tmp/AuvGit-background-ui-buttons-20261205.log`。

## 2026-12-05 computer-use 直接界面操作尝试

- 指定的 computer-use 工具两次 `cua.getState()` 都在启动 helper 阶段返回 `failed to start helper: No such file or directory`；中间重置会话后重试仍相同，因此没有取得 CUA 截图或可交互页面。
- 为确认本机已有应用可读，使用只读 Accessibility inventory 查询后台运行的 `/Applications/AuvGit.app`（PID 84139）。inventory 显示窗口为 `AuvGit`，当前项目是 `/Users/kevin/Git-projects/AuvGit`，状态计数为 20 项（12 已修改、8 未跟踪）；前台在首次读取时是 Finder。
- 尝试在后台 AXPress “已修改”筛选，返回 `AXError(rawValue: 0)`；随后前台检查读到 AuvRouter，无法确认是否由 AX 操作触发。随后 AXPress “全部”尝试恢复筛选，但只读 inventory 再次超时，且前台仍有变化。Git 工作区 `git status --short` 前后完全一致，没有对 repository 执行写操作。
- 已恢复 Finder 为前台并停止所有桌面 AX 尝试。由于 AX 返回成功后未能稳定核验筛选内容，也无法保证不影响前台，这次点击记录为**结果未判定**，不计为通过；本轮没有完成全应用逐个桌面按钮组合测试。

## 源码入口

- `Sources/AuvGit/MainWindow.swift`
- `Sources/AuvGit/NativeBranchTable.swift`
- `Sources/AuvGit/RepositorySidebar.swift`
- `Sources/AuvGit/WorkspaceFilesPane.swift`
- `Sources/AuvGit/HistoryPane.swift`
- `Sources/AuvGit/RepositoryTools.swift`
- `Sources/AuvGit/NetworkOperationsView.swift`
- `Sources/AuvGit/TagManagementView.swift`
- `Sources/GitCore/GitRepository.swift`
- `Sources/GitCore/RepositoryManagement.swift`
- `Sources/GitCore/BranchManagement.swift`
- `Sources/GitCore/TagManagement.swift`

上述 toolbar AX 探测曾始终跳过，已从测试中移除；真实工具栏控件点击仍未覆盖，生产 action route 测试保留。
