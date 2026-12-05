# AuvGit 电脑插件实际界面操作记录（2026-12-05）

## 范围与环境

使用 `computer-use` 的 `cua_repl` 直接操作 macOS 隔离应用 `/tmp/AuvGit-CUA-20261205/AuvGitCUA.app`，bundle ID `dev.auvgit.ui.audit.fresh`；独立应用使用当前 checkout 已编译的 release 可执行文件和资源，打包脚本位于 `/tmp/AuvGit-CUA-20261205/build.sh`。仓库为 `/tmp/AuvGit-UIAudit/repository`，远端为本机 `/tmp/AuvGit-UIAudit/origin.git`。真实 `/Applications/AuvGit.app` 与用户工作仓库没有作为写入目标。

下表只记录本轮通过电脑插件实际交互的动作；先前 XCTest/模型覆盖见 [Git 操作与 UI 覆盖记录](GIT_OPERATION_UI_AUDIT_20261204.md)。被禁用、尚未点击和仅测试模型的功能不记为本轮通过。

| 操作与组合 | UI 观察及 Git 核对 | 结果 |
|---|---|---|
| 文件筛选：全部、已修改、新增、已删除、冲突、未跟踪、已暂存 | 各筛选被选中；对应列表分别显示 `tracked.txt`、`staged.txt`、空状态、`untracked.txt` 等 | 通过；删除和冲突为零条 fixture，只验证空状态 |
| 文件搜索 `tracked` + 已修改筛选 | 单独搜索出现 `tracked.txt`、`untracked.txt`；叠加已修改后只剩 `tracked.txt` | 通过 |
| 选中 `staged.txt`，取消暂存再暂存 | UI 从 1/3 暂存变为 0/3，再恢复 1/3；`staged.txt` 状态从已暂存新增变成未跟踪再恢复 | 通过 |
| 选择 `tracked.txt`，切换合并/并排差异，搜索 `worktree`、下一项、区分大小写及正则选项 | 两侧分别显示 `base` 与 `worktree edit`；搜索计数从 0/1 跳转至 1/1；选项状态切换 | 通过；正则打开后输入 `work.*edit`，只确认开关和输入，未单独验证正则匹配结果 |
| 创建 annotated tag `cua-test-annotated`，预览推送并确认 | 附注和目标 commit 在列表可见；Git 证实本地与本地 bare remote 标签对象均为 `2329ec124b2374b3be8d639533a4a0630e1ec9e3`，指向 `242160a2bc80cbda9509d60cc98f064fe06a0882` | 通过；首次预览确认框未见，重启后复测正常，见观察项 |
| 标签本地删除确认 → 取消 | 确认框显示目标对象 hash，点击取消后没有删除 | 已验证取消；后台 AX 树出现空表单，见观察项 |
| 仓库工具：`main` 对比 `feature/ui-audit`、切换并排/合并 | 列出新增 `feature.txt`，右侧 `+ feature`；切换后合并视图内容一致 | 通过 |
| 仓库工具：引用日志 → 选中 feature commit → 打开提交 | 引用列表含 branch、remote、stash 与 HEAD；详情打开 `2791159e` 并显示 `feature.txt` | 通过 |
| 仓库工具：逐行追溯 `tracked.txt` / HEAD | 第 1 行 `base`、作者 UI Audit、提交 `242160a2bc` | 通过 |
| 仓库工具：LFS 状态 | 标题显示“操作失败”，正文为 Git 原始 `git: 'lfs' is not a git command` | 缺失依赖提示可见；安装依赖后的成功路径未测，中文界面正文为英文 |
| 从 `main` 创建 `cua/branch-test`，重命名为 `cua/branch-renamed`，切回 `main` | UI 分支与状态栏依次更新；Git 确认当前 `main`，新分支指向 `18b6ed9a6266eb44f0d60ec4de99ce90c85029d5`，工作区改动保留 | 通过 |
| 填写提交信息并提交已暂存内容 | 新提交 `18b6ed9a6266eb44f0d60ec4de99ce90c85029d5`，`git show --name-status` 仅有 `A staged.txt`；`tracked.txt` 与 `untracked.txt` 留在工作区 | 通过 |
| 贮藏 → 应用 `stash@{0}` → 重命名 | 贮藏后工作区干净；应用后已修改和未跟踪文件恢复，stash 保留；重命名后 Git 显示 `stash@{0}: CUA stash renamed`，对象仍为 `4e0178ee4ca71c88e1240bea078283023956de5c`，另两条 stash 保留 | 通过 |
| 首次推送 `cua/branch-renamed` 到 `origin/cua/remote-target` | UI 目标及跟踪关系更新；Git 核对本地提交、upstream 与远端 branch 均为 `18b6ed9a6266eb44f0d60ec4de99ce90c85029d5` | 通过，仅本地 bare remote |
| 网络操作 → 获取 → 关闭结果 | 返回“新增 0、更新 0、清理 0”，本地分支和工作区未改变 | 通过，仅本地 bare remote |
| 历史搜索、展开日志、提交文本与作者组合筛选、选择提交、查看详情、切换并排/合并 | `CUA test` 搜索返回 `18b6ed9a`；不存在的作者返回空，`UI Audit` 返回 1 条；显示 `staged.txt` 与 `+ staged` | 通过 |

## 观察与未完成

- 首次点击标签推送预览后，窗口显示 dry-run 输出但当时未出现确认框；重启测试实例、重新打开同一标签并预览后，确认框正常出现且推送成功。当前仅记为间歇现象，不能排除后台窗口/自动化时序影响。
- 第一次预览后点击本地标签删除、再取消确认，电脑插件一度只返回空表单，截图显示标签管理内容但控件为非活跃样式；重启隔离实例恢复。无法区分应用模态窗口状态和插件窗口选择问题，需继续复现。
- Git LFS 未安装。LFS 失败显示原始英文错误，成功路径未测试。
- 本轮尚未逐个点击全部应用按钮。包括删除分支、删除 stash、删除本地/远端 tag、reset、merge/rebase/cherry-pick/revert 冲突及恢复、所有配置/系统文件面板、认证与真实远端等，均不能据此报告为电脑插件实点通过。
- 已进入隔离测试仓库中本地分支 `cua/branch-renamed` 的删除确认框，当前尚未点击最终“继续”。目标提交 `18b6ed9a` 已存在于本机 bare remote 的 `refs/heads/cua/remote-target`；当前分支是 `main`。删除动作需要在操作时确认。
- 初始环境的会话工作目录 `/Users/kevin/Git-projects/raygit` 已不存在；本轮用临时符号链接指向实际 checkout 后电脑插件恢复启动。测试过程中插件偶发 `The user changed ...`，重新获取应用状态后恢复。
