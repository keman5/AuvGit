import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

enum HistoryCommitNavigation {
    static func target(commits: [GitCommit], selection: String?, child: Bool) -> String? {
        guard let selected = commits.first(where: { $0.hash == selection }) else { return nil }
        if child { return commits.first { $0.parents.contains(selected.hash) }?.hash }
        return selected.parents.first { parent in commits.contains { $0.hash == parent } }
    }
}

// Selection and column layout do not change graph topology. Reuse it until inputs change.
@MainActor
final class HistoryGraphCache: ObservableObject {
    var commits: [GitCommit] = []
    var firstParent = false
    private var primaryTip: String?
    var cachedGraph: CommitGraph?
    var colorCommits: [GitCommit] = []
    var colorRemoteBranchNames: Set<String> = []
    var colorVisibleRemoteBranchNames: Set<String>?
    var colorLocalUnpushedHashes: Set<String>?
    var colorCurrentBranch: GitBranch?
    var cachedStyles: HistoryGraphStylePlan?
    var measuredAuthors: [String] = []
    var measuredNameWidth: CGFloat = 0
    var measuredDates: [Date] = []
    var datePresentationKey = ""
    var measuredDateWidth: CGFloat = 0

    func compactDateWidth(commits: [GitCommit]) -> CGFloat {
        let dates = commits.map(\.committedDate)
        let key = L10n.locale.identifier + "|" + TimeZone.current.identifier + "|" + String(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
        if dates != measuredDates || key != datePresentationKey {
            measuredDates = dates
            datePresentationKey = key
            measuredDateWidth = dates.map { (HistoryCalendarDate.text($0) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10)]).width }.max() ?? 0
        }
        return HistoryColumnLayout.compactDateWidth(measuredWidth: measuredDateWidth)
    }

    func compactNameWidth(commits: [GitCommit], showsAvatar: Bool, mode: HistoryIdentityMode = .author, names: Bool = true, emails: Bool = false) -> CGFloat {
        let authors = commits.map { mode.text($0, names: names, emails: emails) }
        if authors != measuredAuthors {
            measuredAuthors = authors
            measuredNameWidth = authors.map { ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10)]).width }.max() ?? 0
        }
        return HistoryColumnLayout.compactAuthorNameWidth(measuredWidth: measuredNameWidth, showsAvatar: showsAvatar)
    }

    func graph(commits: [GitCommit], firstParent: Bool, head: String? = nil, currentBranch: GitBranch? = nil) -> CommitGraph {
        let tip: String?
        if let branch = currentBranch, branch.ahead == 0, (branch.behind ?? 0) > 0, let upstream = branch.upstream,
           let incoming = commits.first(where: { $0.refs.contains("refs/remotes/" + upstream) || $0.refs.contains(upstream) }) {
            tip = incoming.hash
        } else {
            tip = head ?? commits.first { commit in
                commit.refs.contains { $0 == "HEAD" || ($0.hasPrefix("HEAD -> ") && !$0.hasSuffix("~")) }
            }?.hash
        }
        if let cachedGraph, self.commits == commits, self.firstParent == firstParent, primaryTip == tip { return cachedGraph }
        let graph = CommitGraph(commits: commits, firstParent: firstParent, primaryTip: tip)
        self.commits = commits
        self.firstParent = firstParent
        primaryTip = tip
        cachedGraph = graph
        return graph
    }

    func styles(commits: [GitCommit], remoteBranchNames: Set<String>, localUnpushedHashes: Set<String>?, currentBranch: GitBranch?, visibleRemoteBranchNames: Set<String>?) -> HistoryGraphStylePlan {
        if let cachedStyles, colorCommits == commits, colorRemoteBranchNames == remoteBranchNames, colorVisibleRemoteBranchNames == visibleRemoteBranchNames, colorLocalUnpushedHashes == localUnpushedHashes, colorCurrentBranch == currentBranch { return cachedStyles }
        let styles = HistoryGraphStylePlan(commits: commits, remoteBranchNames: remoteBranchNames, localUnpushedHashes: localUnpushedHashes, currentBranch: currentBranch, visibleRemoteBranchNames: visibleRemoteBranchNames)
        colorCommits = commits
        colorRemoteBranchNames = remoteBranchNames
        colorVisibleRemoteBranchNames = visibleRemoteBranchNames
        colorLocalUnpushedHashes = localUnpushedHashes
        colorCurrentBranch = currentBranch
        cachedStyles = styles
        return styles
    }
}

// Native tracking uses window coordinates while the table resizes live.
struct HistoryColumnHeader: View {
    let title: String
    let column: HistoryColumn
    @Binding var width: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Text(title).lineLimit(1).truncationMode(.tail)
                .padding(.leading, column == .graph ? HistoryColumnLayout.headerLeadingInset - HistoryColumnLayout.leadingInset : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
            if column != .hash {
                HistoryResizeHandle(title: title, column: column, width: $width)
                    .frame(width: 9, height: 13)
                    .accessibilityLabel(historyText("history.resizeColumn", title))
            }
        }.frame(width: column.clampedWidth(width), height: 28).clipped()
    }
}

struct HistoryResizeHandle: NSViewRepresentable {
    let title: String
    let column: HistoryColumn
    @Binding var width: CGFloat

    func makeNSView(context: Context) -> HistoryResizeHandleView { HistoryResizeHandleView() }
    func updateNSView(_ view: HistoryResizeHandleView, context: Context) {
        view.column = column
        view.width = width
        view.commit = { width = $0 }
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.splitter)
        view.setAccessibilityLabel(historyText("history.resizeColumn", title))
    }
}

final class HistoryResizeHandleView: NSView {
    var column: HistoryColumn = .message
    var width: CGFloat = 360
    var commit: (CGFloat) -> Void = { _ in }
    var originWidth: CGFloat?
    var pointerOrigin: CGFloat = 0
    weak var previousResponder: NSResponder?
    var proposedWidth: CGFloat = 0

    override var acceptsFirstResponder: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.withAlphaComponent(0.22).setFill()
        NSRect(x: bounds.midX - 0.5, y: 0, width: 1, height: bounds.height).fill()
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        finishResize(commitWidth: false)
        originWidth = width
        proposedWidth = width
        pointerOrigin = event.locationInWindow.x
        previousResponder = window.firstResponder
        window.makeFirstResponder(self)

    }

    override func mouseDragged(with event: NSEvent) { updateResize(pointerX: event.locationInWindow.x) }
    override func mouseUp(with event: NSEvent) {
        updateResize(pointerX: event.locationInWindow.x)
        finishResize(commitWidth: true)
    }
    override func cancelOperation(_ sender: Any?) { finishResize(commitWidth: false) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) } else { super.keyDown(with: event) }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { finishResize(commitWidth: false) }
        super.viewWillMove(toWindow: newWindow)
    }

    func updateResize(pointerX: CGFloat) {
        guard let originWidth else { return }
        proposedWidth = column.resizedWidth(origin: originWidth, translation: pointerX - pointerOrigin)
        if proposedWidth != width {
            width = proposedWidth
            commit(proposedWidth)
        }
    }
    func finishResize(commitWidth: Bool) {
        guard let original = originWidth else { return }
        originWidth = nil
        if let window, window.firstResponder === self { window.makeFirstResponder(previousResponder) }
        previousResponder = nil
        if !commitWidth, width != original { width = original; commit(original) }
    }
}
