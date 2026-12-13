import Foundation

extension WorkspaceService {
    public func resolveConflict(path: String, side: ConflictDraft.Side) async throws {
        try await resolveConflict(path: path, side: side, snapshot: try await context.compare.fileComparison(path: path))
    }

    /// Batch resolution preflights every file (still conflicted, chosen side
    /// restorable, both-sides text available) before mutating any of them,
    /// then reports completed/failed files instead of stopping silently
    /// halfway through the batch.
    public func resolveConflicts(paths: [String], side: ConflictDraft.Side) async throws {
        var snapshots: [(String, FileComparisonSnapshot)] = []
        for path in Set(paths).sorted() {
            let snapshot = try await context.compare.fileComparison(path: path)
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
            let current = try await context.compare.fileComparison(path: path)
            guard current.worktree.matchesStoredRevision(snapshot.worktree), current.hasSameConflictStages(as: snapshot) else {
                throw GitError("The file or conflict changed. Reload before continuing.")
            }
            let source = snapshot.mergeResultTextSource()
            let format = ComparisonTextDecoder.format(of: source?.data ?? snapshot.worktree.data ?? ours.data ?? Data())
            let saved = try await context.compare.saveWorktree(path: path, text: text, expected: snapshot.worktree,
                format: format, newFileMode: source?.gitMode)
            try await context.compare.markResolved(path: path, expected: saved)
        case .base:
            guard let source = snapshot.base else { throw GitError("No file loaded") }
            try await restoreComparedVersion(path: path, source: source, expected: snapshot, resolve: true)
        }
    }

    public func recreateConflict(path: String) async throws {
        let file = try context.compare.comparisonURL(path)
        let expected = try context.compare.diskContent(file)
        guard !expected.exists || expected.data != nil else { throw GitError("The file is read-only.") }
        guard try await recreatableConflictPaths().contains(path), !(try await status()).contains(where: { $0.path == path && $0.isConflict }) else {
            throw GitError("No saved conflict is available for this file.")
        }
        guard try context.compare.diskContent(file).matchesStoredRevision(expected) else { throw GitError("The file changed outside this comparison. Reload before saving or resolving.") }
        _ = try await GitProcess.run(at: url, arguments: ["update-index", "--unresolve", "--", path])
        let restored = try await context.compare.fileComparison(path: path)
        guard restored.isConflict else { throw GitError("No saved conflict is available for this file.") }
        if restored.ours?.exists == true, restored.theirs?.exists == true {
            _ = try await GitProcess.run(at: url, arguments: ["checkout", "-m", "--", path])
        } else if let source = restored.ours ?? restored.theirs {
            try await restoreComparedVersion(path: path, source: source, expected: restored, resolve: false)
        }
    }

    public func convertWorktree(path: String, text: String, format: ComparisonTextFormat, expected: FileRevisionContent) async throws -> FileRevisionContent {
        let file = try context.compare.comparisonURL(path), current = try context.compare.diskContent(file)
        guard current.exists, !current.isBinary, current.matchesStoredRevision(expected),
              current.data != nil, current.unavailableReason != "The file is read-only." else {
            throw GitError("The file changed or cannot be converted. Reload before continuing.")
        }
        return try context.compare.writeWorktreeText(text, to: file, exists: true, format: format).reinterpreting(as: format.encoding)
    }
    /// Restores a missing regular file or chooses a conflict revision, after validating every snapshot stage.
    @discardableResult
    public func restoreComparedVersion(path: String, source: FileRevisionContent, expected: FileComparisonSnapshot, resolve: Bool) async throws -> FileRevisionContent {
        let current = try await context.compare.fileComparison(path: path)
        guard current.worktree.matchesStoredRevision(expected.worktree), current.hasSameSourceRevisions(as: expected) else {
            throw GitError("The file or conflict changed. Reload before continuing.")
        }
        let file = try context.compare.comparisonURL(path)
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
        let current = try await context.compare.fileComparison(path: path)
        guard current.worktree.matchesStoredRevision(expected.worktree), current.hasSameSourceRevisions(as: expected) else {
            throw GitError("The file or conflict changed. Reload before continuing.")
        }
        let file = try context.compare.comparisonURL(path)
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
