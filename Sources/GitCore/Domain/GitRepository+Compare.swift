import Foundation

/// Facade forwarders to `CompareService`; the public API is unchanged.
extension GitRepository {
    public func fileComparison(path: String) async throws -> FileComparisonSnapshot { return try await compareService.fileComparison(path: path) }
    public func displayDiff(target: DiffTarget, ignoreWhitespace: Bool = false) async throws -> (text: String, preview: FileComparisonSnapshot?) {
        return try await compareService.displayDiff(target: target, ignoreWhitespace: ignoreWhitespace)
    }
    public func comparisonPreview(target: DiffTarget) async throws -> FileComparisonSnapshot { return try await compareService.comparisonPreview(target: target) }
    public func historyComparisonContent(endpoint: HistoryEndpoint, path: String) async throws -> FileRevisionContent {
        return try await compareService.historyComparisonContent(endpoint: endpoint, path: path)
    }
    public func saveWorktree(path: String, text: String, expected: FileRevisionContent, format: ComparisonTextFormat? = nil, newFileMode: String? = nil) async throws -> FileRevisionContent {
        return try await compareService.saveWorktree(path: path, text: text, expected: expected, format: format, newFileMode: newFileMode)
    }
    public func markResolved(path: String, expected: FileRevisionContent, encoding: ComparisonEncoding? = nil) async throws {
        try await compareService.markResolved(path: path, expected: expected, encoding: encoding)
    }
    public func streamingDiff(path: String, revision: StreamingRevision) async throws -> String {
        return try await compareService.streamingDiff(path: path, revision: revision)
    }
    public func streamingWorktree(path: String) async throws -> StreamingTextFile { return try await compareService.streamingWorktree(path: path) }
    public func availableStreamingRevisions(path: String) async throws -> [StreamingRevision] { return try await compareService.availableStreamingRevisions(path: path) }
    public func streamingContent(path: String, revision: StreamingRevision) async throws -> StreamingTextFile {
        return try await compareService.streamingContent(path: path, revision: revision)
    }
}
