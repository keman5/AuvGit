import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

struct NamePromptSheet: View {
    let prompt: MainWindow.NamePrompt
    let onCancel: () -> Void
    let onSubmit: (String) -> Void
    @State var value: String
    init(prompt: MainWindow.NamePrompt, onCancel: @escaping () -> Void, onSubmit: @escaping (String) -> Void) {
        self.prompt = prompt; self.onCancel = onCancel; self.onSubmit = onSubmit
        _value = State(initialValue: prompt.initial)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(prompt.title).font(.headline)
            StableTextField(interactionText("Name"), text: $value, onSubmit: submit).textFieldStyle(.roundedBorder)
            HStack {
                KeyViewProxy(label: L10n.text("cancel", table: "Main"), keyEquivalent: "\u{1b}", minimumWidth: AuvGitDialogButtonStyle.minimumWidth, action: onCancel)
                KeyViewProxy(label: L10n.text("continue", table: "Main"), prominent: true, minimumWidth: AuvGitDialogButtonStyle.minimumWidth, action: submit)
                    .disabled(value.trimmingCharacters(in: .whitespaces).isEmpty)
            }.frame(maxWidth: .infinity)
        }.padding(20).frame(width: 360)
    }
    func submit() {
        let name = value == prompt.initial ? value : value.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        onSubmit(name)
    }
}

/// Own this split directly so SwiftUI's equal distribution cannot overwrite its dividers.
struct WorkspacePaneSplit<Files: View, Diff: View, History: View, Commit: View>: NSViewRepresentable {
    let holdsPreviousPresentation: Bool
    let compact: Bool
    let files: Files
    let diff: Diff
    let history: History
    let commit: Commit

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> WorkspaceSplitView {
        let split = WorkspaceSplitView(compact: compact)
        context.coordinator.hosts.forEach { split.addArrangedSubview($0) }
        return split
    }
    func updateNSView(_ split: WorkspaceSplitView, context: Context) {
        split.holdsPreviousPresentation = holdsPreviousPresentation
        // Do not lay out the old project again while the target snapshot is being read.
        if !holdsPreviousPresentation { context.coordinator.update(self) }
        split.compact = compact
    }
    @MainActor final class Coordinator {
        let files: NSHostingView<AnyView>
        let diff: NSHostingView<AnyView>
        let footer: HistoryCommitSplitView
        let history: NSHostingView<AnyView>
        let commit: NSHostingView<AnyView>
        var hosts: [NSView] { [files, diff, footer] }
        init(_ model: WorkspacePaneSplit) {
            files = NSHostingView(rootView: Self.focusRoot(model.files))
            diff = NSHostingView(rootView: Self.focusRoot(model.diff))
            history = NSHostingView(rootView: Self.focusRoot(model.history))
            commit = NSHostingView(rootView: Self.focusRoot(model.commit))
            footer = HistoryCommitSplitView()
            footer.addArrangedSubview(history)
            footer.addArrangedSubview(commit)
            files.sizingOptions = []; diff.sizingOptions = []; history.sizingOptions = []; commit.sizingOptions = []
        }
        func update(_ model: WorkspacePaneSplit) {
            files.rootView = Self.focusRoot(model.files)
            diff.rootView = Self.focusRoot(model.diff)
            history.rootView = Self.focusRoot(model.history)
            commit.rootView = Self.focusRoot(model.commit)
        }
        static func focusRoot<V: View>(_ view: V) -> AnyView {
            AnyView(view.controlSize(.small).nativeFocusRoot()
                .background(AuvGitStyle.canvas, in: RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                .clipShape(RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius))
                .padding(AuvGitStyle.panelSpacing).background(AuvGitStyle.gutter)
                .transaction { $0.animation = nil; $0.disablesAnimations = true })
        }
    }
}

final class WorkspaceSplitView: NSSplitView, NSSplitViewDelegate {
    lazy var layoutDelegate = SplitViewLayoutDelegate(owner: self)
    var holdsPreviousPresentation = false {
        didSet {
            if holdsPreviousPresentation && !oldValue { window?.makeFirstResponder(self) }
            setAccessibilityEnabled(!holdsPreviousPresentation)
        }
    }
    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        holdsPreviousPresentation && bounds.contains(convert(point, from: superview)) ? self : super.hitTest(point)
    }
    override func keyDown(with event: NSEvent) {
        if !holdsPreviousPresentation { super.keyDown(with: event) }
    }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        rememberExpandedHeights()
    }
    override func setPosition(_ position: CGFloat, ofDividerAt dividerIndex: Int) {
        super.setPosition(position, ofDividerAt: dividerIndex)
        rememberExpandedHeights()
    }
    var compact: Bool {
        didSet {
            guard compact != oldValue, initialized else { return }
            let preferred = expandedHeights ?? (subviews[0].frame.height, subviews[2].frame.height)
            distribute(fileHeight: preferred.0, footerHeight: compact ? footerMinimum : preferred.1)
        }
    }
    var initialized = false
    var expandedHeights: (CGFloat, CGFloat)?
    var distributing = false
    var fileMinimum: CGFloat { compact ? 100 : 120 }
    var diffMinimum: CGFloat { compact ? 160 : 150 }
    let footerMinimum: CGFloat = 160
    override var isFlipped: Bool { true }
    override var dividerThickness: CGFloat { AuvGitStyle.panelSpacing }

    init(compact: Bool) {
        self.compact = compact
        super.init(frame: .zero)
        isVertical = false
        dividerStyle = .thin
        delegate = layoutDelegate
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        if !initialized { initializeDistribution() }
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard subviews.count == 3 else { return }
        if !initialized { initializeDistribution() }
        else {
            let preferred = expandedHeights ?? (subviews[0].frame.height, subviews[2].frame.height)
            distribute(fileHeight: compact ? subviews[0].frame.height : preferred.0,
                       footerHeight: compact ? subviews[2].frame.height : preferred.1)
        }
    }
    func initializeDistribution() {
        guard subviews.count == 3, bounds.height >= fileMinimum + diffMinimum + footerMinimum + 2 * dividerThickness else { return }
        distribute(fileHeight: 340, footerHeight: compact ? 160 : 180)
        // Startup can pass through a smaller frame before the window reaches its final size.
        initialized = subviews[0].frame.height >= 340
        if initialized, !compact { expandedHeights = (subviews[0].frame.height, subviews[2].frame.height) }
    }
    func distribute(fileHeight: CGFloat, footerHeight: CGFloat) {
        guard subviews.count == 3 else { return }
        distributing = true
        defer { distributing = false }
        let available = max(0, bounds.height - 2 * dividerThickness)
        var file = max(fileMinimum, fileHeight)
        var footer = max(footerMinimum, footerHeight)
        var overflow = max(0, file + footer + diffMinimum - available)
        let fileReduction = min(overflow, file - fileMinimum)
        file -= fileReduction; overflow -= fileReduction
        footer -= min(overflow, footer - footerMinimum)
        let diff = max(0, available - file - footer)
        let heights = [file, diff, footer]
        var y: CGFloat = 0
        for (view, height) in zip(subviews, heights) {
            let frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            if view.frame != frame { view.frame = frame; view.needsLayout = true }
            y += height + dividerThickness
        }
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        dividerIndex == 0 ? fileMinimum : subviews[0].frame.maxY + dividerThickness + diffMinimum
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        dividerIndex == 0 ? subviews[2].frame.minY - dividerThickness - diffMinimum : bounds.height - dividerThickness - footerMinimum
    }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
    func rememberExpandedHeights() {
        guard initialized, !compact, !distributing, subviews.count == 3 else { return }
        expandedHeights = (subviews[0].frame.height, subviews[2].frame.height)
    }
}

/// Remove SwiftUI's expanding default title so the toolbar controls its own spaces.
struct ToolbarWindowTitleRemoval: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: .title)
        } else {
            content
        }
    }
}

extension CustomizableToolbarContent {
    @ToolbarContentBuilder
    func compactMainToolbarItem() -> some CustomizableToolbarContent {
        if #available(macOS 26.0, *) { self.sharedBackgroundVisibility(.hidden) }
        else { self }
    }
}
