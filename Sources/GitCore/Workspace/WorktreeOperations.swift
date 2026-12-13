import Foundation

extension WorkspaceService {
    public func worktrees() async throws -> [GitWorktree] {
        GitWorktree.parsePorcelain(try await run(["worktree", "list", "--porcelain", "-z"]).data)
    }

    public func commonGitDirectory() async throws -> URL {
        let output = try await run(["rev-parse", "--git-common-dir"]).text
        // Strip the record terminator while preserving any newline in the path.
        let path = output.utf8.last == 10 ? String(decoding: output.utf8.dropLast(), as: UTF8.self) : output
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true) }
        return url.appendingPathComponent(path, isDirectory: true).standardizedFileURL
    }

    public func openWorktreeIfAvailable(_ worktree: GitWorktree) async -> GitRepository? {
        guard !worktree.isBare, !worktree.isPrunable else { return nil }
        let location = URL(fileURLWithPath: worktree.path)
        if RepositoryLocation.matches(location, url) { return context.facade }
        guard let repository = try? await GitRepository.open(location),
              RepositoryLocation.matches(location, repository.url) else { return nil }
        async let sourceDirectory = commonGitDirectory()
        async let candidateDirectory = repository.commonGitDirectory()
        guard let (source, candidate) = try? await (sourceDirectory, candidateDirectory),
              RepositoryLocation.matches(source, candidate) else { return nil }
        return repository
    }
}
