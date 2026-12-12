import Foundation

public enum HistoryReference {
    /// Resolves a short reference to its full ref name. Returns nil when the
    /// name is ambiguous (local/remote branch collision, or a tag sharing a
    /// branch name) instead of handing git a string it would resolve to the
    /// local branch by ref lookup order. Callers that persist a selection
    /// should store the full `refs/…` name.
    public static func canonical(_ reference: String?, branches: [GitBranch], tags: [String] = []) -> String? {
        guard let reference, !reference.isEmpty else { return nil }
        if reference.hasPrefix("refs/") { return reference }
        let matches = branches.filter { $0.name == reference }
        let tagMatch = tags.contains(reference)
        if matches.count == 1, !tagMatch, let branch = matches.first {
            return (branch.isRemote ? "refs/remotes/" : "refs/heads/") + branch.name
        }
        if matches.isEmpty, tagMatch { return "refs/tags/" + reference }
        if matches.count > 1 || (matches.count == 1 && tagMatch) { return nil }
        return reference // Pinned hashes, HEAD and stash refs are already exact inputs.
    }
}
