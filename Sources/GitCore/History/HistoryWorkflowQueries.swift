import Foundation

extension HistoryService {
    func compareReferences(_ left: String, _ right: String) async throws -> String {
        let a = try await workflowRevision(left), b = try await workflowRevision(right)
        return try await workflowRead(["diff", "--no-ext-diff", "--no-textconv", "--no-color", a, b, "--"])
    }
    func reflogText() async throws -> String { try await workflowRead(["reflog", "--date=iso", "--all"]) }
    func blameText(path: String, revision: String) async throws -> String {
        try workflowPath(path)
        let hash = try await workflowRevision(revision)
        return try await workflowRead(["blame", "--date=iso", hash, "--", path])
    }
    func interactiveRebase(onto: String, plan: String) async throws -> String {
        let base = try await workflowRevision(onto), head = try await workflowRevision("HEAD")
        var messages: [Int: String] = [:]
        for (index, line) in plan.components(separatedBy: "\n").enumerated() {
            let fields = line.split(separator: " ", maxSplits: 2)
            if fields.count == 3, ["reword", "r"].contains(String(fields[0])) { messages[index] = String(fields[2]) }
        }
        return try await executeRebase(plan: RebasePlan(base: base, head: head, todo: plan), editedTodo: plan, messages: messages, allowExec: false)
    }

    func rebaseToolsDirectory() async throws -> URL {
        let path = try await workflowRead(["rev-parse", "--git-path", "auvgit-rebase-tools"]).trimmingCharacters(in: .newlines)
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : url.appendingPathComponent(path)
    }
    func cleanupRebaseToolsIfFinished() async {
        guard let path = try? await workflowRead(["rev-parse", "--git-path", "rebase-merge"]).trimmingCharacters(in: .newlines) else { return }
        let active = path.hasPrefix("/") ? URL(fileURLWithPath: path) : url.appendingPathComponent(path)
        if !FileManager.default.fileExists(atPath: active.path), let directory = try? await rebaseToolsDirectory() { try? FileManager.default.removeItem(at: directory) }
    }
}
