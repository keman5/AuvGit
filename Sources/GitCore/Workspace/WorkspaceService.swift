import Foundation

/// Workspace domain service: status, staging, commit, file management, partial staging, conflict resolution and worktrees. Stateless; all mutable cache state lives in `HistoryService`, and write serialization is unchanged (app-layer runtime write queue).
actor WorkspaceService: RepositoryService {
    nonisolated let executor: GitExecutor
    let context: RepositoryContext

    init(executor: GitExecutor, context: RepositoryContext) {
        self.executor = executor
        self.context = context
    }
}
