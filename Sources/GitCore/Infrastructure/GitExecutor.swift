import Foundation

/// Stateless git execution for one repository root, shared by every domain
/// service. All process spawning still goes through `GitProcess`, which
/// enforces `GitSecurityPolicy` (transport allowlist, credential redaction,
/// option-injection guards) at the execution layer; services cannot bypass
/// it by construction because this is their only process entry point besides
/// direct `GitProcess.run` calls that predate the split.
struct GitExecutor: Sendable {
    let url: URL

    func run(_ args: [String], allowedCodes: Set<Int32> = [0]) async throws -> GitOutput {
        try await GitProcess.run(at: url, arguments: args, allowedCodes: allowedCodes)
    }
    func fields(_ data: Data) -> [String] {
        data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }
    func validatedCommit(_ revision: String) async throws -> String {
        guard !revision.isEmpty, !revision.hasPrefix("-"), !revision.contains("\0") else { throw GitError("Invalid revision") }
        return try await run(["rev-parse", "--verify", "--end-of-options", revision + "^{commit}"]).text.trimmingCharacters(in: .newlines)
    }
    func validateBranch(_ name: String) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0") else { throw GitError("Invalid branch name") }
        _ = try await run(["check-ref-format", "refs/heads/" + name])
    }
    func validatePath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains(".."),
              !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { throw GitError("Invalid repository path") }
        let target = url.appendingPathComponent(path).standardizedFileURL
        guard target.path.hasPrefix(url.path + "/") else { throw GitError("Path is outside repository") }
        // Resolve the parent, preserving a tracked symlink itself as a valid file.
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().path
        let root = url.resolvingSymlinksInPath().path
        guard parent == root || parent.hasPrefix(root + "/") else { throw GitError("Path is outside repository") }
    }

    // MARK: - Workflow helpers (formerly the WorkflowRead extension)

    func workflowRevision(_ value: String) async throws -> String {
        guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("\0") else { throw GitError("Invalid revision") }
        return try await GitProcess.run(at: url, arguments: ["rev-parse", "--verify", "--end-of-options", value + "^{commit}"]).text.trimmingCharacters(in: .newlines)
    }
    func workflowRead(_ arguments: [String]) async throws -> String {
        try await GitProcess.run(at: url, arguments: arguments).text
    }
    func workflowRead(_ arguments: [String], authentication: NetworkAuthentication.CommandOptions,
                      outputLimitPolicy: GitOutputLimitPolicy = .fail) async throws -> String {
        try await GitProcess.run(at: url, arguments: authentication.arguments + arguments,
                                 environmentOverrides: authentication.environment,
                                 outputLimitPolicy: outputLimitPolicy).text
    }
    func workflowShellPath(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
    func workflowPath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains(".."), !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { throw GitError("Invalid repository path") }
        let target = url.appendingPathComponent(path)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: target.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink { throw GitError("Symbolic link paths are not supported by this operation") }
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().path
        let root = url.resolvingSymlinksInPath().path
        guard parent == root || parent.hasPrefix(root + "/") else { throw GitError("Path is outside repository") }
    }
}
