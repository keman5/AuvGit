import Foundation

extension HistoryService {
    func applyCommit(_ revision: String, command: String, mainline: Int?) async throws {
        guard try await context.workspace.status().isEmpty else { throw GitError("A clean worktree and index are required") }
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
}
