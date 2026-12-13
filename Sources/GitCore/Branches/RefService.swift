import Foundation

/// Reference domain service: branches, tags, upstream tracking and Git Flow. Stateless; ref moves are observed by `HistoryService` through the reference-state identity.
actor RefService: RepositoryService {
    nonisolated let executor: GitExecutor
    let context: RepositoryContext

    init(executor: GitExecutor, context: RepositoryContext) {
        self.executor = executor
        self.context = context
    }
}
