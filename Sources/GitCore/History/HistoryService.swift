import Foundation

/// History domain service and the single owner of all mutable
/// per-repository cache state.
///
/// Cache identity design (the atomicity the pre-split actor provided and
/// this split must not weaken):
/// - Every cache entry is tagged with the reference-state identity it was
///   computed under, and this actor is the only place identity transitions
///   happen. No other service reads or writes these caches.
/// - Each identity transition is a single synchronous actor turn: the
///   `*Lookup`/`*Store` helpers below contain no `await`, so an identity
///   swap, the invalidation of the previous identity's entries, and the
///   insertion of the new entry are never observable as an intermediate
///   state by a reentrant call.
/// - Traversals run outside those turns (reads stay parallel). Before a
///   result is stored, the caller re-reads the live reference identity and
///   only then calls the store helper in the same turn that observed the
///   revalidation result, so a result computed under moved refs is dropped
///   instead of poisoning the cache. File-history keys additionally embed
///   the identity, so a late-finishing call can never serve its rows under
///   another call's ref state.
/// - Writes do not invalidate caches directly; they move refs, which moves
///   the identity, which the next lookup observes atomically. Write
///   serialization itself is unchanged (the app-layer runtime write queue),
///   as is the rebase guard below.
actor HistoryService: RepositoryService {
    nonisolated let executor: GitExecutor
    let context: RepositoryContext

    var fileHistoryCache: [String: [GitCommit]] = [:]
    var fileHistoryCosts: [String: Int] = [:]
    var fileHistoryIdentity: String?
    var fileHistoryOrder: [String] = []
    var signatureCache: [String: String] = [:]
    var historyProjectionCache: (identity: String, parents: [String: [String]], refs: [String: [String]])?
    var publicationCache: (identity: String, hashes: Set<String>)?
    var remoteOnlyCache: (identity: String, hashes: Set<String>)?
    var shallowFile: URL?
    var graftsFile: URL?
    var unionHistoryCache: (key: String, ordered: [String])?
    /// Guards the fixed rebase-tools directory against actor-reentrant calls.
    var rebaseInFlight = false
    var fileHistoryTraversalCount = 0
    var publicationTraversalCount = 0
    var unionTraversalCount = 0

    init(executor: GitExecutor, context: RepositoryContext) {
        self.executor = executor
        self.context = context
    }

    // MARK: - Atomic cache turns (synchronous; no await may be added)

    /// Identity swap + invalidation + lookup as one turn. On a hit the LRU
    /// order is refreshed and eviction runs in the same turn.
    func fileHistoryLookup(identity: String, key: String) -> [GitCommit]? {
        if fileHistoryIdentity != identity {
            fileHistoryCache = [:]; fileHistoryCosts = [:]; fileHistoryOrder = []
            fileHistoryIdentity = identity
        }
        guard let cached = fileHistoryCache[key] else { return nil }
        touchFileHistory(key)
        return cached
    }

    /// Identity swap + invalidation + insertion + LRU eviction as one turn.
    func fileHistoryStore(identity: String, key: String, rows: [GitCommit]) {
        if fileHistoryIdentity != identity {
            fileHistoryCache = [:]; fileHistoryCosts = [:]; fileHistoryOrder = []
            fileHistoryIdentity = identity
        }
        fileHistoryCache[key] = rows
        fileHistoryCosts[key] = rows.reduce(0) { $0 + $1.body.utf8.count + $1.subject.utf8.count + 512 }
        touchFileHistory(key)
    }

    private func touchFileHistory(_ key: String) {
        fileHistoryOrder.removeAll { $0 == key }
        fileHistoryOrder.append(key)
        // Long commit messages must not turn a file-history cache into
        // unbounded memory, but a single oversized entry the user is
        // actively paging is kept rather than evicted on insertion.
        while fileHistoryOrder.count > 8 || fileHistoryCosts.values.reduce(0, +) > 32 * 1024 * 1024 {
            guard fileHistoryOrder.count > 1 else { break }
            let oldest = fileHistoryOrder.removeFirst()
            fileHistoryCache.removeValue(forKey: oldest)
            fileHistoryCosts.removeValue(forKey: oldest)
        }
    }

    func noteFileHistoryTraversal() { fileHistoryTraversalCount += 1 }
    func notePublicationTraversal() { publicationTraversalCount += 1 }
    func noteUnionTraversal() { unionTraversalCount += 1 }

    func publicationLookup(identity: String) -> Set<String>? {
        guard let cached = publicationCache, cached.identity == identity else { return nil }
        return cached.hashes
    }
    func publicationStore(identity: String, hashes: Set<String>) {
        publicationCache = (identity, hashes)
    }

    func remoteOnlyLookup(identity: String) -> Set<String>? {
        guard let cached = remoteOnlyCache, cached.identity == identity else { return nil }
        return cached.hashes
    }
    func remoteOnlyStore(identity: String, hashes: Set<String>) {
        remoteOnlyCache = (identity, hashes)
    }

    func projectionLookup(identity: String) -> (parents: [String: [String]], refs: [String: [String]])? {
        guard let cached = historyProjectionCache, cached.identity == identity else { return nil }
        return (cached.parents, cached.refs)
    }
    func projectionStore(identity: String, parents: [String: [String]], refs: [String: [String]]) {
        historyProjectionCache = (identity, parents, refs)
    }

    func unionLookup(key: String) -> [String]? {
        guard let cached = unionHistoryCache, cached.key == key else { return nil }
        return cached.ordered
    }
    func unionStore(key: String, ordered: [String]) {
        unionHistoryCache = (key, ordered)
    }

    /// Pending hashes for a signature batch, computed against the cache in
    /// one turn so concurrent batches agree on what is already known.
    func signaturePending(requested: Set<String>) -> [String] {
        requested.filter {
            signatureCache[$0] == nil && [40, 64].contains($0.count) && $0.allSatisfy(\.isHexDigit)
        }.sorted()
    }
    /// Merge a parsed batch and read back the requested subset in one turn.
    /// Signature presence is a property of immutable objects, so entries
    /// never need identity invalidation; the cache is still bounded so a
    /// long session paging huge histories cannot grow it without limit.
    func signatureStoreAndRead(_ parsed: [String: String], requested: Set<String>) -> [String: String] {
        if signatureCache.count + parsed.count > 50_000 { signatureCache = [:] }
        for (hash, status) in parsed { signatureCache[hash] = status }
        return signatureCache.filter { requested.contains($0.key) }
    }
    func signatureRead(requested: Set<String>) -> [String: String] {
        signatureCache.filter { requested.contains($0.key) }
    }

    /// Internal snapshot for concurrency tests: identity and the keys held
    /// under it, observed in one turn.
    func historyCacheSnapshot() -> HistoryCacheSnapshot {
        HistoryCacheSnapshot(
            fileHistoryIdentity: fileHistoryIdentity,
            fileHistoryKeys: fileHistoryOrder,
            fileHistoryCachedKeys: Array(fileHistoryCache.keys),
            publicationIdentity: publicationCache?.identity,
            remoteOnlyIdentity: remoteOnlyCache?.identity,
            projectionIdentity: historyProjectionCache?.identity,
            unionKey: unionHistoryCache?.key,
            signatureCount: signatureCache.count)
    }
}

/// One-turn view of `HistoryService` cache state for tests.
struct HistoryCacheSnapshot: Sendable {
    let fileHistoryIdentity: String?
    let fileHistoryKeys: [String]
    let fileHistoryCachedKeys: [String]
    let publicationIdentity: String?
    let remoteOnlyIdentity: String?
    let projectionIdentity: String?
    let unionKey: String?
    let signatureCount: Int
}
