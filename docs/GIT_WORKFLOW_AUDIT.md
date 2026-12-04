# AuvGit 日常 Git 与图谱验收

验收日期 2026-12-03 至 2026-12-04，基线 `949d620`，本机 macOS 27.2.1、Apple Git 2.54.0。所有写操作使用临时仓库和本地裸远端，图谱通过后台状态检查及原生组件离屏绘制验证。

| 编号 | 复现步骤 | 预期 | 基线结果 |
| --- | --- | --- | --- |
| G1 | 本地 `main` 前进一条提交，保留 `origin/main` 在共同祖先。在 Log 只勾选远端分支 | 已在本地历史中的共同祖先为实心，真正未拉取的提交显示为绿色空心 | 共同祖先也变成了绿色空心 |
| G2 | 暂存再提交纯重命名，分别打开暂存和提交差异 | 补丁包含旧路径和新路径，与 Git 的 `-M` 输出一致 | 文件列表识别出重命名，差异把整份文件标为新增 |
| G3 | 在合法名称 `release,rc` 的分支提交，创建标签 `v1,rc`，读取历史 | 分支名和标签名各自完整保留 | 历史装饰以每个逗号切分，名称被截断 |
| G4 | 比较相隔一次纯重命名的两个提交，分别查看并排与统一差异 | 显示重命名前后的路径，文本变更块为零 | 两端内容相同时补丁为空，差异组件也会丢弃 Git 重命名路径 |
| T1 | 在本机 Git 开启 `safe.bareRepository=explicit` 时，运行远端删除预检期间推送地址变化的用例 | 两个裸远端的分支都保留 | 用例末尾直接在裸仓库目录读引用时被 Git 拒绝 |
| T2 | 打开仓库后立即固定另一分支的提交。同时覆盖切换仓库和退出前保存冲突草稿的流程 | 固定提交能加载，退出保存能写入预期磁盘内容 | 多条普通读命令已退出，读取输出仍超时，固定提交留在之前的历史。基线也出现退出保存失败 |

## 操作矩阵

基线运行了 413 项 XCTest 和 2 项 Swift Testing。XCTest 有 7 条失败断言，分别落在 3 个用例。另用小仓库让图谱、重命名和固定提交错误单独重现。测试命令和结果分开记录，便于重新验证。

| 流程 | 核对内容 | 代表用例 |
| --- | --- | --- |
| 新建、打开、克隆仓库 | 根目录、初次提交、裸远端拉下的引用、失败后的分支状态 | GitRepositoryTests、RepositoryWorkflowTests |
| 文件和暂存 | 新增、删除、重建、重命名。区分索引与工作区，验证逐块暂存、取消暂存、放弃工作区改动、权限位和字节内容 | GitStatusContractTests、PartialStagingTests、GitInteractionTests、FileComparisonTests |
| 提交和修订 | 提交内容来自正确的索引，修订保留未暂存及未跟踪内容，未解决冲突拒绝提交 | WorkspaceCommitTests、ConflictResolutionGateTests、GitRepositoryTests |
| 分支、标签和同步 | 创建、切换、删除、设置上游。用本地裸远端核对首次推送、Fetch、快进 Pull、分叉恢复及推送失败前后的引用 | BranchSwitchTests、FetchOutcomeTests、PullRecoveryTests、GuardedForcePushTests、RepositoryRemoteSyncTests |
| 贮藏、合并和历史改写 | 贮藏与恢复，合并冲突的保存、标记、继续和中止。验证 Cherry-pick、Revert、Reset、Rebase 的提交和工作区结果 | RepositoryWorkflowTests、GitInteractionTests、WorkspaceConflictEditingTests、HistoryResetTests、InteractiveRebaseTests |
| 图谱和提交记录 | 拓扑顺序、分叉合并的父线、分页边界、筛选投影、固定提交、HEAD 标记、仅远端节点、推送后虚实线与浅色、深色绘制 | CommitGraphTests、HistoryGraphColorsTests、HistoryRemoteScopeTests、HistoryPaginationTests、MainHistoryScopeTests、NativeCompactHistoryTableTests 的 Retina 用例 |
| 文件与版本对比 | 根提交和合并提交文件、文件改名、旧路径、新路径和文本块，两端交换和暂存区对比 | HistoryComparisonTests、GitRepositoryTests、HistorySelectionIntegrationTests、PatchPreviewRowsTests |

LearnHarness 只读检查仍得到 `main` 相对 `origin/main` 领先 1 条，`dev` 与 `origin/dev` 同步。对应回归用例在临时仓库完成推送和切回，核对 `main` 继续显示未推送。

## 修复与复测

完整回归执行 422 项 XCTest 和 2 项 Swift Testing，全部通过。随后用固定的页面快照消除 Release 构建中的并发捕获警告，复跑 29 项历史、图谱和同步测试，全部通过。架构及构建脚本检查通过。Release 0.1.38（40）已替换本机应用，安装后签名验证通过，构建产物目录已清理。

- G1 由 Git 的实际可达性决定节点是否仅在远端。即使本地分支尖端被隐藏，仍能画对共同祖先。测试用 `git rev-list --remotes --not --branches HEAD` 和离屏图谱样式交叉核对。
- G2 暂存差异和历史差异都把重命名两端交给 Git，分别与 `git diff --cached -M` 和 `git show -M` 逐字比较。
- G3 按 Git 装饰的逗号加空格切分，分支 `release,rc` 和标签 `v1,rc` 保持完整。
- G4 两提交对比保留路径变更。并排视图左右显示对应路径，统一视图显示两行路径，纯重命名没有虚假的增删行。
- T1 测试显式指定临时远端的 `--git-dir` 读回引用，保留本机的裸仓库安全配置。
- T2 Git 退出与输出读取的阻塞等待移到 Dispatch 工作线程。固定提交回归用例校验历史加载成功，也复测了冲突草稿退出保存、进程取消、超时与并发输出。

```sh
./scripts/build.sh --test-git-workflow-audit
./scripts/build.sh --check-architecture
AUVGIT_LAUNCH_AFTER_BUILD=0 ./scripts/build.sh
```

本轮范围为后台仓库集成和离屏原生组件。实际 SSH 或 HTTPS 登录、系统焦点与快捷键以及海量仓库容量属于独立验收项。
