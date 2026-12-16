import AppKit
import SwiftUI

/// Keep the chosen pane height when resizing or reopening a log window.
struct LogVerticalSplit<Top: View, Bottom: View>: NSViewRepresentable {
    let top: Top
    let bottom: Bottom
    var layout: LogVerticalSplitView.Layout = .comparison
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> LogVerticalSplitView {
        let split = LogVerticalSplitView(layout: layout)
        split.addArrangedSubview(context.coordinator.top)
        split.addArrangedSubview(context.coordinator.bottom)
        return split
    }
    func updateNSView(_ split: LogVerticalSplitView, context: Context) {
        context.coordinator.top.rootView = AnyView(top.nativeFocusRoot())
        context.coordinator.bottom.rootView = AnyView(bottom.nativeFocusRoot())
    }
    @MainActor
    final class Coordinator {
        let top: NSHostingView<AnyView>
        let bottom: NSHostingView<AnyView>
        init(_ model: LogVerticalSplit) {
            top = NSHostingView(rootView: AnyView(model.top.nativeFocusRoot()))
            bottom = NSHostingView(rootView: AnyView(model.bottom.nativeFocusRoot()))
            top.sizingOptions = []; bottom.sizingOptions = []
        }
    }
}

@MainActor
final class LogVerticalSplitView: AuvGitTransparentSplitView, NSSplitViewDelegate {
    enum Layout {
        case comparison, commitDetails

        var heightKey: SettingsKey<Double> {
            switch self {
            case .comparison: SettingsKeys.logComparisonHeight
            case .commitDetails: SettingsKeys.logCommitDetailsHeight
            }
        }

        var minimumTop: CGFloat { self == .comparison ? 300 : 100 }
        var minimumBottom: CGFloat { self == .comparison ? 140 : 144 }
    }

    private let arrangement: Layout
    private lazy var layoutDelegate = SplitViewLayoutDelegate(owner: self)
    private let settings: SettingsStore
    private var preferredHeight: CGFloat
    private var distributing = false
    private var trackingDivider = false
    override var isFlipped: Bool { true }
    override var dividerThickness: CGFloat { AuvGitStyle.panelSpacing }

    init(layout: Layout = .comparison, defaults: UserDefaults = .standard) {
        arrangement = layout
        settings = SettingsStore(defaults: defaults)
        let saved = settings.value(for: layout.heightKey)
        let minimum = layout == .comparison ? layout.minimumBottom : layout.minimumTop
        preferredHeight = saved.isFinite && saved >= minimum && saved <= 20_000 ? saved : layout.heightKey.defaultValue
        super.init(frame: .zero)
        isVertical = false; dividerStyle = .thin; delegate = layoutDelegate
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() { super.layout(); distribute() }
    override func resizeSubviews(withOldSize oldSize: NSSize) { distribute() }
    override func mouseDown(with event: NSEvent) {
        trackingDivider = true
        defer { trackingDivider = false; rememberHeight() }
        super.mouseDown(with: event)
    }
    override func setPosition(_ position: CGFloat, ofDividerAt dividerIndex: Int) {
        super.setPosition(position, ofDividerAt: dividerIndex)
        rememberHeight()
    }
    private func distribute() {
        guard !distributing, !trackingDivider, subviews.count == 2, bounds.height > 0 else { return }
        distributing = true; defer { distributing = false }
        let available = max(0, bounds.height - dividerThickness)
        let top: CGFloat
        switch arrangement {
        case .comparison:
            top = available - min(preferredHeight, max(0, available - arrangement.minimumTop))
        case .commitDetails:
            top = min(preferredHeight, max(0, available - arrangement.minimumBottom))
        }
        let bottom = available - top
        let frames = [NSRect(x: 0, y: 0, width: bounds.width, height: top),
                      NSRect(x: 0, y: top + dividerThickness, width: bounds.width, height: bottom)]
        for (view, frame) in zip(subviews, frames) where view.frame != frame { view.frame = frame }
    }
    private func rememberHeight() {
        guard !distributing, !trackingDivider, subviews.count == 2 else { return }
        let top = subviews[0].frame.height
        let bottom = subviews[1].frame.height
        guard top >= arrangement.minimumTop, bottom >= arrangement.minimumBottom else { return }
        let height = arrangement == .comparison ? bottom : top
        guard height != preferredHeight else { return }
        preferredHeight = height
        settings.set(Double(height), for: arrangement.heightKey)
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(arrangement.minimumTop, maximumDividerPosition)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        maximumDividerPosition
    }

    private var maximumDividerPosition: CGFloat {
        max(0, bounds.height - dividerThickness - arrangement.minimumBottom)
    }
}
