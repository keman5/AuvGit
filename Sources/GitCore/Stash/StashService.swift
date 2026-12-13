import Foundation

/// Stash domain service: list, apply, drop and rename. Stateless.
actor StashService: RepositoryService {
    nonisolated let executor: GitExecutor
    let context: RepositoryContext

    init(executor: GitExecutor, context: RepositoryContext) {
        self.executor = executor
        self.context = context
    }
}
