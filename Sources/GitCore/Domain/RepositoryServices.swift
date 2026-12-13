import Foundation

/// The service graph for one repository. `GitRepository` (the facade actor)
/// builds the context and its six domain services, binds them once during
/// initialization, and only then escapes to callers, so the peer references
/// are effectively immutable. The lock makes that binding safe to read from
/// any service actor without relying on publication ordering alone.
///
/// Cross-domain calls go through the context (`context.workspace.status()`)
/// instead of back through the facade, which keeps the dependency direction
/// explicit and avoids re-entering the facade actor mid-operation.
final class RepositoryContext: @unchecked Sendable {
    let executor: GitExecutor
    private let lock = NSLock()
    private var _history: HistoryService?
    private var _workspace: WorkspaceService?
    private var _refs: RefService?
    private var _remote: RemoteService?
    private var _compare: CompareService?
    private var _stash: StashService?
    private weak var _facade: GitRepository?

    init(executor: GitExecutor) { self.executor = executor }

    func bind(history: HistoryService, workspace: WorkspaceService, refs: RefService,
              remote: RemoteService, compare: CompareService, stash: StashService) {
        lock.withLock {
            _history = history; _workspace = workspace; _refs = refs
            _remote = remote; _compare = compare; _stash = stash
        }
    }

    var history: HistoryService { lock.withLock { _history! } }
    var workspace: WorkspaceService { lock.withLock { _workspace! } }
    var refs: RefService { lock.withLock { _refs! } }
    var remote: RemoteService { lock.withLock { _remote! } }
    var compare: CompareService { lock.withLock { _compare! } }
    var stash: StashService { lock.withLock { _stash! } }

    /// The owning facade, for the one operation that must return the
    /// repository itself (`openWorktreeIfAvailable` identity semantics).
    /// Weak: the facade owns the context, not the reverse.
    func bindFacade(_ facade: GitRepository) { lock.withLock { _facade = facade } }
    var facade: GitRepository? { lock.withLock { _facade } }
}

/// Common shape of the domain service actors. Each service owns its domain's
/// operations (and, for `HistoryService`, all mutable cache state); the
/// executor helpers below preserve the exact call surface the pre-split
/// `GitRepository` extensions used internally.
protocol RepositoryService: Actor {
    nonisolated var executor: GitExecutor { get }
    var context: RepositoryContext { get }
}

extension RepositoryService {
    nonisolated var url: URL { executor.url }
    func run(_ args: [String], allowedCodes: Set<Int32> = [0]) async throws -> GitOutput {
        try await executor.run(args, allowedCodes: allowedCodes)
    }
    nonisolated func fields(_ data: Data) -> [String] { executor.fields(data) }
    func validatedCommit(_ revision: String) async throws -> String {
        try await executor.validatedCommit(revision)
    }
    func validateBranch(_ name: String) async throws { try await executor.validateBranch(name) }
    nonisolated func validatePath(_ path: String) throws { try executor.validatePath(path) }
    func workflowRevision(_ value: String) async throws -> String {
        try await executor.workflowRevision(value)
    }
    func workflowRead(_ arguments: [String]) async throws -> String {
        try await executor.workflowRead(arguments)
    }
    func workflowRead(_ arguments: [String], authentication: NetworkAuthentication.CommandOptions,
                      outputLimitPolicy: GitOutputLimitPolicy = .fail) async throws -> String {
        try await executor.workflowRead(arguments, authentication: authentication, outputLimitPolicy: outputLimitPolicy)
    }
    nonisolated func workflowShellPath(_ path: String) -> String { executor.workflowShellPath(path) }
    nonisolated func workflowPath(_ path: String) throws { try executor.workflowPath(path) }
}
