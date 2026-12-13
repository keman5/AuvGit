import Foundation

extension HistoryService {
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

    func upstreamCommit() async throws -> String? {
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
        if let cached = publicationLookup(identity: identity) {
            return cached.intersection(commits.map(\.hash))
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
        notePublicationTraversal()
        // Do not poison the cache if refs moved while the live walks ran.
        if try await historyReferenceState().identity == identity {
            publicationStore(identity: identity, hashes: hashes)
        }
        return hashes.intersection(commits.map(\.hash))
    }

    /// Include local commits even when their branches or tips are hidden by a log filter.
    public func remoteOnlyCommitHashes(references: HistoryReferenceState) async throws -> Set<String>? {
        guard references.refs.contains(" refs/remotes/") else { return nil }
        let identity = references.identity
        if let cached = remoteOnlyLookup(identity: identity) { return cached }
        let head = references.head.map { [$0] } ?? []
        // Commits retained by a local tag or the stash are not remote-only.
        let stash = references.refs.contains(" refs/stash\n") || references.refs.hasSuffix(" refs/stash") ? ["^refs/stash"] : []
        let output = try await run(["rev-list", "--remotes"] + stash + ["--not", "--branches", "--tags"] + head + ["--"])
        try Task.checkCancellation()
        let hashes = Set(output.text.split(separator: "\n").map(String.init))
        if try await historyReferenceState().identity == identity {
            remoteOnlyStore(identity: identity, hashes: hashes)
        }
        return hashes
    }

    /// Signature presence is read from immutable object headers. This deliberately
    /// does not launch GPG/SSH verification or describe an unverified signature as valid.
    public func historySignatureStatuses(_ hashes: [String]) async throws -> [String: String] {
        let requested = Set(hashes)
        // One malformed or missing object must not block the whole batch.
        let pending = signaturePending(requested: requested)
        guard !pending.isEmpty else { return signatureRead(requested: requested) }
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-signatures-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: input) }
        try Data((pending.joined(separator: "\n") + "\n").utf8).write(to: input)
        let data = try await GitProcess.run(at: url, arguments: ["cat-file", "--batch"], inputFile: input).data
        var parsed: [String: String] = [:]
        var cursor = data.startIndex
        for hash in pending {
            guard cursor < data.endIndex, let newline = data[cursor...].firstIndex(of: 10) else { break }
            let fields = String(decoding: data[cursor..<newline], as: UTF8.self).split(separator: " ")
            if fields.count == 2, fields[1] == "missing" {
                parsed[hash] = "N"
                cursor = data.index(after: newline)
                continue
            }
            guard fields.count == 3, let size = Int(fields[2]),
                  size <= data.distance(from: data.index(after: newline), to: data.endIndex) else { break }
            let start = data.index(after: newline), end = data.index(start, offsetBy: size)
            if fields[1] == "commit" {
                let header = String(decoding: data[start..<end], as: UTF8.self).components(separatedBy: "\n\n").first ?? ""
                parsed[hash] = header.split(separator: "\n").contains { $0.hasPrefix("gpgsig ") || $0.hasPrefix("gpgsig-sha256 ") } ? "signed" : "N"
            } else {
                parsed[hash] = "N"
            }
            cursor = end < data.endIndex ? data.index(after: end) : end
        }
        try Task.checkCancellation()
        return signatureStoreAndRead(parsed, requested: requested)
    }

    /// Bridges hidden commits to the nearest visible ancestors and carries refs
    /// from hidden tips to visible ancestors. Actual Git parent identity stays intact.
    public func projectedHistory(_ commits: [GitCommit]) async throws -> [GitCommit] {
        guard !commits.isEmpty else { return [] }
        let identity = try await historyReferenceState().identity
        let parents: [String: [String]], refs: [String: [String]]
        if let cache = projectionLookup(identity: identity) {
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
                projectionStore(identity: identity, parents: adjacency, refs: references)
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
