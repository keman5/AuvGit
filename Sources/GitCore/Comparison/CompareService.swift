import Foundation

/// Comparison domain service: file comparison, streaming diffs and worktree save/resolve primitives. Stateless; the synchronous disk helpers are `nonisolated` because they only touch the repository root URL.
actor CompareService: RepositoryService {
    nonisolated let executor: GitExecutor
    let context: RepositoryContext

    init(executor: GitExecutor, context: RepositoryContext) {
        self.executor = executor
        self.context = context
    }
}
