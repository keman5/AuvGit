import Foundation

/// Remote domain service: fetch/pull/push, guarded force-push, background fetch and remote authentication. Stateless; credential handling and transport policy stay in `GitProcess`/`GitSecurityPolicy`.
actor RemoteService: RepositoryService {
    nonisolated let executor: GitExecutor
    let context: RepositoryContext

    init(executor: GitExecutor, context: RepositoryContext) {
        self.executor = executor
        self.context = context
    }
}
