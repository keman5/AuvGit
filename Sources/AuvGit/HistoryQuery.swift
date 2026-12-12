import GitCore

struct HistoryPageSource: Equatable {
    let query: HistoryQuery
    let references: HistoryReferenceState
}

/// The same query owns both history streams and their pagination offsets.
struct HistoryQuery: Equatable, Sendable {
    let cacheKey: [String]
    let search: String
    let author: String
    let path: String?
    let ref: String?
    let refs: [String]?
    let firstParent: Bool
    let stashHashes: [String]
    let includeRecyclable: Bool
    let incomingRefs: [String]?
    let retainsSelectedCommit: Bool

    init(cacheKey: [String], search: String, author: String, path: String?, ref: String?,
         refs: [String]?, firstParent: Bool, stashHashes: [String], includeRecyclable: Bool,
         incomingRefs: [String]?, retainsSelectedCommit: Bool) {
        self.cacheKey = cacheKey
        self.search = search
        self.author = author
        self.path = path
        // A checked ref set is the scope; the highlighted single ref only
        // navigates within it. GitRepository.log rejects ref+refs together,
        // so the set wins here instead of failing every checked-scope load
        // that also carries a highlighted reference.
        self.ref = refs == nil ? ref : nil
        self.refs = refs
        self.firstParent = firstParent
        self.stashHashes = stashHashes
        self.includeRecyclable = includeRecyclable
        self.incomingRefs = incomingRefs
        self.retainsSelectedCommit = retainsSelectedCommit
    }

    func localPage(in repository: GitRepository, limit: Int, skip: Int, references: HistoryReferenceState) async throws -> [GitCommit] {
        try await repository.log(limit: limit, skip: skip, search: search, path: path, ref: ref,
                                 author: author, firstParent: firstParent, refs: refs,
                                 stashHashes: stashHashes, includeRecyclable: includeRecyclable, capturedReferences: references)
    }

    func incomingPage(in repository: GitRepository, limit: Int, skip: Int, hasMore: Bool) async throws -> [GitCommit] {
        guard hasMore, let incomingRefs, !incomingRefs.isEmpty else { return [] }
        return try await repository.log(limit: limit, skip: skip, search: search, author: author,
                                        refs: incomingRefs, incomingOnly: true)
    }
}
