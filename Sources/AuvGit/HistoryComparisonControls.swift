import SwiftUI
import GitCore
import AuvGitLocalization

func historyComparisonText(_ key: String) -> String { L10n.text(key, table: "HistoryComparison") }
func historyEndpointTitle(_ endpoint: HistoryEndpoint) -> String {
    switch endpoint {
    case .index: historyComparisonText("index")
    case .workingTree: historyComparisonText("worktree")
    case let .commit(hash): String(hash.prefix(8))
    }
}

struct HistoryComparisonControls: View {
    @ObservedObject var store: RepositoryStore
    var body: some View {
        if let range = store.historyComparisonRange {
            HStack(spacing: 8) {
                Text(historyEndpointTitle(range.from) + " → " + historyEndpointTitle(range.to))
                    .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                Spacer(minLength: 4)
                Button { store.reverseHistoryComparison() } label: { Image(systemName: "arrow.left.arrow.right") }
                    .buttonStyle(.plain).help(historyComparisonText("reverse"))
                    .accessibilityLabel(historyComparisonText("reverse"))
            }.padding(.horizontal, 12).frame(height: 28).auvGitSectionChrome()
        }
    }
}

/// A deleted auxiliary branch must not keep breaking history loads: it is
/// dropped as soon as the branch list no longer contains it.
enum HistoryAuxiliaryBranch {
    static func validated(_ reference: String?, branches: [GitBranch]) -> String? {
        guard let reference, !branches.isEmpty else { return reference }
        return branches.contains { HistoryBranchScope.branchRef($0) == reference } ? reference : nil
    }
}

struct HistoryAuxiliaryBranchMenu: View {
    @ObservedObject var store: RepositoryStore
    var body: some View {
        Menu {
            Button(historyComparisonText("none")) { store.setAuxiliaryHistoryBranch(nil) }
            ForEach(store.branches) { branch in
                let reference = HistoryBranchScope.branchRef(branch)
                Button {
                    store.setAuxiliaryHistoryBranch(reference)
                } label: {
                    let title = branch.name + " · " + historyComparisonText(branch.isRemote ? "remoteBranch" : "localBranch")
                    if store.auxiliaryHistoryBranch == reference { Label(title, systemImage: "checkmark") }
                    else { Text(title) }
                }
            }
        } label: { Image(systemName: "arrow.triangle.branch") }
            .menuStyle(.borderlessButton).fixedSize()
            .help(historyComparisonText("auxiliary"))
            .accessibilityLabel(historyComparisonText("auxiliary"))
    }
}

