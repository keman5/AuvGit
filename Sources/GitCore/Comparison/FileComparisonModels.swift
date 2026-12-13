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

    func includingModeChange(in patch: String) -> String {
        guard let change = head.modeChange(to: worktree) else { return patch }
        return "old mode \(change.oldMode)\nnew mode \(change.newMode)\n" + patch
    }
}
