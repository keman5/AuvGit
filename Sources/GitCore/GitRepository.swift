import Foundation

public struct HistoryReferenceState: Equatable, Sendable {
    let symbolicHead: String
    let refs: String
    let shallowBoundary: String
    let upstream: String?
    let recyclableCommits: [String]?
    let grafts: String

    public var head: String? {
        refs.split(separator: "\n").first { $0.hasSuffix(" HEAD") }?.split(separator: " ").first.map(String.init)
    }
    var identity: String { symbolicHead + refs + "\0" + shallowBoundary + "\0" + (upstream ?? "") + "\0" + grafts }
}

public actor GitRepository {
    public nonisolated let url: URL
    private var fileHistoryCache: [String: [GitCommit]] = [:]
    private var fileHistoryCosts: [String: Int] = [:]
    private var fileHistoryIdentity: String?
    private var fileHistoryOrder: [String] = []
    private var signatureCache: [String: String] = [:]
    private var historyProjectionCache: (identity: String, parents: [String: [String]], refs: [String: [String]])?
    private var publicationCache: (identity: String, hashes: Set<String>)?
    private var remoteOnlyCache: (identity: String, hashes: Set<String>)?
    private var shallowFile: URL?
    private var graftsFile: URL?
    private var unionHistoryCache: (key: String, ordered: [String])?
    /// Guards the fixed rebase-tools directory against actor-reentrant calls.
    var rebaseInFlight = false
    private(set) var fileHistoryTraversalCount = 0
    private(set) var publicationTraversalCount = 0
    private(set) var unionTraversalCount = 0

    /// References, detached HEAD and shallow boundaries determine reachability.
    /// Recyclable history also depends on commits retained only by reflogs.
    public func historyReferenceState(includeRecyclable: Bool = false) async throws -> HistoryReferenceState {
        async let upstream = upstreamCommit()
        let (head, refs) = try await historyReferences()
        // Strip only the record terminator; a path may itself end in a newline.
        func gitPath(_ name: String) async throws -> URL {
            let output = try await run(["rev-parse", "--git-path", name]).text
            let path = output.hasSuffix("\n") ? String(output.dropLast()) : output
            return URL(fileURLWithPath: path, relativeTo: url.appendingPathComponent("", isDirectory: true)).standardizedFileURL
        }
        if shallowFile == nil { shallowFile = try await gitPath("shallow") }
        if graftsFile == nil { graftsFile = try await gitPath("info/grafts") }
        let shallow = shallowFile.flatMap { try? Data(contentsOf: $0) } ?? Data()
        let grafts = graftsFile.flatMap { try? Data(contentsOf: $0) } ?? Data()
        let recyclable = includeRecyclable ? try await recyclableCommitHashes().sorted() : nil
        return try await HistoryReferenceState(symbolicHead: head, refs: refs,
                                               shallowBoundary: String(decoding: shallow, as: UTF8.self),
                                               upstream: upstream, recyclableCommits: recyclable,
                                               grafts: String(decoding: grafts, as: UTF8.self))
    }

    func historyReferences() async throws -> (head: String, refs: String) {
        async let refs = run(["--no-optional-locks", "show-ref", "--head"], allowedCodes: [0, 1]).text
        async let head = run(["--no-optional-locks", "symbolic-ref", "--quiet", "HEAD"], allowedCodes: [0, 1]).text
        return try await (head, refs)
    }
    public init(url: URL) { self.url = url.standardizedFileURL }
    public static func open(_ url: URL) async throws -> GitRepository {
        let result = try await GitProcess.run(at: url, arguments: ["rev-parse", "--show-toplevel"])
        let path = result.text.hasSuffix("\n") ? String(result.text.dropLast()) : result.text
        return GitRepository(url: URL(fileURLWithPath: path))
    }
    private func run(_ args: [String], allowedCodes: Set<Int32> = [0]) async throws -> GitOutput { try await GitProcess.run(at: url, arguments: args, allowedCodes: allowedCodes) }
    private func fields(_ data: Data) -> [String] { data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) } }
    public func status(paths: [String]? = nil) async throws -> [GitFile] {
        if let paths, paths.isEmpty { return [] }
        let args = ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"] + (paths.map { ["--"] + $0 } ?? [])
        let result = GitFile.parseStatus(try await run(args).data)
        if let paths, result.contains(where: { $0.indexStatus == "A" || $0.indexStatus == "D" }) {
            // Restricting porcelain to one end of a rename disguises R as A/D.
            // Discover crossing pairs from HEAD/index, then include both ends in
            // the scoped status. Unrelated working-tree files remain unread.
            let records = fields(try await run(["diff", "--cached", "--name-status", "-M", "--diff-filter=R", "-z"]).data)
            var expanded = Set(paths), index = 0
            while index + 2 < records.count {
                let old = records[index + 1], new = records[index + 2]
                if paths.contains(where: { old == $0 || new == $0 || old.hasPrefix($0 + "/") || new.hasPrefix($0 + "/") }) {
                    expanded.insert(old); expanded.insert(new)
                }
                index += 3
            }
            if expanded != Set(paths) { return try await status(paths: expanded.sorted()) }
        }
        return result
    }
    public func branches() async throws -> [GitBranch] {
        let output = try await run(["for-each-ref", "--format=%(HEAD)%00%(refname)%00%(symref)%00%(upstream:short)%00%(worktreepath)%00%(upstream:track)", "refs/heads", "refs/remotes"])
        // Parse the NUL token stream, not lines: a worktree path may contain
        // newlines. Records are newline-terminated, so each track field (which
        // never contains a newline) carries the next record's HEAD marker.
        let tokens = fields(output.data)
        var result: [GitBranch] = []
        var head = tokens.first ?? ""
        var index = 1
        while index + 4 < tokens.count {
            let refname = tokens[index], symref = tokens[index + 1], upstreamShort = tokens[index + 2]
            let worktree = tokens[index + 3], trackAndNext = tokens[index + 4]
            index += 5
            let currentHead = head
            let track: String
            if let newline = trackAndNext.lastIndex(of: "\n") {
                track = String(trackAndNext[..<newline])
                head = String(trackAndNext[trackAndNext.index(after: newline)...])
            } else { track = trackAndNext; head = "" }
            guard symref.isEmpty, refname.hasPrefix("refs/heads/") || refname.hasPrefix("refs/remotes/") else { continue }
            let remote = refname.hasPrefix("refs/remotes/")
            let upstream = remote || upstreamShort.isEmpty ? nil : upstreamShort
            let inSync = upstream != nil && track.isEmpty
            result.append(GitBranch(name: String(refname.dropFirst(remote ? 13 : 11)), isCurrent: currentHead == "*", isRemote: remote,
                             upstream: upstream, worktreePath: worktree.isEmpty ? nil : worktree,
                             ahead: inSync ? 0 : Self.trackingCount(track, direction: "ahead"),
                             behind: inSync ? 0 : Self.trackingCount(track, direction: "behind")))
        }
        return result
    }
    public func currentBranch() async throws -> String {
        let symbolic = try await run(["symbolic-ref", "--quiet", "--short", "HEAD"], allowedCodes: [0, 1])
        if symbolic.code == 0 { return symbolic.text.trimmingCharacters(in: .newlines) }
        return "Detached " + (try await run(["rev-parse", "--short", "HEAD"])).text.trimmingCharacters(in: .newlines)
    }
    private func upstreamCommit() async throws -> String? {
        let upstream = try await run(["rev-parse", "--verify", "@{upstream}"], allowedCodes: [0, 128])
        guard upstream.code == 0 else { return nil }
        return upstream.text.trimmingCharacters(in: .newlines)
    }

    /// At most `limit` hashes in rev-list order; callers must not treat a
    /// full-size result as the complete unpushed set.
    public func localUnpushedCommitHashes(limit: Int) async throws -> Set<String>? {
        guard let upstream = try await upstreamCommit() else { return nil }
        guard limit > 0 else { return [] }
        let output = try await run(["rev-list", "--max-count=" + String(limit), upstream + "..HEAD", "--"])
        return Set(output.text.split(separator: "\n").map(String.init))
    }

    /// Show commits ahead of the current branch's upstream as outgoing, even
    /// when another remote branch already contains them.
    public func graphUnpushedCommitHashes(in commits: [GitCommit], references: HistoryReferenceState? = nil) async throws -> Set<String> {
        guard !commits.isEmpty else { return [] }
        let state = if let references { references } else { try await historyReferenceState() }
        let identity = state.identity
        if let cached = publicationCache, cached.identity == identity {
            return cached.hashes.intersection(commits.map(\.hash))
        }
        let head = state.head.map { [$0] } ?? []
        async let unpublished = run(["rev-list", "--branches"] + head + ["--not", "--remotes", "--"])
        var hashes: Set<String> = []
        if let head = state.head, let upstream = state.upstream, head != upstream {
            // A local-branch upstream is not a publication boundary; the
            // --not --remotes walk above already covers unpublished commits.
            let symbolic = try await run(["rev-parse", "--symbolic-full-name", "@{upstream}"], allowedCodes: [0, 128]).text
                .trimmingCharacters(in: .newlines)
            if !symbolic.hasPrefix("refs/heads/") {
                let outgoing = try await run(["rev-list", upstream + ".." + head, "--"])
                hashes.formUnion(outgoing.text.split(separator: "\n").map(String.init))
            }
        }
        try await hashes.formUnion(unpublished.text.split(separator: "\n").map(String.init))
        try Task.checkCancellation()
        publicationTraversalCount += 1
        // Do not poison the cache if refs moved while the live walks ran.
        if try await historyReferenceState().identity == identity {
            publicationCache = (identity, hashes)
        }
        return hashes.intersection(commits.map(\.hash))
    }

    /// Include local commits even when their branches or tips are hidden by a log filter.
    public func remoteOnlyCommitHashes(references: HistoryReferenceState) async throws -> Set<String>? {
        guard references.refs.contains(" refs/remotes/") else { return nil }
        let identity = references.identity
        if let cached = remoteOnlyCache, cached.identity == identity { return cached.hashes }
        let head = references.head.map { [$0] } ?? []
        // Commits retained by a local tag or the stash are not remote-only.
        let stash = references.refs.contains(" refs/stash\n") || references.refs.hasSuffix(" refs/stash") ? ["^refs/stash"] : []
        let output = try await run(["rev-list", "--remotes"] + stash + ["--not", "--branches", "--tags"] + head + ["--"])
        try Task.checkCancellation()
        let hashes = Set(output.text.split(separator: "\n").map(String.init))
        if try await historyReferenceState().identity == identity {
            remoteOnlyCache = (identity, hashes)
        }
        return hashes
    }

    public func worktrees() async throws -> [GitWorktree] {
        GitWorktree.parsePorcelain(try await run(["worktree", "list", "--porcelain", "-z"]).data)
    }

    public func commonGitDirectory() async throws -> URL {
        let output = try await run(["rev-parse", "--git-common-dir"]).text
        // Strip the record terminator while preserving any newline in the path.
        let path = output.utf8.last == 10 ? String(decoding: output.utf8.dropLast(), as: UTF8.self) : output
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true) }
        return url.appendingPathComponent(path, isDirectory: true).standardizedFileURL
    }

    public func openWorktreeIfAvailable(_ worktree: GitWorktree) async -> GitRepository? {
        guard !worktree.isBare, !worktree.isPrunable else { return nil }
        let location = URL(fileURLWithPath: worktree.path)
        if RepositoryLocation.matches(location, url) { return self }
        guard let repository = try? await Self.open(location),
              RepositoryLocation.matches(location, repository.url) else { return nil }
        async let sourceDirectory = commonGitDirectory()
        async let candidateDirectory = repository.commonGitDirectory()
        guard let (source, candidate) = try? await (sourceDirectory, candidateDirectory),
              RepositoryLocation.matches(source, candidate) else { return nil }
        return repository
    }

    public func log(limit: Int = 200, skip: Int = 0, search: String = "", path: String? = nil, ref: String? = nil, author: String = "", firstParent: Bool = false, refs: [String]? = nil, stashHashes: [String] = [], includeRecyclable: Bool = false, incomingOnly: Bool = false, capturedReferences: HistoryReferenceState? = nil) async throws -> [GitCommit] {
        // Ambiguous combinations used to silently drop one side of the query.
        guard ref == nil || refs == nil else { throw GitError("Pass either a single ref or a ref set, not both") }
        guard !incomingOnly || (stashHashes.isEmpty && !includeRecyclable) else {
            throw GitError("Incoming-only history cannot include stash or recyclable commits")
        }
        guard path != nil || !search.contains("\n") else { throw GitError("History search must be a single line") }
        let recyclable: [String]?
        if includeRecyclable && !incomingOnly {
            if let captured = capturedReferences?.recyclableCommits { recyclable = captured }
            else { recyclable = try await recyclableCommitHashes().sorted() }
        } else { recyclable = nil }
        guard let path else {
            let rows = try await readLog(limit: limit, skip: skip, search: search, path: nil, ref: ref, author: author,
                firstParent: firstParent, refs: refs, stashHashes: stashHashes, recyclable: recyclable, incomingOnly: incomingOnly)
            return search.isEmpty && author.isEmpty ? rows : try await projectedHistory(rows)
        }
        try validatePath(path)
        let baseIdentity = try await historyReferenceState().identity
        var identity = baseIdentity
        // Reflog selectors and the recyclable scope may change while every
        // ordinary ref returns to its previous hash. Resolve those dependencies.
        for revision in (refs ?? []) + (ref.map { [$0] } ?? []) where revision.contains("@{") {
            identity += "\0" + (try await validatedCommit(revision))
        }
        if let recyclable { identity += "\0" + recyclable.joined(separator: "\n") }
        if fileHistoryIdentity != identity {
            fileHistoryCache = [:]; fileHistoryCosts = [:]; fileHistoryOrder = []; fileHistoryIdentity = identity
        }
        // Encode fields to keep paths and revision names unambiguous. Filters and
        // pagination do not change rename traversal, so share the complete result.
        // The identity is part of the key so a reentrant call that finishes
        // late can never serve its rows under another call's ref state.
        let key = String(decoding: try JSONEncoder().encode([identity, path, ref ?? "", String(firstParent), String(includeRecyclable), String(incomingOnly)]
            + (refs.map { ["refs"] + $0.sorted() } ?? ["default"]) + ["stashes"] + stashHashes.sorted()), as: UTF8.self)
        let rows: [GitCommit]
        var cacheable = true
        if let cached = fileHistoryCache[key] {
            rows = cached
        } else {
            rows = try await readLog(limit: limit, skip: 0, search: "", path: path, ref: ref, author: "",
                firstParent: firstParent, refs: refs, stashHashes: stashHashes, recyclable: recyclable, incomingOnly: incomingOnly)
            try Task.checkCancellation()
            fileHistoryTraversalCount += 1
            cacheable = try await historyReferenceState().identity == baseIdentity
            if cacheable {
                if fileHistoryIdentity != identity {
                    fileHistoryCache = [:]; fileHistoryCosts = [:]; fileHistoryOrder = []; fileHistoryIdentity = identity
                }
                fileHistoryCache[key] = rows
                fileHistoryCosts[key] = rows.reduce(0) { $0 + $1.body.utf8.count + $1.subject.utf8.count + 512 }
            }
        }
        if cacheable {
            fileHistoryOrder.removeAll { $0 == key }; fileHistoryOrder.append(key)
            // Long commit messages must not turn a file-history cache into
            // unbounded memory, but a single oversized entry the user is
            // actively paging is kept rather than evicted on insertion.
            while fileHistoryOrder.count > 8 || fileHistoryCosts.values.reduce(0, +) > 32 * 1024 * 1024 {
                guard fileHistoryOrder.count > 1 else { break }
                let oldest = fileHistoryOrder.removeFirst()
                fileHistoryCache.removeValue(forKey: oldest); fileHistoryCosts.removeValue(forKey: oldest)
            }
        }
        let matching = rows.lazy.filter { (search.isEmpty || $0.body.range(of: search, options: .caseInsensitive) != nil)
            && (author.isEmpty || $0.author.range(of: author, options: .caseInsensitive) != nil
                || $0.authorEmail.range(of: author, options: .caseInsensitive) != nil) }
        return try await projectedHistory(Array(matching.dropFirst(max(0, skip)).prefix(max(0, limit))))
    }
    private func readLog(limit: Int, skip: Int, search: String, path: String?, ref: String?, author: String,
                         firstParent: Bool, refs: [String]?, stashHashes: [String], recyclable: [String]?, incomingOnly: Bool) async throws -> [GitCommit] {
        if let refs, refs.isEmpty, stashHashes.isEmpty, recyclable == nil { return [] }
        var args = ["-c", "log.showSignature=false", "log", "--topo-order", "--decorate=full", "-z", "--format=%H%x00%P%x00%aN%x00%at%x00%s%x00%B%x00%D%x00%aE%x00%cN%x00%cE%x00%ct"]
        if firstParent { args.append("--first-parent") }
        if path == nil { args += ["--max-count=\(max(0,limit))", "--skip=\(max(0,skip))"] }
        if path == nil && !author.isEmpty { args += ["--fixed-strings", "--regexp-ignore-case", "--author=" + author] }
        if path == nil && !search.isEmpty { args += ["--fixed-strings", "--regexp-ignore-case", "--grep=" + search] }
        let head = try await run(["rev-parse", "--verify", "HEAD"], allowedCodes: [0, 128])
        if refs == ["HEAD"], head.code != 0, stashHashes.isEmpty, recyclable == nil { return [] }
        if ref == "HEAD", refs == nil, head.code != 0, stashHashes.isEmpty, recyclable == nil { return [] }
        var revisionInput: URL?
        var stashSet = Set<String>()
        defer { if let revisionInput { try? FileManager.default.removeItem(at: revisionInput) } }
        if incomingOnly {
            if let refs { for value in Set(refs).sorted() { args.append(try await validatedCommit(value)) } }
            else { args.append("--remotes") }
            args += ["--not", "--branches"]
            if head.code == 0 { args.append("HEAD") }
        } else if recyclable != nil || !stashHashes.isEmpty {
            // Enumerate normal history independently so stash index/untracked parents
            // do not enter the log, and first-parent applies only to branch commits.
            var selected = Set(recyclable ?? [])
            for hash in Set(stashHashes) {
                let resolved = try await validatedCommit(hash)
                selected.insert(resolved); stashSet.insert(resolved)
            }
            let normalRefs = refs ?? (ref.map { [$0] } ?? [])
            var revisions: [String] = []
            for value in Set(normalRefs).sorted() {
                if value == "HEAD", head.code != 0 { continue }
                revisions.append(try await validatedCommit(value))
            }
            if refs == nil, ref == nil, !stashHashes.isEmpty {
                revisions += ["--exclude=refs/stash", "--all"]
                if head.code == 0 { revisions.append("HEAD") }
            }
            // Cache the ordered union so paging does not retraverse the whole
            // history; the key pins every input that can change the order.
            let identity = try await historyReferenceState().identity
            let cacheKey = ([identity, String(firstParent)] + revisions + ["selected"] + selected.sorted()).joined(separator: "\0")
            let ordered: [String]
            if let cached = unionHistoryCache, cached.key == cacheKey {
                ordered = cached.ordered
            } else {
                // Stream both traversals to disk so large histories are not
                // bounded by the 32 MB in-memory output limit.
                func streamedHashes(_ arguments: [String], input: URL? = nil) async throws -> [String] {
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-revlist-" + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: file) }
                    _ = try await GitProcess.run(at: url, arguments: arguments, outputFile: file, inputFile: input)
                    let data = try Data(contentsOf: file)
                    return data.split(separator: 10).map { String(decoding: $0, as: UTF8.self) }
                }
                if !revisions.isEmpty {
                    let traversal = ["rev-list"] + (firstParent ? ["--first-parent"] : []) + revisions + ["--"]
                    selected.formUnion(try await streamedHashes(traversal))
                }
                if selected.isEmpty { return [] }
                let input = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-history-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: input) }
                try Data((selected.sorted().joined(separator: "\n") + "\n").utf8).write(to: input, options: .atomic)
                // Date sorting can put a parent before its child when clocks
                // differ. Order the union before pagination, then retain only
                // requested hashes so stash index/untracked parents do not
                // leak into the graph.
                ordered = try await streamedHashes(["rev-list", "--topo-order", "--stdin", "--"], input: input)
                    .filter { selected.contains($0) }
                unionTraversalCount += 1
                if ordered.count <= 1_000_000, try await historyReferenceState().identity == identity {
                    unionHistoryCache = (cacheKey, ordered)
                }
            }
            if ordered.isEmpty { return [] }
            let input = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-history-" + UUID().uuidString)
            try Data((ordered.joined(separator: "\n") + "\n").utf8).write(to: input, options: .atomic)
            revisionInput = input
            args += ["--no-walk=unsorted", "--stdin"]
        } else if let refs {
            for value in Set(refs).sorted() { args.append(try await validatedCommit(value)) }
        } else if let ref { args.append(try await validatedCommit(ref)) }
        else if path != nil { if head.code == 0 { args.append("HEAD") } }
        else { args.append("--all"); if head.code == 0 { args.append("HEAD") } }
        if let path { try validatePath(path); args += ["--follow", "--", path] }
        else { args.append("--") }
        let output: GitOutput
        if path != nil {
            // File history is unpaginated; stream it past the output limit.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-log-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let streamed = try await GitProcess.run(at: url, arguments: args, allowedCodes: [0, 128], outputFile: file, inputFile: revisionInput)
            output = GitOutput(data: (try? Data(contentsOf: file)) ?? Data(), error: streamed.error, code: streamed.code)
        } else {
            output = try await GitProcess.run(at: url, arguments: args, allowedCodes: [0, 128], inputFile: revisionInput)
        }
        if output.code != 0 {
            // Only an unborn/empty repository reads as empty history; other
            // failures (corruption, missing objects) must surface.
            var unborn = output.error.contains("does not have any commits yet")
            if !unborn, output.error.contains("unknown revision") {
                unborn = (try await run(["show-ref"], allowedCodes: [0, 1])).code == 1
            }
            if unborn { return [] }
            throw GitError(output.error)
        }
        return try Self.parseHistoryLog(output.data, stashHashes: stashSet)
    }
    /// Parses the NUL-separated log stream. Records are 11 fields per commit
    /// plus the empty tail; a NUL inside a field (e.g. a commit message)
    /// shifts every later field, so reject instead of emitting shifted rows.
    /// Internal so the malformed-stream guard is directly testable: git's own
    /// %B expansion truncates at a NUL, so a real repository cannot produce
    /// the shifted stream through `log`.
    static func parseHistoryLog(_ data: Data, stashHashes: Set<String> = []) throws -> [GitCommit] {
        let tokens = data.split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard tokens.count == 1 || (tokens.count - 1) % 11 == 0 else {
            throw GitError("History contains a malformed commit record")
        }
        func isObjectID(_ value: String) -> Bool { [40, 64].contains(value.count) && value.allSatisfy(\.isHexDigit) }
        var result: [GitCommit] = []
        for i in stride(from: 0, to: max(0, tokens.count - 10), by: 11) {
            let parents = tokens[i+1].split(separator: " ").map(String.init)
            guard isObjectID(tokens[i]), parents.allSatisfy(isObjectID),
                  let authored = TimeInterval(tokens[i+3]), let committed = TimeInterval(tokens[i+10]) else {
                throw GitError("History contains a malformed commit record")
            }
            var commit = GitCommit(hash: tokens[i], parents: parents, author: tokens[i+2], date: Date(timeIntervalSince1970: authored), subject: tokens[i+4], body: tokens[i+5], refs: tokens[i+6].components(separatedBy: ", ").filter { !$0.isEmpty }, authorEmail: tokens[i+7], committer: tokens[i+8], committerEmail: tokens[i+9], committedDate: Date(timeIntervalSince1970: committed))
            if stashHashes.contains(commit.hash) {
                // Index/untracked parents never appear as rows; keep them out
                // of the graph so their lanes do not dangle to the frontier.
                commit = commit.historyPresentation(graphParents: Array(parents.prefix(1)))
            }
            result.append(commit)
        }
        return result
    }
    /// Reflog-retained commits that no ordinary ref or current HEAD can reach.
    /// This is read-only and does not run fsck, prune, or expire reflogs.
    public func recyclableCommitHashes() async throws -> [String] {
        var args = ["rev-list", "--reflog", "--not", "--all"]
        if (try await run(["rev-parse", "--verify", "HEAD"], allowedCodes: [0, 128])).code == 0 { args.append("HEAD") }
        args.append("--")
        var candidates = Set(try await run(args).text.split(separator: "\n").map(String.init))
        guard !candidates.isEmpty else { return [] }
        // The stash reflog makes older stash entries and their index/untracked
        // pseudo-commits look recyclable; they belong to the stash, not here.
        let stashWalk = try await run(["rev-list", "--walk-reflogs", "--parents", "refs/stash", "--"], allowedCodes: [0, 128])
        if stashWalk.code == 0 {
            let original = candidates
            for line in stashWalk.text.split(separator: "\n") {
                let fields = line.split(separator: " ").map(String.init)
                candidates.subtract(fields) // stash commit plus all its parents
                // The first parent is ordinary history and may genuinely be
                // recyclable through another reflog.
                if fields.count > 1, original.contains(fields[1]) { candidates.insert(fields[1]) }
            }
        }
        guard !candidates.isEmpty else { return [] }
        // Dropped stashes leave no reflog entry to walk; their pseudo-commits
        // are still recognizable by subject and must not surface as rows.
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-recyclable-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: input) }
        try Data((candidates.sorted().joined(separator: "\n") + "\n").utf8).write(to: input, options: .atomic)
        let listing = try await GitProcess.run(at: url, arguments: ["-c", "log.showSignature=false", "log", "--no-walk=unsorted", "--stdin", "-z", "--format=%H%x00%s", "--"], inputFile: input)
        let tokens = fields(listing.data)
        var result: [String] = []
        for i in stride(from: 0, to: max(0, tokens.count - 1), by: 2) {
            let subject = tokens[i + 1]
            if subject.hasPrefix("index on ") || subject.hasPrefix("untracked files on ") { continue }
            result.append(tokens[i])
        }
        return result
    }
    /// Full names retain local/remote identity even when their display names collide.
    public func branchesContaining(commit: String) async throws -> [String] {
        let hash = try await validatedCommit(commit)
        return try await run(["for-each-ref", "--contains=" + hash, "--format=%(refname)", "refs/heads", "refs/remotes"]).text.split(separator: "\n").map(String.init)
    }
    public func commitFiles(hash: String) async throws -> [GitCommitFile] {
        let revision = try await validatedCommit(hash)
        let tokens = fields(try await run(["show", "--format=", "--root", "--first-parent", "--name-status", "-M", "-z", revision, "--"]).data)
        var result: [GitCommitFile] = [], i = 0, seen = Set<String>()
        while i + 1 < tokens.count {
            let status = tokens[i]; i += 1
            guard !status.isEmpty else { continue }
            let first = tokens[i]; i += 1
            let rename = status.hasPrefix("R") || status.hasPrefix("C")
            let path: String
            if rename && i < tokens.count { path = tokens[i]; i += 1 } else { path = first }
            if seen.insert(path).inserted { result.append(GitCommitFile(path: path, status: status, originalPath: rename ? first : nil)) }
        }
        return result
    }
    public func commitLineStats(hash: String) async throws -> GitCommitLineStats {
        let revision = try await validatedCommit(hash)
        let records = fields(try await run(["show", "--format=", "--root", "--first-parent", "--numstat", "--no-ext-diff", "--no-textconv", "-M", "-z", revision, "--"]).data)
        var additions = 0, deletions = 0, index = 0
        while index < records.count {
            let record = records[index]; index += 1
            if record.isEmpty { continue }
            let fields = record.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3, fields[0] == "-" || Int(fields[0]) != nil,
                  fields[1] == "-" || Int(fields[1]) != nil else { continue }
            additions += Int(fields[0]) ?? 0
            deletions += Int(fields[1]) ?? 0
            // A rename record has an empty path field; the old and new paths
            // follow as their own records and must not be counted as stats
            // even when a path itself looks like "1\t2\tname".
            if fields.count == 3, fields[2].isEmpty { index += 2 }
        }
        return GitCommitLineStats(additions: additions, deletions: deletions)
    }
    public func diff(target: DiffTarget, ignoreWhitespace: Bool = false) async throws -> String {
        var args = ["diff", "--no-ext-diff", "--no-textconv", "--no-color"]
        if ignoreWhitespace { args.append("--ignore-all-space") }
        switch target {
        case let .worktree(path, untracked):
            if untracked { args += ["--no-index", "--", "/dev/null", path]; return try await run(args, allowedCodes: [0,1]).text }
            args += ["--", path]
        case let .staged(path):
            let originalPath = try await status(paths: [path]).first { $0.path == path && $0.isStaged }?.originalPath
            args += ["--cached", "-M", "--", path] + (originalPath.map { [$0] } ?? [])
        case let .between(from, to, path, originalPath):
            // Comparing a virtual endpoint with itself is empty; the bare
            // argument list would otherwise mean index vs working tree.
            guard from != to else { return "" }
            let paths = Array(Set([path] + (originalPath.map { [$0] } ?? []))).sorted()
            args += ["-M"] + (try await historyDiffArguments(from: from, to: to)) + ["--"] + paths
        case let .commit(hash, path):
            let revision = try await workflowRevision(hash)
            let originalPath = try await commitFiles(hash: revision).first { $0.path == path }?.originalPath
            args = ["show", "--format=", "--root", "--first-parent", "--no-ext-diff", "--no-textconv", "--no-color", "-M"]
                + (ignoreWhitespace ? ["--ignore-all-space"] : []) + [revision, "--", path]
                + (originalPath.map { [$0] } ?? [])
        }
        return try await run(args).text
    }
    public func stage(paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let entries = try await status(paths: paths)
        guard !entries.contains(where: \.isConflict) else {
            throw GitError("Resolve unmerged conflicts before staging.")
        }
        let originals = entries.compactMap(\.originalPath)
        let renameOrigins = Set(entries.compactMap(\.originalPath))
        let tracked = Set(fields(try await run(["ls-files", "-z", "--"] + Array(Set(paths + originals)).sorted()).data))
        let targets = Set(paths + originals).filter { path in
            // Once a rename is staged, its old path is absent from both disk and index.
            !renameOrigins.contains(path) || tracked.contains(path) || (try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(path).path)) != nil
        }.sorted()
        var parentTypes: [String: FileAttributeType] = [:]
        let obstructed = Set(targets.filter { path in
            var parent = URL(fileURLWithPath: path, relativeTo: url).deletingLastPathComponent()
            while parent.path.hasPrefix(url.path + "/") {
                let type = parentTypes[parent.path] ?? ((try? FileManager.default.attributesOfItem(atPath: parent.path)[.type]) as? FileAttributeType)
                if let type { parentTypes[parent.path] = type; if type != .typeDirectory { return true } }
                parent.deleteLastPathComponent()
            }
            return false
        })
        // A replaced directory's old children must be removed without traversing its new symlink/file.
        let additions = targets.filter { !obstructed.contains($0) }
        if !additions.isEmpty { _ = try await run(["add", "--"] + additions) }
        let removals = obstructed.filter { tracked.contains($0) }.sorted()
        if !removals.isEmpty {
            do { _ = try await run(["update-index", "--force-remove", "--"] + removals) }
            catch {
                throw GitError("Staging partially completed: additions were staged, but removing replaced paths failed and the index may be partially updated. Refresh and review the staged files. (\(error.localizedDescription))")
            }
        }
    }
    public func unstage(paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let entries = try await status(paths: paths)
        // Resetting an unmerged path would collapse its three index stages
        // back to HEAD and silently "resolve" the conflict.
        guard !entries.contains(where: \.isConflict) else {
            throw GitError("Resolve unmerged conflicts before unstaging.")
        }
        let selected = Set(paths)
        let originals = entries.filter { selected.contains($0.path) }.compactMap(\.originalPath)
        let head = try await run(["rev-parse", "--verify", "HEAD"], allowedCodes: [0,128])
        let targets = Array(Set(paths + originals)).sorted()
        if head.code == 0 { _ = try await run(["reset", "--quiet", "HEAD", "--"] + targets) }
        else { _ = try await run(["rm", "--cached", "--quiet", "--ignore-unmatch", "--"] + targets) }
    }
    public func commit(message: String, amend: Bool = false) async throws {
        // During rebase/cherry-pick/revert the concluding action is Continue,
        // not an ordinary commit (which would leave the sequencer state
        // behind). A merge concludes with an ordinary commit, never an amend
        // that rewrites the merge base under MERGE_HEAD.
        if let operation = try await operationState() {
            if operation.requiresContinue {
                // An interactive rebase stopped at `edit` is finished by
                // amending HEAD and then Continue; that amend is part of the
                // continue flow, not an ordinary commit. Everything else
                // (ordinary commits, conflict stops, cherry-pick/revert)
                // must still go through Continue.
                var editStopAmend = false
                if operation == .rebase && amend { editStopAmend = try await rebaseStoppedForEdit() }
                if !editStopAmend {
                    throw GitError("A \(operation.rawValue) is in progress. Resolve conflicts and use Continue instead of committing.")
                }
            }
            if amend && operation == .merge { throw GitError("Cannot amend while a merge is in progress. Commit the merge instead.") }
        }
        _ = try await run(["commit"] + (amend ? ["--amend"] : []) + (GitRuntimePreferences.shared.commitCleanup == "default" ? [] : ["--cleanup=" + GitRuntimePreferences.shared.commitCleanup]) + ["-m", message])
    }
    public func checkout(branch: String) async throws { _ = try await run(["switch", "--", branch]) }
    /// `switch -c` creates the ref only when checkout succeeds, including on the
    /// retry after an overwrite refusal. Never reset an existing local branch.
    public func checkoutNewTrackingBranch(name: String, remoteReference: String) async throws {
        try await validateBranch(name)
        guard remoteReference.hasPrefix("refs/remotes/") else { throw GitError("Invalid remote branch") }
        _ = try await validatedCommit(remoteReference)
        _ = try await run(["switch", "--track=direct", "-c", name, "--", remoteReference])
    }
    public func createBranch(name: String) async throws { try await validateBranch(name); _ = try await run(["switch", "-c", name]) }
    private func validatedCommit(_ revision: String) async throws -> String {
        guard !revision.isEmpty, !revision.hasPrefix("-"), !revision.contains("\0") else { throw GitError("Invalid revision") }
        return try await run(["rev-parse", "--verify", "--end-of-options", revision + "^{commit}"]).text.trimmingCharacters(in: .newlines)
    }
    private func validateBranch(_ name: String) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0") else { throw GitError("Invalid branch name") }
        _ = try await run(["check-ref-format", "refs/heads/" + name])
    }
    private func validatePath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains(".."),
              !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { throw GitError("Invalid repository path") }
        let target = url.appendingPathComponent(path).standardizedFileURL
        guard target.path.hasPrefix(url.path + "/") else { throw GitError("Path is outside repository") }
        // Resolve the parent, preserving a tracked symlink itself as a valid file.
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().path
        let root = url.resolvingSymlinksInPath().path
        guard parent == root || parent.hasPrefix(root + "/") else { throw GitError("Path is outside repository") }
    }
    public func discardWorktree(paths: [String], includeConflicts: Bool = false) async throws {
        guard !paths.isEmpty else { return }
        let entries = Dictionary(try await status().map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let tracked = Set(fields(try await run(["ls-files", "-z"]).data))
        for path in paths {
            try validatePath(path)
            guard tracked.contains(path), let entry = entries[path], (!entry.isConflict || includeConflicts), !entry.isUntracked,
                  entry.isUnstaged || entry.isConflict else { throw GitError("Cannot discard this worktree path: " + path) }
        }
        // Ordinary files first: an active operation rejects conflict discard
        // below, but must not block discarding ordinary unstaged changes.
        let ordinary = Set(paths).filter { entries[$0]?.isConflict != true }.sorted()
        if !ordinary.isEmpty { _ = try await run(["restore", "--worktree", "--"] + ordinary) }
        let conflicts = Set(paths).filter { entries[$0]?.isConflict == true }.sorted()
        if !conflicts.isEmpty {
            let context = try await resetContext()
            // Unmerged entries have no stage-zero version to restore from the index.
            let headPaths = Set(fields(try await run(["ls-tree", "-r", "--name-only", "-z", context.head, "--"] + conflicts).data))
            let present = conflicts.filter { headPaths.contains($0) }, deleted = conflicts.filter { !headPaths.contains($0) }
            if !present.isEmpty { _ = try await run(["restore", "--source=" + context.head, "--staged", "--worktree", "--"] + present) }
            if !deleted.isEmpty { _ = try await run(["rm", "--force", "--"] + deleted) }
        }
    }
    public func renameBranch(oldName: String, newName: String) async throws {
        guard oldName != newName else { return }
        try await validateBranch(oldName); try await validateBranch(newName)
        _ = try await run(["branch", "-m", "--", oldName, newName])
    }
    public func deleteBranch(name: String, force: Bool = false, expectedHash: String? = nil, releasingWorktree: String? = nil) async throws {
        try await validateBranch(name)
        let hash = try await validatedCommit("refs/heads/" + name)
        if let expectedHash, hash != expectedHash { throw GitError("Branch changed since deletion was confirmed. Review it before deleting.") }
        let registrations = try await worktrees().filter { $0.branch == name }
        let active = registrations.filter { !$0.isPrunable }
        if let target = active.first, !RepositoryLocation.matches(URL(fileURLWithPath: target.path), url) {
            guard active.count == 1 else { throw GitError("Branch is used by multiple worktrees: " + name) }
            guard let releasingWorktree, releasingWorktree == target.path, expectedHash == hash else {
                throw BranchDeletionNeedsWorktreeRelease(name: name, hash: hash, path: target.path)
            }
            guard let linked = await openWorktreeIfAvailable(target),
                  try await linked.currentBranch() == name,
                  try await linked.workflowRevision("HEAD") == hash else {
                throw GitError("Worktree changed; review the branch before deleting: " + target.path)
            }
            _ = try await GitProcess.run(at: linked.url, arguments: ["switch", "--detach"])
        } else if releasingWorktree != nil {
            throw GitError("Worktree changed; review the branch before deleting: " + (releasingWorktree ?? ""))
        }
        for registration in registrations where registration.isPrunable && !registration.isLocked {
            guard (try? FileManager.default.attributesOfItem(atPath: registration.path)) == nil else {
                throw GitError("Worktree path exists; review it before deleting the branch: " + registration.path)
            }
            _ = try await run(["worktree", "remove", "--", registration.path])
        }
        if force {
            // A worktree is detached while rebasing or bisecting, but Git
            // still reserves its original branch. update-ref does not apply
            // branch -D's protection, so check those reservations explicitly.
            for worktree in try await worktrees() where !worktree.isPrunable && !worktree.isBare {
                guard let linked = await openWorktreeIfAvailable(worktree) else {
                    throw GitError("Cannot check whether the branch is in use: " + worktree.path)
                }
                let output = try await linked.workflowRead(["rev-parse", "--absolute-git-dir"])
                let directory = output.hasSuffix("\n") ? String(output.dropLast()) : output
                for marker in ["rebase-merge/head-name", "rebase-apply/head-name", "BISECT_START"] {
                    let file = URL(fileURLWithPath: directory).appendingPathComponent(marker)
                    guard FileManager.default.fileExists(atPath: file.path) else { continue }
                    let reserved = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .newlines)
                    guard reserved != name && reserved != "refs/heads/" + name else {
                        throw GitError("Cannot delete a branch used by an in-progress operation: " + name)
                    }
                }
            }
            // Compare-and-swap: a branch advanced after confirmation must
            // not be force-deleted at its new tip.
            guard try await currentBranch() != name else {
                throw GitError("Cannot delete the current branch: " + name)
            }
            let expected = expectedHash ?? hash
            let result = try await GitProcess.run(at: url, arguments: [
                "update-ref", "-d", "refs/heads/" + name, expected
            ], allowedCodes: [0, 1, 128])
            guard result.code == 0 else {
                throw GitError("Branch changed since deletion was confirmed. Review it before deleting.")
            }
            // `branch -D` also removes branch configuration; mirror that.
            _ = try? await GitProcess.run(at: url, arguments: [
                "config", "--local", "--remove-section", "branch." + name
            ], allowedCodes: [0, 1, 5, 128])
            return
        }
        do { _ = try await run(["branch", "-d", "--", name]) }
        catch let error as GitError {
            if error.message.contains("is not fully merged") { throw BranchDeletionNeedsForce(name: name, hash: hash) }
            throw error
        }
    }
    public func createBranch(name: String, startPoint: String, switchAfterCreation: Bool = false) async throws {
        try await validateBranch(name)
        let tracksRemote = startPoint.hasPrefix("refs/remotes/")
        let commit = try await validatedCommit(startPoint)
        // Creating the ref for an unborn HEAD first makes Git compare the empty
        // index to that commit even when the following checkout is refused.
        let symbolicHead = try await run(["symbolic-ref", "--quiet", "HEAD"], allowedCodes: [0, 1])
        if symbolicHead.text.trimmingCharacters(in: .newlines) == "refs/heads/" + name {
            guard switchAfterCreation else { throw GitError("Cannot create the current branch without checking it out.") }
            if tracksRemote {
                _ = try await run(["switch", "--track=direct", "-c", name, "--", startPoint])
            } else {
                _ = try await run(["switch", "-c", name, "--", commit])
            }
            return
        }
        if tracksRemote {
            _ = try await run(["branch", "--track=direct", "--", name, startPoint])
        } else {
            _ = try await run(["branch", "--", name, commit])
        }
        if switchAfterCreation {
            do { try await checkout(branch: name) }
            catch { throw GitError("Branch created: " + name + ". Could not switch; your changes are preserved.\n" + error.localizedDescription) }
        }
    }
    public func createTag(name: String, commit: String) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0") else { throw GitError("Invalid tag name") }
        _ = try await run(["check-ref-format", "refs/tags/" + name])
        let hash = try await validatedCommit(commit)
        _ = try await run(["tag", "--", name, hash])
    }
    public func checkoutCommit(hash: String) async throws {
        let commit = try await validatedCommit(hash)
        _ = try await run(["switch", "--detach", commit])
    }
    private func applyCommit(_ revision: String, command: String, mainline: Int?) async throws {
        guard try await status().isEmpty else { throw GitError("A clean worktree and index are required") }
        let hash = try await validatedCommit(revision)
        let parents = try await run(["show", "-s", "--format=%P", hash]).text.split(whereSeparator: { $0.isWhitespace })
        var arguments = [command, "--no-edit"]
        if parents.count > 1 {
            guard let mainline, (1...parents.count).contains(mainline) else { throw GitError("Select a valid mainline parent for the merge commit") }
            arguments += ["--mainline", String(mainline)]
        } else if mainline != nil {
            throw GitError("Mainline parent is only valid for merge commits")
        }
        _ = try await run(arguments + [hash])
    }
    public func cherryPick(hash: String, mainline: Int? = nil) async throws { try await applyCommit(hash, command: "cherry-pick", mainline: mainline) }
    public func revert(hash: String, mainline: Int? = nil) async throws { try await applyCommit(hash, command: "revert", mainline: mainline) }
    private func validateStash(_ ref: String) async throws {
        guard (try await stashes()).contains(where: { $0.ref == ref }) else { throw GitError("Unknown stash reference") }
    }
    public func dropStash(ref: String) async throws {
        try await validateStash(ref)
        _ = try await run(["stash", "drop", ref])
    }
    public func dropStashes(_ selected: [GitStash]) async throws {
        let current = try await stashes()
        let references = Set(selected.map(\.ref))
        guard !selected.isEmpty, references.count == selected.count,
              selected.allSatisfy({ target in current.contains { $0.ref == target.ref && $0.hash == target.hash } }) else {
            throw GitError("Stash selection changed. Refresh and select the stashes again.")
        }
        // Delete oldest selected entries first so lower stash indices stay stable.
        var deleted: [String] = []
        for target in current.reversed() where references.contains(target.ref) {
            guard try await stashes().contains(where: { $0.ref == target.ref && $0.hash == target.hash }) else {
                throw GitError("Stash selection changed. Refresh and select the stashes again."
                    + (deleted.isEmpty ? "" : " Already deleted: " + deleted.joined(separator: ", ") + "."))
            }
            do {
                _ = try await run(["stash", "drop", target.ref])
                deleted.append(target.ref)
            } catch {
                if deleted.isEmpty { throw error }
                throw GitError(error.localizedDescription
                    + " Already deleted: " + deleted.joined(separator: ", ") + ".")
            }
        }
    }
    public func stashDiff(ref: String) async throws -> String {
        try await validateStash(ref)
        return try await run(["stash", "show", "--patch", "--include-untracked", "--no-ext-diff", "--no-textconv", "--no-color", ref]).text
    }

    public func fetch(credential: NetworkCredential? = nil) async throws { _ = try await runNetwork(.fetch, credential: credential, progress: { _ in }) }
    public func pull(credential: NetworkCredential? = nil) async throws { _ = try await runNetwork(.pull, credential: credential, progress: { _ in }) }
    public func push(credential: NetworkCredential? = nil) async throws { _ = try await runNetwork(.push, credential: credential, progress: { _ in }) }
    public func stashes() async throws -> [GitStash] {
        let tokens = fields(try await run(["stash", "list", "-z", "--format=%gd%x00%gs%x00%H%x00%ct"]).data)
        return try stride(from: 0, to: max(0,tokens.count - 3), by: 4).map {
            guard let timestamp = TimeInterval(tokens[$0+3]) else { throw GitError("Invalid stash timestamp") }
            return GitStash(ref: tokens[$0], subject: tokens[$0+1], hash: tokens[$0+2], createdDate: Date(timeIntervalSince1970: timestamp))
        }
    }
    public func stash(message: String) async throws {
        // Stash uses magic pathspecs internally to clean saved untracked files.
        // No user pathspecs are passed here, so inherited literal mode is unnecessary.
        _ = try await GitProcess.run(at: url, arguments: ["stash", "push", "--include-untracked", "-m", message], literalPathspecs: false)
    }
    public func applyStash(ref: String) async throws {
        try await validateStash(ref)
        _ = try await run(["stash", "apply", ref])
    }
    public func applyStash(_ selected: GitStash) async throws {
        guard let current = try await stashes().first(where: { $0.ref == selected.ref && $0.hash == selected.hash }) else {
            throw GitError("Stash selection changed. Refresh and select the stashes again.")
        }
        try await applyStash(ref: current.ref)
    }
}

extension GitRepository {
    static func trackingCount(_ text: String, direction: String) -> Int? {
        guard !text.isEmpty, !text.contains("gone") else { return nil }
        let fields = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",")
        for field in fields {
            let words = field.split(separator: " ")
            if words.count == 2, words[0] == direction { return Int(words[1]) }
        }
        return 0
    }

    /// Signature presence is read from immutable object headers. This deliberately
    /// does not launch GPG/SSH verification or describe an unverified signature as valid.
    public func historySignatureStatuses(_ hashes: [String]) async throws -> [String: String] {
        let requested = Set(hashes)
        // One malformed or missing object must not block the whole batch.
        let pending = requested.filter {
            signatureCache[$0] == nil && [40, 64].contains($0.count) && $0.allSatisfy(\.isHexDigit)
        }.sorted()
        guard !pending.isEmpty else { return signatureCache.filter { requested.contains($0.key) } }
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-signatures-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: input) }
        try Data((pending.joined(separator: "\n") + "\n").utf8).write(to: input)
        let data = try await GitProcess.run(at: url, arguments: ["cat-file", "--batch"], inputFile: input).data
        var cursor = data.startIndex
        for hash in pending {
            guard cursor < data.endIndex, let newline = data[cursor...].firstIndex(of: 10) else { break }
            let fields = String(decoding: data[cursor..<newline], as: UTF8.self).split(separator: " ")
            if fields.count == 2, fields[1] == "missing" {
                signatureCache[hash] = "N"
                cursor = data.index(after: newline)
                continue
            }
            guard fields.count == 3, let size = Int(fields[2]),
                  size <= data.distance(from: data.index(after: newline), to: data.endIndex) else { break }
            let start = data.index(after: newline), end = data.index(start, offsetBy: size)
            if fields[1] == "commit" {
                let header = String(decoding: data[start..<end], as: UTF8.self).components(separatedBy: "\n\n").first ?? ""
                signatureCache[hash] = header.split(separator: "\n").contains { $0.hasPrefix("gpgsig ") || $0.hasPrefix("gpgsig-sha256 ") } ? "signed" : "N"
            } else {
                signatureCache[hash] = "N"
            }
            cursor = end < data.endIndex ? data.index(after: end) : end
        }
        try Task.checkCancellation()
        return signatureCache.filter { requested.contains($0.key) }
    }

    /// Bridges hidden commits to the nearest visible ancestors and carries refs
    /// from hidden tips to visible ancestors. Actual Git parent identity stays intact.
    public func projectedHistory(_ commits: [GitCommit]) async throws -> [GitCommit] {
        guard !commits.isEmpty else { return [] }
        let identity = try await historyReferenceState().identity
        let parents: [String: [String]], refs: [String: [String]]
        if let cache = historyProjectionCache, cache.identity == identity {
            parents = cache.parents; refs = cache.refs
        } else {
            let head = try await GitProcess.run(at: url, arguments: ["rev-parse", "--verify", "HEAD"], allowedCodes: [0, 128])
            let revisions = head.code == 0 ? ["HEAD"] : []
            let output = try await GitProcess.run(at: url, arguments: ["rev-list", "--parents", "--all"] + revisions + ["--"])
            var adjacency: [String: [String]] = [:]
            for line in output.text.split(separator: "\n") {
                let fields = line.split(separator: " ").map(String.init)
                if let hash = fields.first { adjacency[hash] = Array(fields.dropFirst()) }
            }
            let listing = try await GitProcess.run(at: url, arguments: ["for-each-ref", "--format=%(objectname)%00%(refname)", "refs/heads", "refs/remotes", "refs/tags"])
            var references: [String: [String]] = [:]
            for line in listing.text.split(separator: "\n") {
                let fields = line.split(separator: "\0").map(String.init)
                guard fields.count == 2 else { continue }
                // Annotated tags need peeling, while lightweight refs already name commits.
                let hash = adjacency[fields[0]] != nil ? fields[0] : (try? await workflowRevision(fields[1]))
                if let hash { references[hash, default: []].append(fields[1]) }
            }
            parents = adjacency; refs = references
            if try await historyReferenceState().identity == identity {
                historyProjectionCache = (identity, adjacency, references)
            }
        }
        let visible = Set(commits.map(\.hash))
        var memo: [String: [String]] = [:]
        // Memoize every hidden node, not just search roots, so sparse search
        // results do not retraverse shared hidden ancestry per visible row.
        func nearest(_ start: String) -> [String] {
            if let cached = memo[start] { return cached }
            var stack: [(hash: String, expanded: Bool)] = [(start, false)]
            var visiting = Set<String>()
            while let (hash, expanded) = stack.popLast() {
                if visible.contains(hash) { memo[hash] = [hash]; continue }
                if memo[hash] != nil { continue }
                if !expanded {
                    guard visiting.insert(hash).inserted else { memo[hash] = []; continue }
                    stack.append((hash, true))
                    for parent in (parents[hash] ?? []).reversed() { stack.append((parent, false)) }
                } else {
                    visiting.remove(hash)
                    var seen = Set<String>()
                    memo[hash] = (parents[hash] ?? []).flatMap { memo[$0] ?? [] }
                        .filter { seen.insert($0).inserted }
                }
            }
            return memo[start] ?? []
        }
        var projected: [String: [String]] = [:]
        let position = Dictionary(commits.enumerated().map { ($0.element.hash, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for (tip, names) in refs where !visible.contains(tip) {
            // A hidden tip's label belongs on its nearest visible ancestor in
            // list order only, not repeated on every visible ancestor.
            if let hash = nearest(tip).min(by: { (position[$0] ?? .max) < (position[$1] ?? .max) }) {
                projected[hash, default: []] += names.map { $0 + "~" }
            }
        }
        try Task.checkCancellation()
        return commits.map { commit in
            let actual = parents[commit.hash] ?? commit.parents
            var seen = Set<String>()
            let links = actual.flatMap { parent -> [String] in
                let bridged = nearest(parent)
                // Preserve an open frontier at the page boundary. A later page
                // recomputes projection and joins it to its visible ancestor.
                return bridged.isEmpty ? [parent] : bridged
            }.filter { seen.insert($0).inserted }
            return commit.historyPresentation(parents: actual, graphParents: links,
                refs: Array(Set(commit.refs.filter { !$0.hasSuffix("~") } + (projected[commit.hash] ?? []))).sorted())
        }
    }
}
