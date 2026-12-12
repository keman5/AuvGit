import Foundation

public struct FileRevisionContent: Sendable {
    public let data: Data?
    public let text: String?
    public let exists: Bool
    public let isBinary: Bool
    public let unavailableReason: String?
    public var gitMode: String? = nil
    public var objectID: String? = nil
    public var byteCount: Int? = nil
    public var canStreamText: Bool = false
    public var characterCount: Int? { text?.count }
    public var exceedsPreviewLimit: Bool { exists && data == nil && (byteCount ?? 0) > FileComparisonLimits.previewBytes }
    public var isEditable: Bool { exists && text != nil && unavailableReason == nil }

    public func modeChange(to target: Self) -> GitFileModeChange? {
        GitFileModeChange(oldMode: gitMode, newMode: target.gitMode)
    }

    /// Compares the saved revision, independent of display encoding and preview metadata.
    public func matchesStoredRevision(_ expected: FileRevisionContent?) -> Bool {
        guard let expected else { return false }
        return exists == expected.exists && data == expected.data
            && gitMode == expected.gitMode && objectID == expected.objectID
    }
}

/// The worktree changed, but Git did not finish staging the resolution.
public struct ComparisonResolutionStagingError: LocalizedError {
    public let worktree: FileRevisionContent
    public let cause: Error
    public var errorDescription: String? { cause.localizedDescription }
}

public struct FileComparisonSnapshot: Sendable {
    public let path: String
    public let head, index, worktree: FileRevisionContent
    public let base, ours, theirs: FileRevisionContent?
    public var status: GitFile? = nil
    public var previewTarget: DiffTarget? = nil
    /// Keeps the verified source versions while recording the result of a completed write.
    public func replacing(index: FileRevisionContent? = nil, worktree: FileRevisionContent? = nil) -> Self {
        Self(path: path, head: head, index: index ?? self.index, worktree: worktree ?? self.worktree,
             base: base, ours: ours, theirs: theirs, status: status, previewTarget: previewTarget)
    }

    public var isConflict: Bool { status?.isConflict == true || base != nil || ours != nil || theirs != nil }
    public func hasSameSourceRevisions(as expected: FileComparisonSnapshot) -> Bool {
        head.matchesStoredRevision(expected.head) && index.matchesStoredRevision(expected.index)
            && hasSameConflictStages(as: expected)
    }

    public func hasSameConflictStages(as expected: FileComparisonSnapshot) -> Bool {
        func matches(_ revision: FileRevisionContent?, _ expected: FileRevisionContent?) -> Bool {
            revision?.matchesStoredRevision(expected) ?? (expected == nil)
        }
        return matches(base, expected.base) && matches(ours, expected.ours) && matches(theirs, expected.theirs)
    }

    /// When the result is missing, use the first editable conflict stage for its format and mode.
    public func mergeResultTextSource(
        workingCopy: FileRevisionContent? = nil, encoding: ComparisonEncoding? = nil
    ) -> FileRevisionContent? {
        let workingCopy = workingCopy ?? worktree
        if workingCopy.exists { return workingCopy.isEditable ? workingCopy : nil }
        for stage in [ours, theirs, base].compactMap({ $0 }) {
            let source = encoding.map { stage.reinterpreting(as: $0) } ?? stage
            if source.isEditable { return source }
        }
        return nil
    }

    public var requiresStaticPreview: Bool { ["svg", "pdf"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()) || [head, index, worktree, base, ours, theirs].compactMap { $0 }.contains { $0.isBinary || $0.exceedsPreviewLimit || ($0.data != nil && $0.text == nil) } }
}

public extension FileComparisonSnapshot {
    /// Maps a full editor snapshot to the index → worktree display patch.
    func worktreeDisplayPatch(fallingBackFrom patch: String, ignoreWhitespace: Bool = false) async throws -> String {
        guard !isConflict else { return patch }
        let preview = FileComparisonSnapshot(path: path, head: index, index: index, worktree: worktree,
                                             base: nil, ours: nil, theirs: nil,
                                             previewTarget: .worktree(path: path, untracked: !index.exists))
        return try await preview.displayPatch(fallingBackFrom: patch, ignoreWhitespace: ignoreWhitespace)
    }
    /// Display-only UTF-8 patch for decoded text that Git classified as binary (e.g. UTF-16).
    /// Never used for staging: original byte snapshots and fresh apply checks remain intact.
    func displayPatch(fallingBackFrom patch: String, ignoreWhitespace: Bool = false) async throws -> String {
        guard !requiresStaticPreview, previewTarget != nil,
              !head.isBinary, !worktree.isBinary,
              !head.exists || head.text != nil, !worktree.exists || worktree.text != nil,
              (patch.contains("Binary files ") || patch.contains("GIT binary patch")),
              DiffParser.parse(patch).isBinary else { return patch }
        let display = try await LargeTextComparison.patch(source: head.text ?? "", target: worktree.text ?? "", ignoreWhitespace: ignoreWhitespace)
        return DiffParser.parse(patch).modeChanges.isEmpty ? display : includingModeChange(in: display)
    }

    fileprivate func includingModeChange(in patch: String) -> String {
        guard let change = head.modeChange(to: worktree) else { return patch }
        return "old mode \(change.oldMode)\nnew mode \(change.newMode)\n" + patch
    }
}

public enum FileComparisonLimits { public static let previewBytes = 32 * 1024 * 1024 }
private func hasUTF8TextPrefix(_ data: Data) -> Bool {
    guard !data.contains(0) else { return false }
    for trim in 0...min(3, data.count) {
        if ComparisonTextDecoder.decode(Data(data.dropLast(trim))).text != nil { return true }
    }
    return data.isEmpty
}

private let comparisonLimit = 2 * 1024 * 1024
private func missingContent() -> FileRevisionContent {
    FileRevisionContent(data: nil, text: nil, exists: false, isBinary: false, unavailableReason: nil)
}
func decodeComparisonContent(_ data: Data, reason: String? = nil) -> FileRevisionContent {
    let decoded = ComparisonTextDecoder.decode(data)
    let binary = decoded.isBinary
    let text = decoded.text
    var hasCRLF = false, hasLF = false, hasCR = false, previousCR = false
    if let text {
        for byte in text.utf8 {
            if previousCR { if byte == 10 { hasCRLF = true } else { hasCR = true } }
            if byte == 10 && !previousCR { hasLF = true }
            previousCR = byte == 13
        }
        if previousCR { hasCR = true }
    }
    let mixedEndings = [hasCRLF, hasLF, hasCR].filter { $0 }.count > 1
    let normalized = (hasCRLF || hasCR) ? text?.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : text
    return FileRevisionContent(data: data, text: normalized, exists: true, isBinary: binary,
        unavailableReason: reason ?? (mixedEndings ? "Files with mixed line endings are read-only." : data.count > comparisonLimit ? "Files larger than 2 MB are read-only." : decoded.readOnlyReason), byteCount: data.count)
}

extension GitRepository {
    private func comparisonURL(_ path: String) throws -> URL {
        let parts = try RepositoryFilePath.components(path)
        var current = url
        for part in parts.dropLast() {
            current.appendPathComponent(part)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: current.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink { throw GitError("Paths through symbolic links cannot be compared or edited.") }
        }
        return url.appendingPathComponent(path)
    }
    private func diskContent(_ file: URL) throws -> FileRevisionContent {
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
        let sources = try await comparisonSources(path: path)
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
                let patch = try await diff(target: target, ignoreWhitespace: ignoreWhitespace)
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
            do { patch = try await diff(target: target, ignoreWhitespace: ignoreWhitespace) }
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
            let sources = try await comparisonSources(path: path)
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
            let original = try await commitFiles(hash: revision).first(where: { $0.path == path })?.originalPath ?? path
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
        try await comparisonContent(indexFileObjects(path: path)[.index])
    }
    private func treeComparisonContent(revision: String, path: String) async throws -> FileRevisionContent {
        try await comparisonContent(treeFileObject(commit: revision, path: path))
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

    private func writeWorktreeText(_ text: String, to file: URL, exists: Bool,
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

extension GitRepository {
    public func resolveConflict(path: String, side: ConflictDraft.Side) async throws {
        try await resolveConflict(path: path, side: side, snapshot: try await fileComparison(path: path))
    }

    /// Batch resolution preflights every file (still conflicted, chosen side
    /// restorable, both-sides text available) before mutating any of them,
    /// then reports completed/failed files instead of stopping silently
    /// halfway through the batch.
    public func resolveConflicts(paths: [String], side: ConflictDraft.Side) async throws {
        var snapshots: [(String, FileComparisonSnapshot)] = []
        for path in Set(paths).sorted() {
            let snapshot = try await fileComparison(path: path)
            guard snapshot.isConflict else {
                throw GitError("The file or conflict changed. Reload before continuing: " + path)
            }
            switch side {
            case .ours, .theirs:
                let source = side == .ours ? snapshot.ours : snapshot.theirs
                if let source, source.exists {
                    guard source.data != nil, source.gitMode?.hasPrefix("100") == true else {
                        throw GitError("Only a regular file revision can be restored: " + path)
                    }
                }
            case .oursThenTheirs, .theirsThenOurs:
                if snapshot.ours?.exists == true, snapshot.theirs?.exists == true {
                    guard snapshot.ours?.text != nil, snapshot.theirs?.text != nil else {
                        throw GitError("Binary files are read-only: " + path)
                    }
                }
            case .base:
                guard snapshot.base != nil else { throw GitError("No file loaded: " + path) }
            }
            snapshots.append((path, snapshot))
        }
        var completed: [String] = []
        var failures: [(String, Error)] = []
        for (path, snapshot) in snapshots {
            do { try await resolveConflict(path: path, side: side, snapshot: snapshot); completed.append(path) }
            catch { failures.append((path, error)) }
        }
        guard failures.isEmpty else {
            let failed = failures.map { "\($0.0) (\($0.1.localizedDescription))" }.joined(separator: ", ")
            throw GitError("Conflict resolution partially completed. Completed \(completed.count): \(completed.joined(separator: ", ")). Failed \(failures.count): \(failed)")
        }
    }

    private func resolveConflict(path: String, side: ConflictDraft.Side, snapshot: FileComparisonSnapshot) async throws {
        guard snapshot.isConflict else { throw GitError("The file or conflict changed. Reload before continuing.") }
        switch side {
        case .ours, .theirs:
            let source = side == .ours ? snapshot.ours : snapshot.theirs
            if let source, source.exists { try await restoreComparedVersion(path: path, source: source, expected: snapshot, resolve: true) }
            else { try await deleteComparedFile(path: path, expected: snapshot, resolve: true) }
        case .oursThenTheirs, .theirsThenOurs:
            if snapshot.ours?.exists != true || snapshot.theirs?.exists != true {
                let source = snapshot.ours?.exists == true ? snapshot.ours : snapshot.theirs
                if let source, source.exists { try await restoreComparedVersion(path: path, source: source, expected: snapshot, resolve: true) }
                else { try await deleteComparedFile(path: path, expected: snapshot, resolve: true) }
                return
            }
            guard let ours = snapshot.ours, let theirs = snapshot.theirs else { throw GitError("No file loaded") }
            guard let oursText = ours.text, let theirsText = theirs.text else { throw GitError("Binary files are read-only.") }
            var text = snapshot.worktree.text ?? ""
            if ConflictDraft.blocks(in: text).isEmpty {
                text = try await MergePreview.create(base: snapshot.base?.text ?? "", ours: oursText, theirs: theirsText).text
            }
            for index in ConflictDraft.blocks(in: text).indices.reversed() {
                guard let result = ConflictDraft.accepting(side, block: index, in: text) else { throw GitError("Remove the conflict markers before marking this file resolved.") }
                text = result
            }
            guard !ConflictDraft.hasConflictMarkers(in: text) else { throw GitError("Remove the conflict markers before marking this file resolved.") }
            let current = try await fileComparison(path: path)
            guard current.worktree.matchesStoredRevision(snapshot.worktree), current.hasSameConflictStages(as: snapshot) else {
                throw GitError("The file or conflict changed. Reload before continuing.")
            }
            let source = snapshot.mergeResultTextSource()
            let format = ComparisonTextDecoder.format(of: source?.data ?? snapshot.worktree.data ?? ours.data ?? Data())
            let saved = try await saveWorktree(path: path, text: text, expected: snapshot.worktree,
                format: format, newFileMode: source?.gitMode)
            try await markResolved(path: path, expected: saved)
        case .base:
            guard let source = snapshot.base else { throw GitError("No file loaded") }
            try await restoreComparedVersion(path: path, source: source, expected: snapshot, resolve: true)
        }
    }

    public func recreateConflict(path: String) async throws {
        let file = try comparisonURL(path)
        let expected = try diskContent(file)
        guard !expected.exists || expected.data != nil else { throw GitError("The file is read-only.") }
        guard try await recreatableConflictPaths().contains(path), !(try await status()).contains(where: { $0.path == path && $0.isConflict }) else {
            throw GitError("No saved conflict is available for this file.")
        }
        guard try diskContent(file).matchesStoredRevision(expected) else { throw GitError("The file changed outside this comparison. Reload before saving or resolving.") }
        _ = try await GitProcess.run(at: url, arguments: ["update-index", "--unresolve", "--", path])
        let restored = try await fileComparison(path: path)
        guard restored.isConflict else { throw GitError("No saved conflict is available for this file.") }
        if restored.ours?.exists == true, restored.theirs?.exists == true {
            _ = try await GitProcess.run(at: url, arguments: ["checkout", "-m", "--", path])
        } else if let source = restored.ours ?? restored.theirs {
            try await restoreComparedVersion(path: path, source: source, expected: restored, resolve: false)
        }
    }

    public func convertWorktree(path: String, text: String, format: ComparisonTextFormat, expected: FileRevisionContent) async throws -> FileRevisionContent {
        let file = try comparisonURL(path), current = try diskContent(file)
        guard current.exists, !current.isBinary, current.matchesStoredRevision(expected),
              current.data != nil, current.unavailableReason != "The file is read-only." else {
            throw GitError("The file changed or cannot be converted. Reload before continuing.")
        }
        return try writeWorktreeText(text, to: file, exists: true, format: format).reinterpreting(as: format.encoding)
    }
    /// Restores a missing regular file or chooses a conflict revision, after validating every snapshot stage.
    @discardableResult
    public func restoreComparedVersion(path: String, source: FileRevisionContent, expected: FileComparisonSnapshot, resolve: Bool) async throws -> FileRevisionContent {
        let current = try await fileComparison(path: path)
        guard current.worktree.matchesStoredRevision(expected.worktree), current.hasSameSourceRevisions(as: expected) else {
            throw GitError("The file or conflict changed. Reload before continuing.")
        }
        let file = try comparisonURL(path)
        guard !current.worktree.exists || current.worktree.data != nil, source.exists, let data = source.data, source.gitMode?.hasPrefix("100") == true else { throw GitError("Only a regular file revision can be restored.") }
        if resolve, let text = source.text, ConflictDraft.hasConflictMarkers(in: text) { throw GitError("Remove the conflict markers before marking this file resolved.") }
        // Keep the existing file's permissions/xattrs (only the executable
        // bits follow the restored revision) instead of resetting to
        // 644/755 through the atomic replace.
        let existing = try? FileManager.default.attributesOfItem(atPath: file.path)
        let extended = existing == nil ? [] : FileAttributePreservation.extendedAttributes(of: file)
        let executable = source.gitMode == "100755"
        var mode = executable ? 0o755 : 0o644
        if let permissions = (existing?[.posixPermissions] as? NSNumber)?.intValue {
            mode = executable ? permissions | 0o111 : permissions & ~0o111
        }
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        FileAttributePreservation.restoreExtendedAttributes(extended, to: file)
        var restored = decodeComparisonContent(data)
        restored.gitMode = executable ? "100755" : "100644"
        return try await finishComparedWorktreeWrite(restored, path: path, resolve: resolve)
    }
    @discardableResult
    public func deleteComparedFile(path: String, expected: FileComparisonSnapshot, resolve: Bool) async throws -> FileRevisionContent {
        let current = try await fileComparison(path: path)
        guard current.worktree.matchesStoredRevision(expected.worktree), current.hasSameSourceRevisions(as: expected) else {
            throw GitError("The file or conflict changed. Reload before continuing.")
        }
        let file = try comparisonURL(path)
        guard !current.worktree.exists || current.worktree.data != nil else { throw GitError("Only regular files can be removed by this comparison.") }
        if current.worktree.exists { try FileManager.default.removeItem(at: file) }
        return try await finishComparedWorktreeWrite(missingContent(), path: path, resolve: resolve)
    }

    private func finishComparedWorktreeWrite(_ written: FileRevisionContent, path: String, resolve: Bool) async throws -> FileRevisionContent {
        if resolve {
            do { _ = try await GitProcess.run(at: url, arguments: ["add", "--", path]) }
            catch { throw ComparisonResolutionStagingError(worktree: written, cause: error) }
        }
        return written
    }
}

extension FileRevisionContent {
    public func reinterpreting(as encoding: ComparisonEncoding) -> FileRevisionContent {
        guard let data, !isBinary, let text = ComparisonTextDecoder.decode(data, as: encoding) else { return self }
        let reason = ["Unknown text encoding is read-only.", "Invalid UTF-16 text is read-only."].contains(unavailableReason ?? "") ? nil : unavailableReason
        return FileRevisionContent(data: data, text: text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"), exists: exists, isBinary: false, unavailableReason: reason, gitMode: gitMode, objectID: objectID)
    }
}
