/// Syntax of a concrete repository-relative file path. Operations choose which
/// components to inspect on disk and whether a symbolic-link leaf is allowed.
enum RepositoryFilePath {
    @discardableResult
    static func components(_ path: String) throws -> [Substring] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }) else {
            throw GitError("Invalid repository file path.")
        }
        return parts
    }
}
