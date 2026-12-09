# AuvGit

AuvGit 是个原生 macOS Git 工作台。它把查看改动、整理提交、管理分支和同步远端放在一处，让日常 Git 操作在一个熟悉的 macOS 界面里完成。

<p>
  <img src="docs/screenshots/workspace.webp" width="100%" alt="AuvGit 主界面完整窗口，面板内以中英文标注各区域功能" />
</p>

## 可以做什么

- **快速看清有哪些改动**：按已修改、已暂存、未跟踪和冲突状态查看文件，也可以按名称或状态筛选。选择文件后可直接查看差异，比较工作区、索引与提交中的内容。
- **弄清改动从哪里来**：在提交历史中查看分支图和提交详情，按说明、正文、作者或提交 hash 搜索；也可以查看单个文件的历史，了解它在不同提交中的变化。
- **检查并编辑文件差异**：在比较器中并排或合并查看 HEAD、索引和工作区版本，支持工作区内容编辑、搜索和同步滚动。遇到冲突时，可以逐块检查并保存解决结果。
- **完成常见 Git 操作**：创建、切换、重命名和删除分支，执行 Fetch、Pull、Push，管理 stash，并摘取或还原提交。执行写操作前会检查仓库状态，并在需要时要求确认。
- **整理并提交工作**：选择文件进行暂存或取消暂存，编写提交说明并提交；也可修订上一次提交。工作区会同时显示文件状态、代码差异、提交历史和提交入口。
- **按自己的习惯使用**：支持简体中文、繁體中文、English 和日本語，可设置外观、编辑器、Git 命令、操作超时及远端认证。

下面展示提交历史、文件比较器和设置等完整应用界面：

<p>
  <img src="docs/screenshots/history.webp" width="100%" alt="AuvGit 提交历史与分支图完整窗口，100 条提交和变更文件列表" />
  <img src="docs/screenshots/comparison.webp" width="100%" alt="AuvGit 文件比较器完整窗口，展示 README 双侧差异" />
  <img src="docs/screenshots/preferences.webp" width="460" alt="AuvGit 设置完整窗口" />
</p>

`⌘O` 打开仓库，`⌘R` 刷新，`⌘T` 暂存所选文件。Pull 使用 fast-forward；远端认证沿用本机 Git 凭据和 SSH agent。

## 开始使用

需要 macOS 14 或更新版本，以及系统 Git。

```sh
./scripts/build.sh
```

构建脚本会生成并安装 `/Applications/AuvGit.app`。如只需生成构建产物，可运行 `./scripts/build.sh --no-install`。也可直接打开应用，再点击“打开仓库”；或从终端启动指定仓库：

```sh
swift run AuvGit --repo /absolute/path/to/repository
```

## 安全验收

```sh
python3 scripts/make-demo.py
```

脚本会创建一个临时 Git 仓库，包含合并历史及多种文件状态，可用于试用界面操作。

## 开发与限制

- 开发和测试约定见[开发文档](docs/DEVELOPMENT.md)；测试默认在后台执行。
- 完整功能计划见[路线图](docs/ROADMAP.md)。
- 文件比较器的行为和限制见[比较器说明](docs/FILE_COMPARE.md)。
- Pull 仅支持 fast-forward；合并提交暂不支持摘取或还原。
- 构建使用本机 ad-hoc 签名，尚未进行 Developer ID 签名或公证。
