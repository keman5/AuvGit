import Foundation

extension CompareService {
    nonisolated func comparisonURL(_ path: String) throws -> URL {
        let parts = try RepositoryFilePath.components(path)
        var current = url
        for part in parts.dropLast() {
            current.appendPathComponent(part)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: current.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink { throw GitError("Paths through symbolic links cannot be compared or edited.") }
        }
        return url.appendingPathComponent(path)
    }
    nonisolated func diskContent(_ file: URL) throws -> FileRevisionContent {
        let attrs: [FileAttributeKey: Any]
        do { attrs = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && (failure.code == NSFileNoSuchFileError || failure.code == NSFileReadNoSuchFileError) { return missingContent() }
            throw error
        }
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            return FileRevisionContent(data: nil, text: nil, exists: true, isBinary: false, unavailableReason: "Symbolic links and non-regular files are read-only.")
        }
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let mode = permissions & 0o100 != 0 ? "100755" : "100644"
        let byteCount = (attrs[.size] as? NSNumber)?.intValue ?? 0
        if byteCount > FileComparisonLimits.previewBytes {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let sample = try handle.read(upToCount: 4096) ?? Data()
            let streamable = hasUTF8TextPrefix(sample)
            return FileRevisionContent(data: nil, text: nil, exists: true, isBinary: !streamable, unavailableReason: "File exceeds preview limit.", gitMode: mode, byteCount: byteCount, canStreamText: streamable)
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: FileComparisonLimits.previewBytes + 1) ?? Data()
        guard data.count <= FileComparisonLimits.previewBytes else {
            return FileRevisionContent(data: nil, text: nil, exists: true, isBinary: !hasUTF8TextPrefix(Data(data.prefix(4096))), unavailableReason: "File exceeds preview limit.", gitMode: mode, byteCount: max(byteCount, data.count), canStreamText: hasUTF8TextPrefix(Data(data.prefix(4096))))
        }
        var content = decodeComparisonContent(data, reason: permissions & 0o222 == 0 ? "The file is read-only." : nil)
        content.gitMode = mode
        return content
    }
    private nonisolated func blobContent(_ oid: String, mode: String) async throws -> FileRevisionContent {
        if mode == "160000" || mode == "040000" { return FileRevisionContent(data: nil, text: nil, exists: true, isBinary: false, unavailableReason: "Directories and submodules are read-only.", gitMode: mode, objectID: oid) }
        let size = try await GitProcess.run(at: url, arguments: ["cat-file", "-s", oid])
        let byteCount = Int(size.text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        if byteCount > FileComparisonLimits.previewBytes {
            let sample = try await blobPrefix(oid)
            let streamable = hasUTF8TextPrefix(sample)
            return FileRevisionContent(data: nil, text: nil, exists: true, isBinary: !streamable, unavailableReason: "File exceeds preview limit.", gitMode: mode, objectID: oid, byteCount: byteCount, canStreamText: streamable)
        }
        var content = decodeComparisonContent(try await GitProcess.run(at: url, arguments: ["cat-file", "blob", oid]).data, reason: mode == "120000" ? "Symbolic links are read-only." : mode == "160000" ? "Submodules are read-only." : nil)
        content.gitMode = mode; content.objectID = oid
        return content
    }
    private nonisolated func blobPrefix(_ oid: String) async throws -> Data {
        return try await GitCommandLog.$suppressRoutineReads.withValue(true) {
            try await GitProcess.run(at: url, arguments: ["cat-file", "blob", oid], timeout: 5, outputPrefixBytes: 4096).data
        }
    }
    public func fileComparison(path: String) async throws -> FileComparisonSnapshot {
        let file = try comparisonURL(path)
        let sources = try await context.workspace.comparisonSources(path: path)
        // HEAD and index commonly point at the same immutable blob. Read/decode it once.
        var objects = Set(sources.index.values)
        if let head = sources.head { objects.insert(head) }
        let content = try await withThrowingTaskGroup(of: (RepositoryFileObject, FileRevisionContent).self) { group in
            for object in objects {
                group.addTask { (object, try await self.blobContent(object.oid, mode: object.mode)) }
            }
            var result: [RepositoryFileObject: FileRevisionContent] = [:]
            for try await (object, value) in group { result[object] = value }
            return result
        }
        func revision(_ stage: RepositoryIndexStage) -> FileRevisionContent? {
            sources.index[stage].flatMap { content[$0] }
        }
        return FileComparisonSnapshot(path: path, head: sources.head.flatMap { content[$0] } ?? missingContent(),
            index: revision(.index) ?? missingContent(), worktree: try diskContent(file),
            base: revision(.base), ours: revision(.ours), theirs: revision(.theirs), status: sources.status)
    }

    /// Ordinary working-tree text needs only Git's patch; decoded/media previews retain their revisions.
    public func displayDiff(target: DiffTarget, ignoreWhitespace: Bool = false) async throws -> (text: String, preview: FileComparisonSnapshot?) {
        let path: String
        switch target {
        case let .worktree(value, _), let .staged(value), let .commit(_, value), let .between(_, _, value, _): path = value
        }
        try RepositoryFilePath.components(path)
        let file = url.appendingPathComponent(path)
        var raw: String?
        if case .worktree = target,
           !["svg", "pdf"].contains(file.pathExtension.lowercased()),
           let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
           attributes[.type] as? FileAttributeType == .typeRegular,
           let size = attributes[.size] as? NSNumber, size.intValue <= FileComparisonLimits.previewBytes {
            do {
                let patch = try await context.workspace.diff(target: target, ignoreWhitespace: ignoreWhitespace)
                if !patch.contains("Binary files ") && !patch.contains("GIT binary patch") && !patch.contains("\u{FFFD}") { return (patch, nil) }
                raw = patch
            } catch let error as GitError where error.message == "Git output exceeds the 32 MB display limit." {
                return ("", try await comparisonPreview(target: target))
            }
        }
        let snapshot = try await comparisonPreview(target: target)
        if snapshot.requiresStaticPreview { return ("", snapshot) }
        if case let .between(_, _, path, originalPath) = target, !snapshot.head.isBinary, !snapshot.worktree.isBinary,
           !snapshot.head.exists || snapshot.head.text != nil, !snapshot.worktree.exists || snapshot.worktree.text != nil {
            let patch = try await LargeTextComparison.patch(source: snapshot.head.text ?? "", target: snapshot.worktree.text ?? "", ignoreWhitespace: ignoreWhitespace)
            let content = snapshot.includingModeChange(in: patch)
            if let originalPath, originalPath != path {
                return ("rename from \(String(reflecting: originalPath))\nrename to \(String(reflecting: path))\n" + content, nil)
            }
            return (content, nil)
        }
        let patch: String
        if let raw { patch = raw }
        else {
            do { patch = try await context.workspace.diff(target: target, ignoreWhitespace: ignoreWhitespace) }
            catch let error as GitError where error.message == "Git output exceeds the 32 MB display limit." { return ("", snapshot) }
        }
        return (try await snapshot.displayPatch(fallingBackFrom: patch, ignoreWhitespace: ignoreWhitespace), nil)
    }

    public func comparisonPreview(target: DiffTarget) async throws -> FileComparisonSnapshot {
        switch target {
        case let .worktree(path, _):
            let file = try comparisonURL(path)
            let original = try await indexComparisonContent(path: path)
            return FileComparisonSnapshot(path: path, head: original, index: original, worktree: try diskContent(file), base: nil, ours: nil, theirs: nil, previewTarget: target)
        case let .staged(path):
            _ = try comparisonURL(path)
            let sources = try await context.workspace.comparisonSources(path: path)
            async let head = comparisonContent(sources.head)
            async let index = comparisonContent(sources.index[.index])
            let (left, right) = try await (head, index)
            return FileComparisonSnapshot(path: path, head: left, index: left, worktree: right, base: nil, ours: nil, theirs: nil, previewTarget: target)
        case let .between(from, to, path, originalPath):
            try RepositoryFilePath.components(path)
            if let originalPath { try RepositoryFilePath.components(originalPath) }
            let left = try await historyComparisonContent(endpoint: from, path: originalPath ?? path)
            let right = try await historyComparisonContent(endpoint: to, path: path)
            return FileComparisonSnapshot(path: path, head: left, index: left, worktree: right, base: nil, ours: nil, theirs: nil, previewTarget: target)
        case let .commit(hash, path):
            // Git object reads do not traverse the current filesystem path.
            try RepositoryFilePath.components(path)
            let revision = try await workflowRevision(hash)
            let parent = try await GitProcess.run(at: url, arguments: ["rev-parse", "--verify", revision + "^"], allowedCodes: [0, 128])
            let original = try await context.history.commitFiles(hash: revision).first(where: { $0.path == path })?.originalPath ?? path
            let left = parent.code == 0 ? try await treeComparisonContent(revision: parent.text.trimmingCharacters(in: .whitespacesAndNewlines), path: original) : missingContent()
            let right = try await treeComparisonContent(revision: revision, path: path)
            return FileComparisonSnapshot(path: path, head: left, index: left, worktree: right, base: nil, ours: nil, theirs: nil, previewTarget: target)
        }
    }
    public func historyComparisonContent(endpoint: HistoryEndpoint, path: String) async throws -> FileRevisionContent {
        try RepositoryFilePath.components(path)
        switch endpoint {
        case let .commit(hash): return try await treeComparisonContent(revision: try await workflowRevision(hash), path: path)
        case .index: return try await indexComparisonContent(path: path)
        case .workingTree: return try diskContent(comparisonURL(path))
        }
    }
    private func indexComparisonContent(path: String) async throws -> FileRevisionContent {
        try await comparisonContent(context.workspace.indexFileObjects(path: path)[.index])
    }
    private func treeComparisonContent(revision: String, path: String) async throws -> FileRevisionContent {
        try await comparisonContent(context.workspace.treeFileObject(commit: revision, path: path))
    }
    private func comparisonContent(_ object: RepositoryFileObject?) async throws -> FileRevisionContent {
        guard let object else { return missingContent() }
        return try await blobContent(object.oid, mode: object.mode)
    }
    private func checkedWorktree(_ path: String, expected: FileRevisionContent, encoding: ComparisonEncoding? = nil, allowMissing: Bool = false) throws -> (URL, FileRevisionContent) {
        let file = try comparisonURL(path), current = try diskContent(file)
        let explicitlyDecoded = encoding.flatMap { selected in current.data.flatMap { ComparisonTextDecoder.decode($0, as: selected) } }
        guard (allowMissing && !current.exists && !expected.exists) || (current.isEditable && expected.isEditable) || (encoding != nil && explicitlyDecoded != nil && current.data != nil && !current.isBinary && current.gitMode?.hasPrefix("100") == true && current.unavailableReason != "The file is read-only." && current.data!.count <= comparisonLimit) else { throw GitError(current.unavailableReason ?? "Only existing regular UTF-8 files can be edited.") }
        guard current.matchesStoredRevision(expected) else { throw GitError("The file changed outside this comparison. Reload before saving or resolving.") }
        return (file, current)
    }
    public func saveWorktree(path: String, text: String, expected: FileRevisionContent, format: ComparisonTextFormat? = nil, newFileMode: String? = nil) async throws -> FileRevisionContent {
        let (file, current) = try checkedWorktree(path, expected: expected, encoding: format?.encoding, allowMissing: true)
        let saved = try writeWorktreeText(text, to: file, exists: current.exists,
            format: format ?? ComparisonTextDecoder.format(of: current.data ?? Data()), newFileMode: newFileMode)
        return format.map { saved.reinterpreting(as: $0.encoding) } ?? saved
    }

    nonisolated func writeWorktreeText(_ text: String, to file: URL, exists: Bool,
                                   format: ComparisonTextFormat, newFileMode: String? = nil) throws -> FileRevisionContent {
        let data = try ComparisonTextDecoder.encode(text, format: format)
        guard data.count <= comparisonLimit else { throw GitError("Files larger than 2 MB cannot be saved by the text editor.") }
        if exists {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            try data.write(to: file, options: .atomic)
            if let mode = attrs[.posixPermissions] { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path) }
        } else {
            if let newFileMode, !["100644", "100755"].contains(newFileMode) { throw GitError("Only existing regular UTF-8 files can be edited.") }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .withoutOverwriting)
            if newFileMode == "100755" {
                let permissions = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
                try FileManager.default.setAttributes([.posixPermissions: permissions | 0o100], ofItemAtPath: file.path)
            }
        }
        return try diskContent(file)
    }

    public func markResolved(path: String, expected: FileRevisionContent, encoding: ComparisonEncoding? = nil) async throws {
        let (_, raw) = try checkedWorktree(path, expected: expected, encoding: encoding)
        let current = encoding.map { raw.reinterpreting(as: $0) } ?? raw
        let markers = current.text.map { ConflictDraft.hasConflictMarkers(in: $0) } ?? false
        guard !markers else { throw GitError("Remove the conflict markers before marking this file resolved.") }
        _ = try await GitProcess.run(at: url, arguments: ["add", "--", path])
    }
}
