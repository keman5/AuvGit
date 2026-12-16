import AppKit
import SwiftUI

struct WorkspaceFooterSplit<History: View, Commit: View>: NSViewRepresentable {
    let history: History
    let commit: Commit
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> HistoryCommitSplitView {
        let view = HistoryCommitSplitView()
        view.addArrangedSubview(context.coordinator.history)
        view.addArrangedSubview(context.coordinator.commit)
        return view
    }
    func updateNSView(_ view: HistoryCommitSplitView, context: Context) {
        context.coordinator.history.rootView = Coordinator.focusRoot(history)
        context.coordinator.commit.rootView = Coordinator.focusRoot(commit)
    }
    @MainActor
    final class Coordinator {
        let history: NSHostingView<AnyView>
        let commit: NSHostingView<AnyView>
        init(_ model: WorkspaceFooterSplit) {
            history = NSHostingView(rootView: Self.focusRoot(model.history))
            commit = NSHostingView(rootView: Self.focusRoot(model.commit))
            history.sizingOptions = []; commit.sizingOptions = []
        }
        static func focusRoot<V: View>(_ view: V) -> AnyView { AnyView(view.controlSize(.small).nativeFocusRoot()) }
    }
}

@MainActor
final class HistoryCommitSplitView: AuvGitTransparentSplitView, NSSplitViewDelegate {
    private lazy var layoutDelegate = SplitViewLayoutDelegate(owner: self)
    private let minimumHistoryWidth: CGFloat = 300
    private let minimumCommitWidth: CGFloat = 280
    private var preferredCommitWidth: CGFloat = 320
    private var trackingDivider = false
    private var distributing = false
    override var dividerThickness: CGFloat { AuvGitStyle.panelSpacing }
    override init(frame: NSRect) {
        super.init(frame: frame)
        isVertical = true; dividerStyle = .thin; delegate = layoutDelegate
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() { super.layout(); distribute() }
    override func resizeSubviews(withOldSize oldSize: NSSize) { distribute() }
    override func mouseDown(with event: NSEvent) {
        trackingDivider = true
        defer { trackingDivider = false; rememberCommitWidth() }
        super.mouseDown(with: event)
    }
    override func setPosition(_ position: CGFloat, ofDividerAt dividerIndex: Int) {
        super.setPosition(position, ofDividerAt: dividerIndex)
        rememberCommitWidth()
    }
    private func distribute() {
        guard !trackingDivider, !distributing, subviews.count == 2, bounds.width > dividerThickness else { return }
        distributing = true
        defer { distributing = false }
        let available = bounds.width - dividerThickness
        let maximumCommitWidth = max(minimumCommitWidth, available - minimumHistoryWidth)
        let commitWidth = min(preferredCommitWidth, maximumCommitWidth, available)
        let historyWidth = available - commitWidth
        let historyFrame = NSRect(x: 0, y: 0, width: historyWidth, height: bounds.height)
        let commitFrame = NSRect(x: historyWidth + dividerThickness, y: 0, width: commitWidth, height: bounds.height)
        if subviews[0].frame != historyFrame { subviews[0].frame = historyFrame }
        if subviews[1].frame != commitFrame { subviews[1].frame = commitFrame }
    }
    private func rememberCommitWidth() {
        guard !trackingDivider, !distributing, subviews.count == 2 else { return }
        let width = subviews[1].frame.width
        if width >= minimumCommitWidth { preferredCommitWidth = width }
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        minimumHistoryWidth
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        bounds.width - dividerThickness - minimumCommitWidth
    }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
}
