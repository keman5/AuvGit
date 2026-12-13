import Foundation

extension RefService {
    public func createTag(name: String, commit: String) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0") else { throw GitError("Invalid tag name") }
        _ = try await run(["check-ref-format", "refs/tags/" + name])
        let hash = try await validatedCommit(commit)
        _ = try await run(["tag", "--", name, hash])
    }
}
