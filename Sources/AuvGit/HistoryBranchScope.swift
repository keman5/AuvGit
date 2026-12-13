import Foundation
import GitCore

/// Empty is a deliberate empty scope, distinct from an absent saved preference.
struct HistoryBranchScope {
    static func stashRef(_ stash: GitStash) -> String { "$stash:" + stash.hash }
    static func migrate(_ refs: Set<String>, stashes: [GitStash]) -> Set<String> {
        Set(refs.compactMap { ref in
            if ref.hasPrefix("stash@{") { return stashes.first(where: { $0.ref == ref }).map(stashRef) }
            return ref
        })
    }
    static let recyclable = "$recyclable"
    static let allStashes = "$allStashes"
    static let preferenceKey = SettingsKeys.historyCheckedRefs.name
    static let legacyPreferenceKey = SettingsKeys.historyCheckedRefsLegacy.name
    static func load(repository: URL, defaults: UserDefaults = .standard) -> Set<String>? {
        let settings = SettingsStore(defaults: defaults)
        let key = RepositoryLocation.key(for: repository)
        if let values = settings.value(for: SettingsKeys.historyCheckedRefs)[key] as? [String] { return Set(values) }
        if let legacy = settings.value(for: SettingsKeys.historyCheckedRefsLegacy)[key] as? [String] { return Set(legacy).union([allStashes]) }
        return nil
    }
    static func save(_ refs: Set<String>, repository: URL, defaults: UserDefaults = .standard) {
        let settings = SettingsStore(defaults: defaults)
        var values = settings.value(for: SettingsKeys.historyCheckedRefs)
        values[RepositoryLocation.key(for: repository)] = refs.sorted()
        settings.set(values, for: SettingsKeys.historyCheckedRefs)
    }
    static func branchRef(_ branch: GitBranch) -> String { (branch.isRemote ? "refs/remotes/" : "refs/heads/") + branch.name }
    static func remoteBranchNames(in refs: Set<String>, branches: [GitBranch]) -> Set<String> {
        let available = Set(branches.filter(\.isRemote).map(\.name))
        var selected = Set(branches.filter { $0.isRemote && refs.contains(branchRef($0)) }.map(\.name))
        for branch in branches where !branch.isRemote && (branch.isCurrent || refs.contains(branchRef(branch))) {
            if let upstream = branch.upstream { selected.insert(upstream.replacingOccurrences(of: "refs/remotes/", with: "")) }
        }
        return selected.intersection(available)
    }
    static func defaultRefs(branches: [GitBranch], branch: String) -> Set<String> {
        return ["HEAD", allStashes]
    }
    static func isChecked(_ ref: String, in refs: Set<String>) -> Bool {
        refs.contains(ref) || (ref.hasPrefix("$stash:") && refs.contains(allStashes))
    }
    static func setting(_ ref: String, checked: Bool, in refs: Set<String>, stashes: [GitStash]) -> Set<String> {
        var result = refs
        if ref.hasPrefix("$stash:"), result.contains(allStashes) {
            result.remove(allStashes)
            result.formUnion(stashes.map(stashRef))
        }
        if checked { result.insert(ref) } else { result.remove(ref) }
        return result
    }
    static func revisionRefs(_ refs: Set<String>, branches: [GitBranch], stashes: [GitStash]) -> [String] {
        let available = Set(branches.map(branchRef)).union(stashes.map(stashRef)).union(["HEAD"])
        var selected = refs.intersection(available)
        if refs.contains(allStashes) { selected.formUnion(stashes.map(stashRef)) }
        return selected.filter { !$0.hasPrefix("$stash:") }.sorted()
    }
    static func selectedStashHashes(_ refs: Set<String>, stashes: [GitStash]) -> [String] {
        stashes.filter { isChecked(stashRef($0), in: refs) }.map(\.hash)
    }
    static func preservingStashes(in refs: Set<String>, forBranch branch: String) -> Set<String> {
        refs.filter { $0 == allStashes || $0.hasPrefix("$stash:") }.union([branch])
    }
    /// Widens a checked scope so a requested branch is visible, without
    /// dropping the user's other checked references.
    static func widened(_ refs: Set<String>, forBranch branch: String) -> Set<String> {
        refs.union([branch])
    }
    /// A deep selection survives a refresh only while it still belongs to
    /// the checked scope; a stale selection from another scope is cleared.
    static func selectionIsInScope(selected: String, containingRefs: [String], checkedRefs: Set<String>,
                                   currentBranchRef: String?, checkedStashHashes: [String],
                                   recyclableHashes: [String] = []) -> Bool {
        if checkedStashHashes.contains(selected) { return true }
        if checkedRefs.contains(recyclable), recyclableHashes.contains(selected) { return true }
        var scope = checkedRefs
        if scope.contains("HEAD"), let currentBranchRef { scope.insert(currentBranchRef) }
        return !scope.intersection(containingRefs).isEmpty
    }
    static func presentationReference(requested: String?, previous: String?, availableBranches: Set<String>) -> String {
        if let requested { return requested }
        if let previous, previous == "HEAD" || availableBranches.contains(previous) { return previous }
        return "HEAD"
    }
    static func preferred(containing refs: [String], branches: [GitBranch]) -> String? {
        if let current = branches.first(where: \.isCurrent), refs.contains(branchRef(current)) { return branchRef(current) }
        return refs.filter { $0.hasPrefix("refs/heads/") }.sorted().first ?? refs.sorted().first
    }
}
