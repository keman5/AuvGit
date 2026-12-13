import Foundation

/// One commit in a bounded list query (unpushed commits, a rebase range).
/// Carries only what list rows display; full history uses `GitCommit`.
public struct CommitSummary: Identifiable, Equatable, Sendable {
    public let hash: String
    public let author: String
    public let date: Date
    public let subject: String
    public var id: String { hash }
    public var shortHash: String { String(hash.prefix(8)) }
}

/// The configured commit author identity (`user.name` / `user.email`).
public struct RepositoryUserIdentity: Equatable, Sendable {
    public let name: String
    public let email: String
}

/// Typed read queries for the UI layer. Each method owns its Git arguments
/// and output parsing so views never assemble commands or split raw output.
/// Revisions are resolved through `workflowRevision`, which rejects option
/// injection and pins the value to a commit hash before it is reused.
extension HistoryService {
    /// Configured remote names, in `git remote` order.
    func remoteNames() async throws -> [String] {
        try await workflowRead(["remote"]).split(separator: "\n").map(String.init)
    }

    /// Tag name to the type of object it points at (`commit`, `tag`, …).
    func tagObjectTypes() async throws -> [String: String] {
        let text = try await workflowRead(["for-each-ref", "--format=%(refname:short)%00%(objecttype)", "refs/tags"])
        var types: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            if fields.count == 2 { types[fields[0]] = fields[1] }
        }
        return types
    }

    /// Full message (`%B`, trailing newline included) of one commit.
    func commitMessage(revision: String) async throws -> String {
        let hash = try await workflowRevision(revision)
        return try await workflowRead(["show", "-s", "--format=%B", hash])
    }

    /// Full message of `HEAD`, for pre-filling an amend.
    func headCommitMessage() async throws -> String {
        try await workflowRead(["log", "-1", "--format=%B"])
    }

    /// Throws when either value is unset, matching `git config` lookup.
    func userIdentity() async throws -> RepositoryUserIdentity {
        let name = try await workflowRead(["config", "user.name"]).trimmingCharacters(in: .newlines)
        let email = try await workflowRead(["config", "user.email"]).trimmingCharacters(in: .newlines)
        return RepositoryUserIdentity(name: name, email: email)
    }

    /// Absolute path of this worktree's Git directory.
    func gitDirectoryURL() async throws -> URL {
        let output = try await workflowRead(["rev-parse", "--absolute-git-dir"])
        // Strip only the record terminator; a path may itself end in a newline.
        let path = output.utf8.last == 10 ? String(decoding: output.utf8.dropLast(), as: UTF8.self) : output
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Resolves a path inside the Git directory (e.g. `MERGE_HEAD`,
    /// `rebase-merge`) to an absolute URL, whether or not it exists.
    func gitPath(_ name: String) async throws -> URL {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.hasPrefix("/"),
              !name.contains("\0"), !name.contains("\n"),
              !name.split(separator: "/").contains("..") else { throw GitError("Invalid repository path") }
        let output = try await workflowRead(["rev-parse", "--git-path", name])
        let path = output.utf8.last == 10 ? String(decoding: output.utf8.dropLast(), as: UTF8.self) : output
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return url.appendingPathComponent(path).standardizedFileURL
    }

    /// Short name of the current branch's upstream (e.g. `origin/main`),
    /// or nil when no upstream is configured.
    func upstreamRef() async throws -> String? {
        let result = try await GitProcess.run(at: url, arguments: ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], allowedCodes: [0, 128])
        guard result.code == 0 else { return nil }
        let name = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Newest commits on `HEAD` that the upstream does not have yet.
    /// A non-positive limit returns no commits.
    func unpushedCommits(limit: Int = 8) async throws -> [CommitSummary] {
        guard limit > 0 else { return [] }
        let text = try await workflowRead(["log", "-\(limit)", "--format=%H%x00%an%x00%at%x00%s", "@{upstream}..HEAD", "--"])
        return Self.commitSummaries(text)
    }

    /// Commits in `base..head`, newest first, for rebase plan rows.
    func rebaseRangeCommits(base: String, head: String) async throws -> [CommitSummary] {
        let baseHash = try await workflowRevision(base)
        let headHash = try await workflowRevision(head)
        let text = try await workflowRead(["log", "--format=%H%x00%an%x00%at%x00%s", baseHash + ".." + headHash])
        return Self.commitSummaries(text)
    }

    /// Patch for one file in a stash commit. Untracked files live in the
    /// stash's third parent, so they are shown as a root commit; tracked
    /// changes diff against the first parent (the pre-stash `HEAD`).
    func stashFileDiff(hash: String, path: String, untracked: Bool) async throws -> String {
        guard !path.isEmpty, !path.contains("\0") else { throw GitError("Invalid repository path") }
        let commit = try await workflowRevision(hash)
        let arguments = untracked
            ? ["show", "--format=", "--root", "--patch", "--no-ext-diff", "--no-textconv", "--no-color", commit + "^3", "--", path]
            : ["diff", "--no-ext-diff", "--no-textconv", "--no-color", commit + "^1", commit, "--", path]
        return try await workflowRead(arguments)
    }

    private static func commitSummaries(_ text: String) -> [CommitSummary] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4, let seconds = Double(fields[2]) else { return nil }
            return CommitSummary(hash: fields[0], author: fields[1],
                                 date: Date(timeIntervalSince1970: seconds), subject: fields[3])
        }
    }
}
