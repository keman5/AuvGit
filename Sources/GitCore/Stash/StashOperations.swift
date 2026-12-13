import Foundation

extension StashService {
    private func validateStash(_ ref: String) async throws {
        guard (try await stashes()).contains(where: { $0.ref == ref }) else { throw GitError("Unknown stash reference") }
    }
    public func dropStash(ref: String) async throws {
        try await validateStash(ref)
        _ = try await run(["stash", "drop", ref])
    }
    public func dropStashes(_ selected: [GitStash]) async throws {
        let current = try await stashes()
        let references = Set(selected.map(\.ref))
        guard !selected.isEmpty, references.count == selected.count,
              selected.allSatisfy({ target in current.contains { $0.ref == target.ref && $0.hash == target.hash } }) else {
            throw GitError("Stash selection changed. Refresh and select the stashes again.")
        }
        // Delete oldest selected entries first so lower stash indices stay stable.
        var deleted: [String] = []
        for target in current.reversed() where references.contains(target.ref) {
            guard try await stashes().contains(where: { $0.ref == target.ref && $0.hash == target.hash }) else {
                throw GitError("Stash selection changed. Refresh and select the stashes again."
                    + (deleted.isEmpty ? "" : " Already deleted: " + deleted.joined(separator: ", ") + "."))
            }
            do {
                _ = try await run(["stash", "drop", target.ref])
                deleted.append(target.ref)
            } catch {
                if deleted.isEmpty { throw error }
                throw GitError(error.localizedDescription
                    + " Already deleted: " + deleted.joined(separator: ", ") + ".")
            }
        }
    }
    public func stashDiff(ref: String) async throws -> String {
        try await validateStash(ref)
        return try await run(["stash", "show", "--patch", "--include-untracked", "--no-ext-diff", "--no-textconv", "--no-color", ref]).text
    }


    public func stashes() async throws -> [GitStash] {
        let tokens = fields(try await run(["stash", "list", "-z", "--format=%gd%x00%gs%x00%H%x00%ct"]).data)
        return try stride(from: 0, to: max(0,tokens.count - 3), by: 4).map {
            guard let timestamp = TimeInterval(tokens[$0+3]) else { throw GitError("Invalid stash timestamp") }
            return GitStash(ref: tokens[$0], subject: tokens[$0+1], hash: tokens[$0+2], createdDate: Date(timeIntervalSince1970: timestamp))
        }
    }
    public func stash(message: String) async throws {
        // Stash uses magic pathspecs internally to clean saved untracked files.
        // No user pathspecs are passed here, so inherited literal mode is unnecessary.
        _ = try await GitProcess.run(at: url, arguments: ["stash", "push", "--include-untracked", "-m", message], literalPathspecs: false)
    }
    public func applyStash(ref: String) async throws {
        try await validateStash(ref)
        _ = try await run(["stash", "apply", ref])
    }
    public func applyStash(_ selected: GitStash) async throws {
        guard let current = try await stashes().first(where: { $0.ref == selected.ref && $0.hash == selected.hash }) else {
            throw GitError("Stash selection changed. Refresh and select the stashes again.")
        }
        try await applyStash(ref: current.ref)
    }
}
