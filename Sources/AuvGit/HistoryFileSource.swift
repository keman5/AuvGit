import GitCore

enum HistoryFileSource: Equatable {
    case range(HistoryComparisonRange)
    case index
    case stash(String)
    case commit(String)

    func read(in repository: GitRepository) async throws -> (files: [GitCommitFile], untracked: Set<String>) {
        switch self {
        case let .range(range):
            return (try await repository.comparisonFiles(from: range.from, to: range.to), [])
        case .index:
            let files = try await repository.status().filter(\.isStaged)
            return (files.map { GitCommitFile(path: $0.path, status: $0.indexStatus, originalPath: $0.originalPath) }, [])
        case let .stash(hash):
            return try await StashHistory.files(repository: repository, hash: hash)
        case let .commit(hash):
            return (try await repository.commitFiles(hash: hash), [])
        }
    }

    func target(for file: GitCommitFile, untrackedStashFile: Bool) -> DiffTarget {
        switch self {
        case let .range(range): return range.target(for: file)
        case .index: return .staged(path: file.path)
        case let .stash(hash): return .commit(hash: untrackedStashFile ? hash + "^3" : hash, path: file.path)
        case let .commit(hash): return .commit(hash: hash, path: file.path)
        }
    }
}
