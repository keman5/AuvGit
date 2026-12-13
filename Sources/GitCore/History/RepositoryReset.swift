import Foundation

public enum GitResetMode: String, CaseIterable, Sendable { case mixed, soft, hard, keep, merge }
public struct GitResetContext: Equatable, Sendable {
    public let repositoryURL: URL
    public let head: String
    public let reference: String
    public let targetCommit: String?
}
extension HistoryService {
    func resetContext(for revision: String? = nil) async throws -> GitResetContext {
        for marker in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer"] {
            let path = try await workflowRead(["rev-parse", "--git-path", marker]).trimmingCharacters(in: .newlines)
            let target = path.hasPrefix("/") ? URL(fileURLWithPath: path) : url.appendingPathComponent(path)
            guard !FileManager.default.fileExists(atPath: target.path) else { throw GitError("Finish or abort the active Git operation before resetting") }
        }
        let targetCommit: String?
        if let revision { targetCommit = try await workflowRevision(revision) }
        else { targetCommit = nil }
        return GitResetContext(repositoryURL: url.standardizedFileURL, head: try await workflowRevision("HEAD"), reference: try await workflowRead(["rev-parse", "--symbolic-full-name", "HEAD"]).trimmingCharacters(in: .newlines), targetCommit: targetCommit)
    }
    func reset(to revision: String, mode: GitResetMode, expected: GitResetContext? = nil) async throws -> String {
        let hash = try await workflowRevision(revision)
        let current = try await resetContext()
        if let expected {
            guard expected.repositoryURL == current.repositoryURL, expected.head == current.head, expected.reference == current.reference else {
                throw GitError("Repository or HEAD changed. Reopen the reset confirmation.")
            }
            guard expected.targetCommit == nil || expected.targetCommit == hash else {
                throw GitError("Reset target changed. Reopen the reset confirmation.")
            }
        }
        return try await workflowRead(["reset", "--" + mode.rawValue, hash, "--"])
    }
}
