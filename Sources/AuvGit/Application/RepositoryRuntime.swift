import Foundation
import GitCore
import Observation

/// Phase 4 of the architecture refactor (docs/architecture/refactor-plan.md):
/// one runtime per repository session. `RepositoryStore` owns exactly one
/// instance for its lifetime and rebinds it when the shown repository
/// changes; sidebar context operations against other repositories go through
/// `RepositoryRuntimeRegistry`, keyed by repository URL, so writes to the
/// same repository still serialize across windows.
///
/// The runtime owns the pieces that used to be scattered across the store:
/// a monotonic generation, the last published `RepositorySnapshot`, the
/// refresh change set, coalesced reads (delegated to
/// `RepositoryReadCoordinator`, not reimplemented) and the serial write
/// queue with user-over-background priority. Presentation state stays in
/// the store; the runtime never touches SwiftUI.

/// Which parts of the repository snapshot a write invalidates. Refresh
/// consumers can narrow their work to these domains instead of assuming
/// everything changed; `.full` is the safe fallback whenever the mapping
/// cannot prove a narrower set.
struct RefreshChangeSet: Equatable, Sendable {
    struct Domains: OptionSet, Equatable, Sendable {
        let rawValue: Int
        static let files = Domains(rawValue: 1 << 0)
        static let staging = Domains(rawValue: 1 << 1)
        static let head = Domains(rawValue: 1 << 2)
        static let history = Domains(rawValue: 1 << 3)
        static let refs = Domains(rawValue: 1 << 4)
        static let stashes = Domains(rawValue: 1 << 5)
        static let all: Domains = [.files, .staging, .head, .history, .refs, .stashes]
    }

    var domains: Domains
    /// Affected paths when known (`nil` = every path in the domain).
    var paths: [String]?

    static let none = RefreshChangeSet(domains: [], paths: nil)
    static let full = RefreshChangeSet(domains: .all, paths: nil)

    var isFull: Bool { domains == .all && paths == nil }

    func union(_ other: RefreshChangeSet) -> RefreshChangeSet {
        RefreshChangeSet(domains: domains.union(other.domains),
                         paths: (paths == nil || other.paths == nil) ? nil : Array(Set(paths! + other.paths!)).sorted())
    }

    /// Maps an operation's declared refresh scope plus its name to a change
    /// set. The scope is authoritative for files-only and none; for full
    /// refreshes the name narrows the domains only when it unambiguously
    /// identifies the operation family (English keys and the Chinese names
    /// used at call sites). Anything unrecognized falls back to `.full`.
    static func from(scope: RefreshScope, operationName: String) -> RefreshChangeSet {
        switch scope {
        case .none:
            return .none
        case .filesOnly(let paths):
            return RefreshChangeSet(domains: [.files, .staging], paths: paths)
        case .full:
            break
        }
        let name = operationName.lowercased()
        func matches(_ needles: [String]) -> Bool { needles.contains { name.contains($0) } }
        // Order matters: check the widest families first so e.g. a merge
        // mentioning a branch still invalidates everything it can touch.
        if matches(["merge", "rebase", "reset", "revert", "cherry", "合并", "变基", "重置", "还原", "拣选"]) {
            return .full
        }
        if matches(["stash", "贮藏", "暂存区贮藏"]) {
            return RefreshChangeSet(domains: [.files, .staging, .stashes, .history], paths: nil)
        }
        if matches(["fetch", "pull", "push", "获取", "拉取", "推送"]) {
            return RefreshChangeSet(domains: [.files, .staging, .head, .history, .refs], paths: nil)
        }
        if matches(["commit", "提交"]) {
            return RefreshChangeSet(domains: [.files, .staging, .head, .history], paths: nil)
        }
        if matches(["checkout", "switch", "branch", "切换", "分支"]) {
            return RefreshChangeSet(domains: [.files, .staging, .head, .history, .refs], paths: nil)
        }
        if matches(["tag", "标签"]) {
            return RefreshChangeSet(domains: [.refs, .history], paths: nil)
        }
        if matches(["remote", "远程"]) {
            return RefreshChangeSet(domains: [.refs], paths: nil)
        }
        return .full
    }
}

/// Immutable summary of the repository state the store last published.
/// Counts and HEAD are captured from state the refresh already computed;
/// the snapshot is an identity/version carrier, not a second data store.
struct RepositorySnapshot: Equatable, Sendable {
    let generation: UInt64
    let repositoryURL: URL
    let capturedAt: Date
    let branch: String
    let headCommitID: String?
    let fileCount: Int
    let stagedCount: Int
    let conflictCount: Int
    let branchCount: Int
    let stashCount: Int
    let commitCount: Int
    let changeSet: RefreshChangeSet
}

/// A captured (generation, repository) pair. Async work captures a token
/// before reading and asks `RepositoryRuntime.isCurrent(_:)` before
/// writing results back, replacing the ad-hoc version-UUID comparisons
/// that were scattered across the store.
struct RepositoryRuntimeToken: Equatable, Sendable {
    let generation: UInt64
    let repositoryURL: URL?
}

@MainActor
@Observable
final class RepositoryRuntime {
    enum WritePriority: Int, Comparable, Sendable {
        case background = 0
        case user = 1
        static func < (lhs: WritePriority, rhs: WritePriority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private(set) var generation: UInt64 = 0
    private(set) var snapshot: RepositorySnapshot?
    private(set) var repositoryURL: URL?
    private(set) var lastChangeSet: RefreshChangeSet = .full

    /// Read coalescing is delegated to the existing coordinator (shared by
    /// default so windows on the same repository still share live reads).
    @ObservationIgnored let readCoordinator: RepositoryReadCoordinator
    /// Invoked when a user write is enqueued, so the store can wind down
    /// background sync (`cancelBackgroundRepositorySync`) before the write
    /// runs. Set by the owning store; nil in tests.
    @ObservationIgnored var onUserWriteEnqueued: (@MainActor () async -> Void)?

    @ObservationIgnored private var writeRunning = false
    @ObservationIgnored private var writeWaiters: [(id: UUID, priority: WritePriority,
                                                    continuation: CheckedContinuation<Void, Error>)] = []
    @ObservationIgnored private let genericReadPool = InFlightReadPool<String, GenericReadBox>()

    init(readCoordinator: RepositoryReadCoordinator = .shared) {
        self.readCoordinator = readCoordinator
    }

    // MARK: Identity & generation

    /// Rebinds to a (possibly different) repository. A different identity
    /// invalidates every outstanding token and drops the snapshot; binding
    /// the same repository again is a no-op.
    func bind(to url: URL?) {
        let normalized = url?.standardizedFileURL
        guard normalized != repositoryURL else { return }
        if let previous = repositoryURL { readCoordinator.invalidate(repository: previous) }
        repositoryURL = normalized
        snapshot = nil
        lastChangeSet = .full
        generation += 1
    }

    func captureToken() -> RepositoryRuntimeToken {
        RepositoryRuntimeToken(generation: generation, repositoryURL: repositoryURL)
    }

    func isCurrent(_ token: RepositoryRuntimeToken) -> Bool {
        token.generation == generation && token.repositoryURL == repositoryURL
    }

    func isCurrent(generation: UInt64, repositoryURL: URL?) -> Bool {
        isCurrent(RepositoryRuntimeToken(generation: generation,
                                         repositoryURL: repositoryURL?.standardizedFileURL))
    }

    /// Records that a write happened: outstanding read tokens go stale and
    /// the change set is remembered for the refresh that follows.
    func noteWrite(changeSet: RefreshChangeSet) {
        lastChangeSet = changeSet
        generation += 1
    }

    /// Publishes the snapshot a completed refresh produced and advances the
    /// generation, so results captured before this refresh cannot overwrite
    /// it. Returns the published snapshot.
    @discardableResult
    func publishSnapshot(repositoryURL url: URL, branch: String, headCommitID: String?,
                         fileCount: Int, stagedCount: Int, conflictCount: Int,
                         branchCount: Int, stashCount: Int, commitCount: Int,
                         changeSet: RefreshChangeSet, capturedAt: Date = Date()) -> RepositorySnapshot {
        if repositoryURL != url.standardizedFileURL { bind(to: url) }
        generation += 1
        lastChangeSet = changeSet
        let value = RepositorySnapshot(generation: generation, repositoryURL: url.standardizedFileURL,
                                       capturedAt: capturedAt, branch: branch, headCommitID: headCommitID,
                                       fileCount: fileCount, stagedCount: stagedCount,
                                       conflictCount: conflictCount, branchCount: branchCount,
                                       stashCount: stashCount, commitCount: commitCount,
                                       changeSet: changeSet)
        snapshot = value
        return value
    }

    // MARK: Coalesced reads (delegated)

    func status(repository: GitRepository) async throws -> [GitFile] {
        try await readCoordinator.status(repository: repository)
    }

    func changeState(repository: GitRepository, files: [GitFile]) async throws -> RepositoryChangeState {
        try await readCoordinator.changeState(repository: repository, files: files)
    }

    func upstreamDivergence(repository: GitRepository) async -> BranchDivergence? {
        await readCoordinator.upstreamDivergence(repository: repository)
    }

    func invalidateReads(repository: URL) {
        readCoordinator.invalidate(repository: repository)
    }

    /// Generic in-flight read coalescing for reads the coordinator does not
    /// model yet: concurrent callers with the same key share one execution,
    /// and completed work is never reused as a cache.
    func coalescedRead<Value: Sendable>(key: String,
                                        operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let box = try await genericReadPool.value(for: key) {
            GenericReadBox(try await operation())
        }
        guard let value = box.value as? Value else {
            throw RepositoryRuntimeError.readTypeMismatch(key: key)
        }
        return value
    }

    // MARK: Serial write queue

    var pendingWriteCount: Int { writeWaiters.count }
    var isWriteRunning: Bool { writeRunning }

    /// Runs `body` as the only write in flight for this repository.
    /// Queued user writes run before queued background writes (FIFO within
    /// a priority); a running write is never preempted. Cancellation while
    /// queued removes the waiter without running the body; cancellation
    /// while running propagates into the body as usual.
    /// `notifyBackground` is false when the caller already wound background
    /// sync down itself (files-only operations only stop it, without
    /// waiting, and must keep that timing).
    func enqueueWrite<Value>(priority: WritePriority = .user, notifyBackground: Bool = true,
                             body: @MainActor () async throws -> Value) async throws -> Value {
        if priority == .user, notifyBackground, let onUserWriteEnqueued {
            await onUserWriteEnqueued()
        }
        try await acquireWriteSlot(priority: priority)
        defer { releaseWriteSlot() }
        return try await body()
    }

    private func acquireWriteSlot(priority: WritePriority) async throws {
        try Task.checkCancellation()
        guard writeRunning || !writeWaiters.isEmpty else {
            writeRunning = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // User writes jump ahead of queued background writes but
                // stay behind earlier user writes.
                let index = priority == .user
                    ? (writeWaiters.firstIndex { $0.priority == .background } ?? writeWaiters.endIndex)
                    : writeWaiters.endIndex
                writeWaiters.insert((id, priority, continuation), at: index)
            }
        } onCancel: {
            Task { @MainActor in self.cancelWriteWaiter(id) }
        }
        // The slot was handed to us by releaseWriteSlot; if cancellation
        // raced with the handoff, pass the slot on instead of running.
        if Task.isCancelled {
            releaseWriteSlot()
            throw CancellationError()
        }
    }

    private func cancelWriteWaiter(_ id: UUID) {
        guard let index = writeWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = writeWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseWriteSlot() {
        guard !writeWaiters.isEmpty else {
            writeRunning = false
            return
        }
        // Hand the slot directly to the next waiter; writeRunning stays
        // true so no newcomer can slip between release and resumption.
        let next = writeWaiters.removeFirst()
        next.continuation.resume()
    }
}

enum RepositoryRuntimeError: Error, Equatable {
    case readTypeMismatch(key: String)
}

/// Type-erased box for the generic read pool. The value is only ever read
/// back as the `Value` the first caller for the key requested, and callers
/// only store Sendable values; the erased `Any` is why this is unchecked.
final class GenericReadBox: @unchecked Sendable {
    let value: Any
    init(_ value: Any) { self.value = value }
}

/// Runtimes for repositories that have no owning store session (sidebar
/// context operations), keyed by standardized repository path. Entries are
/// weak: a runtime lives only while some operation holds it, so the
/// registry never pins repositories the user has closed. The shown
/// repository's runtime is owned by its `RepositoryStore` instead, which
/// keeps snapshot/generation lifetime tied to the window session.
@MainActor
enum RepositoryRuntimeRegistry {
    private final class WeakBox {
        weak var runtime: RepositoryRuntime?
        init(_ runtime: RepositoryRuntime) { self.runtime = runtime }
    }

    private static var runtimes: [String: WeakBox] = [:]

    static func runtime(for url: URL) -> RepositoryRuntime {
        let key = url.standardizedFileURL.path
        if let existing = runtimes[key]?.runtime { return existing }
        let runtime = RepositoryRuntime()
        runtime.bind(to: url)
        runtimes[key] = WeakBox(runtime)
        return runtime
    }
}
