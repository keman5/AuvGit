# 治理进度

## 2026-12-02 工作起点

- 分支 `codex/architecture-governance` 从 `9db0f6d` 建立。目标 worktree 与日常开发目录独立。
- 完成桌面端、GitCore、本地化、Codex 插件和开发发布链路的首轮盘点。记录了依赖方向、状态所有者、具体重复点及需要产品决策的事项。
- A01 已开始收集比较器、GitCore 写入保护、部分暂存及冲突操作的行为基线。
- A11 从版本库移除两个可从源码重新生成的 Python 缓存，并通过 Git 忽略规则覆盖后续生成。用 `git check-ignore` 验证规则。
