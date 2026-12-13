import Foundation

extension WorkspaceService {
    public func diff(target: DiffTarget, ignoreWhitespace: Bool = false) async throws -> String {
        var args = ["diff", "--no-ext-diff", "--no-textconv", "--no-color"]
        if ignoreWhitespace { args.append("--ignore-all-space") }
        switch target {
        case let .worktree(path, untracked):
            if untracked { args += ["--no-index", "--", "/dev/null", path]; return try await run(args, allowedCodes: [0,1]).text }
            args += ["--", path]
        case let .staged(path):
            let originalPath = try await status(paths: [path]).first { $0.path == path && $0.isStaged }?.originalPath
            args += ["--cached", "-M", "--", path] + (originalPath.map { [$0] } ?? [])
        case let .between(from, to, path, originalPath):
            // Comparing a virtual endpoint with itself is empty; the bare
            // argument list would otherwise mean index vs working tree.
            guard from != to else { return "" }
            let paths = Array(Set([path] + (originalPath.map { [$0] } ?? []))).sorted()
            args += ["-M"] + (try await context.history.historyDiffArguments(from: from, to: to)) + ["--"] + paths
        case let .commit(hash, path):
            let revision = try await workflowRevision(hash)
            let originalPath = try await context.history.commitFiles(hash: revision).first { $0.path == path }?.originalPath
            args = ["show", "--format=", "--root", "--first-parent", "--no-ext-diff", "--no-textconv", "--no-color", "-M"]
                + (ignoreWhitespace ? ["--ignore-all-space"] : []) + [revision, "--", path]
                + (originalPath.map { [$0] } ?? [])
        }
        return try await run(args).text
    }
}
