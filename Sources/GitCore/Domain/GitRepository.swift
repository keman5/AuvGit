import Foundation

/// Facade for one repository. The public API is unchanged from the
/// pre-split single actor; internally every operation delegates to a domain
/// service actor (`HistoryService`, `WorkspaceService`, `RefService`,
/// `RemoteService`, `CompareService`, `StashService`) that shares one
/// `GitExecutor` and reaches its peers through `RepositoryContext`.
///
/// Concurrency contract, preserved from the single-actor design:
/// - Reads run in parallel: service actor methods interleave at every
///   `await`, exactly as the old actor's did, and different domains no
///   longer share an isolation domain at all.
/// - Writes keep their existing serialization (the app-layer runtime write
///   queue); no service adds or removes a write lock.
/// - All mutable cache state has a single owner, `HistoryService`, whose
///   identity transitions are single synchronous actor turns, so cache
///   identity changes and invalidation cannot be observed mid-transition
///   by reentrant calls. See `HistoryService` for the full design.
public actor GitRepository {
    public nonisolated let url: URL
    nonisolated let context: RepositoryContext
    nonisolated let historyService: HistoryService
    nonisolated let workspaceService: WorkspaceService
    nonisolated let refsService: RefService
    nonisolated let remoteService: RemoteService
    nonisolated let compareService: CompareService
    nonisolated let stashService: StashService

    public init(url: URL) {
        let root = url.standardizedFileURL
        self.url = root
        let executor = GitExecutor(url: root)
        let context = RepositoryContext(executor: executor)
        self.context = context
        self.historyService = HistoryService(executor: executor, context: context)
        self.workspaceService = WorkspaceService(executor: executor, context: context)
        self.refsService = RefService(executor: executor, context: context)
        self.remoteService = RemoteService(executor: executor, context: context)
        self.compareService = CompareService(executor: executor, context: context)
        self.stashService = StashService(executor: executor, context: context)
        context.bind(history: historyService, workspace: workspaceService, refs: refsService,
                     remote: remoteService, compare: compareService, stash: stashService)
        context.bindFacade(self)
    }

    public static func open(_ url: URL) async throws -> GitRepository {
        let result = try await GitProcess.run(at: url, arguments: ["rev-parse", "--show-toplevel"])
        let path = result.text.hasSuffix("\n") ? String(result.text.dropLast()) : result.text
        return GitRepository(url: URL(fileURLWithPath: path))
    }

    // MARK: - Executor helpers kept on the facade surface

    public func workflowRevision(_ value: String) async throws -> String {
        try await context.executor.workflowRevision(value)
    }
    public func workflowPath(_ path: String) throws {
        try context.executor.workflowPath(path)
    }
    func workflowRead(_ arguments: [String]) async throws -> String {
        try await context.executor.workflowRead(arguments)
    }
    func workflowRead(_ arguments: [String], authentication: NetworkAuthentication.CommandOptions,
                      outputLimitPolicy: GitOutputLimitPolicy = .fail) async throws -> String {
        try await context.executor.workflowRead(arguments, authentication: authentication,
                                                outputLimitPolicy: outputLimitPolicy)
    }
    func workflowShellPath(_ path: String) -> String {
        context.executor.workflowShellPath(path)
    }

    // MARK: - Internal diagnostics (tests)

    var fileHistoryTraversalCount: Int { get async { await historyService.fileHistoryTraversalCount } }
    var publicationTraversalCount: Int { get async { await historyService.publicationTraversalCount } }
    var unionTraversalCount: Int { get async { await historyService.unionTraversalCount } }
    func historyCacheSnapshot() async -> HistoryCacheSnapshot {
        await historyService.historyCacheSnapshot()
    }
    static func parseHistoryLog(_ data: Data, stashHashes: Set<String> = []) throws -> [GitCommit] {
        try HistoryService.parseHistoryLog(data, stashHashes: stashHashes)
    }
    static func workspaceTree(paths: Set<String>) -> [WorkspaceFileNode] {
        WorkspaceService.workspaceTree(paths: paths)
    }
}
