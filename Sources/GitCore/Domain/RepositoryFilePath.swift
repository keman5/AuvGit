/// Syntax of a concrete repository-relative file path. Operations choose which
/// components to inspect on disk and whether a symbolic-link leaf is allowed.
enum RepositoryFilePath {
    @discardableResult
    static func components(_ path: String) throws -> [String] {
        // The filesystem separates paths at the slash scalar, even when
        // Swift would group it with a following combining mark.
        let scalars = path.unicodeScalars
        let parts = scalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !scalars.contains("\0"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }) else {
            throw GitError("Invalid repository file path.")
        }
        return parts
    }
}
