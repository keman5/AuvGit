import Foundation

extension HistoryService {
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
        // Encode fields to keep paths and revision names unambiguous. Filters and
        // pagination do not change rename traversal, so share the complete result.
        // The identity is part of the key so a reentrant call that finishes
        // late can never serve its rows under another call's ref state.
        let key = String(decoding: try JSONEncoder().encode([identity, path, ref ?? "", String(firstParent), String(includeRecyclable), String(incomingOnly)]
            + (refs.map { ["refs"] + $0.sorted() } ?? ["default"]) + ["stashes"] + stashHashes.sorted()), as: UTF8.self)
        let rows: [GitCommit]
        // Identity swap, invalidation and lookup are one actor turn inside
        // the cache owner; see HistoryService for the atomicity design.
        if let cached = fileHistoryLookup(identity: identity, key: key) {
            rows = cached
        } else {
            rows = try await readLog(limit: limit, skip: 0, search: "", path: path, ref: ref, author: "",
                firstParent: firstParent, refs: refs, stashHashes: stashHashes, recyclable: recyclable, incomingOnly: incomingOnly)
            try Task.checkCancellation()
            noteFileHistoryTraversal()
            // Revalidate against live refs, then store in the same turn
            // that observed the result: moved refs drop the entry instead
            // of poisoning the cache under a stale identity.
            if try await historyReferenceState().identity == baseIdentity {
                fileHistoryStore(identity: identity, key: key, rows: rows)
            }
        }
        let matching = rows.lazy.filter { (search.isEmpty || $0.body.range(of: search, options: .caseInsensitive) != nil)
            && (author.isEmpty || $0.author.range(of: author, options: .caseInsensitive) != nil
                || $0.authorEmail.range(of: author, options: .caseInsensitive) != nil) }
        return try await projectedHistory(Array(matching.dropFirst(max(0, skip)).prefix(max(0, limit))))
    }
    func readLog(limit: Int, skip: Int, search: String, path: String?, ref: String?, author: String,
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
            var stashes: [String] = []
            var seenStashes = Set<String>()
            for hash in stashHashes where seenStashes.insert(hash).inserted {
                let resolved = try await validatedCommit(hash)
                selected.insert(resolved)
                if stashSet.insert(resolved).inserted { stashes.append(resolved) }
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
            let cacheKey = ([identity, String(firstParent)] + revisions + ["selected"] + selected.sorted() + ["stashes"] + stashes)
                .joined(separator: "\0")
            let ordered: [String]
            if let cached = unionLookup(key: cacheKey) {
                ordered = cached
            } else {
                // Stream both traversals to disk so large histories are not
                // bounded by the 32 MB in-memory output limit.
                func streamedLines(_ arguments: [String], input: URL? = nil) async throws -> [String] {
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-revlist-" + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: file) }
                    _ = try await GitProcess.run(at: url, arguments: arguments, outputFile: file, inputFile: input)
                    let data = try Data(contentsOf: file)
                    return data.split(separator: 10).map { String(decoding: $0, as: UTF8.self) }
                }
                if !revisions.isEmpty {
                    let traversal = ["rev-list"] + (firstParent ? ["--first-parent"] : []) + revisions + ["--"]
                    selected.formUnion(try await streamedLines(traversal))
                }
                if selected.isEmpty { return [] }
                let input = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-history-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: input) }
                try Data((selected.sorted().joined(separator: "\n") + "\n").utf8).write(to: input, options: .atomic)
                // Date sorting can put a parent before its child when clocks
                // differ. Order the union before pagination, then retain only
                // requested hashes so stash index/untracked parents do not
                // leak into the graph.
                if stashes.isEmpty {
                    ordered = try await streamedLines(["rev-list", "--topo-order", "--stdin", "--"], input: input)
                        .filter { selected.contains($0) }
                } else {
                    let lines = try await streamedLines(["rev-list", "--topo-order", "--parents", "--stdin", "--"], input: input)
                    ordered = Self.orderStashesNearTheirBases(lines, selected: selected, stashes: stashes)
                }
                noteUnionTraversal()
                if ordered.count <= 1_000_000, try await historyReferenceState().identity == identity {
                    unionStore(key: cacheKey, ordered: ordered)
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

    private static func orderStashesNearTheirBases(_ lines: [String], selected: Set<String>, stashes: [String]) -> [String] {
        let stashHashes = Set(stashes.map { $0[...] })
        var bases: [String: String] = [:]
        var stashesWithChildren = Set<Substring>()
        var ordered: [String] = []
        for line in lines {
            let fields = line.split(separator: " ")
            guard let hash = fields.first else { continue }
            let parents = fields.dropFirst()
            stashesWithChildren.formUnion(parents.filter(stashHashes.contains))
            let commit = String(hash)
            if selected.contains(commit) { ordered.append(commit) }
            if stashHashes.contains(hash), let firstParent = parents.first,
               selected.contains(String(firstParent)),
               !parents.dropFirst().contains(where: { selected.contains(String($0)) }) {
                bases[commit] = String(firstParent)
            }
        }

        var stashesByBase: [String: [String]] = [:]
        var relocated = Set<String>()
        for stash in stashes {
            // A stash that also has descendants in the walk must keep its
            // original position relative to those descendants.
            guard let base = bases[stash], !stashesWithChildren.contains(stash[...]) else { continue }
            stashesByBase[base, default: []].append(stash)
            relocated.insert(stash)
        }
        guard !relocated.isEmpty else { return ordered }
        var result: [String] = []
        result.reserveCapacity(ordered.count)
        for hash in ordered where !relocated.contains(hash) {
            if let stashes = stashesByBase[hash] { result.append(contentsOf: stashes) }
            result.append(hash)
        }
        return result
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
}
