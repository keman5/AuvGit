import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

final class ComparisonPane: NSView {
    let id: String
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let message = NSTextField(wrappingLabelWithString: "")
    let scroll = ComparisonOverviewScrollView()
    let text = ComparisonTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 300), textContainer: nil)
    let gutter = ComparisonLineGutter()
    let leftRail = ComparisonActionRail()
    let rightRail = ComparisonActionRail()
    var leftRailWidth: NSLayoutConstraint!
    var rightRailWidth: NSLayoutConstraint!
    var gutterWidth: NSLayoutConstraint!
    var alignedHeight: CGFloat = 0
    var preservesUndo = false
    var hasLoadedContent = false
    var geometryChanged: (() -> Void)?
    private var lastViewport = NSSize.zero
    private var wrapped: Bool?
    private var measuredDocumentSize: NSSize?
    func invalidateDocumentSize() { measuredDocumentSize = nil }
    init(column: ComparisonEditorColumn) {
        id = column.id
        super.init(frame: .zero)
        clipsToBounds = true
        gutter.clipsToBounds = true
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.isRichText = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.usesFindBar = true
        text.textContainerInset = ComparisonEditorMetrics.textInset
        text.textContainer?.lineFragmentPadding = ComparisonEditorMetrics.lineFragmentPadding
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = true
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize.width = CGFloat.greatestFiniteMagnitude
        text.autoresizingMask = [.width]
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = false
        // Assigning the initial text can resize a detached NSTextView while its
        // parent coordinates are unflipped, leaving a negative frame origin.
        // Every decoration and synchronized scroll uses document-local y values.
        text.setFrameOrigin(.zero)
        scroll.documentView = text
        gutter.text = text
        gutter.scroll = scroll
        leftRail.scroll = scroll
        rightRail.scroll = scroll
        leftRail.clipsToBounds = true
        rightRail.clipsToBounds = true
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        detail.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .right
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [title, detail, scroll, leftRail, rightRail, gutter, message] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        gutterWidth = gutter.widthAnchor.constraint(equalToConstant: gutter.preferredWidth)
        leftRailWidth = leftRail.widthAnchor.constraint(equalToConstant: 0)
        rightRailWidth = rightRail.widthAnchor.constraint(equalToConstant: 0)
        leftRailWidth.priority = .defaultLow
        rightRailWidth.priority = .defaultLow
        let readableWidth = scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 152)
        readableWidth.priority = .defaultHigh
        readableWidth.isActive = true
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), title.trailingAnchor.constraint(lessThanOrEqualTo: detail.leadingAnchor, constant: -4), title.topAnchor.constraint(equalTo: topAnchor, constant: 4), title.heightAnchor.constraint(equalToConstant: 20),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6), detail.centerYAnchor.constraint(equalTo: title.centerYAnchor), detail.widthAnchor.constraint(lessThanOrEqualToConstant: 120),
            leftRail.leadingAnchor.constraint(equalTo: leadingAnchor), leftRail.topAnchor.constraint(equalTo: gutter.topAnchor), leftRail.bottomAnchor.constraint(equalTo: bottomAnchor), leftRailWidth,
            rightRail.trailingAnchor.constraint(equalTo: trailingAnchor), rightRail.topAnchor.constraint(equalTo: gutter.topAnchor), rightRail.bottomAnchor.constraint(equalTo: bottomAnchor), rightRailWidth,
            gutter.leadingAnchor.constraint(equalTo: leftRail.trailingAnchor), gutter.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4), gutter.bottomAnchor.constraint(equalTo: bottomAnchor), gutterWidth,
            scroll.leadingAnchor.constraint(equalTo: gutter.trailingAnchor), scroll.trailingAnchor.constraint(equalTo: rightRail.leadingAnchor), scroll.topAnchor.constraint(equalTo: gutter.topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            message.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), message.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), message.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 20)
        ])
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.controlBackgroundColor.setFill()
        NSRect(x: 0, y: bounds.height - ComparisonEditorMetrics.headerHeight, width: bounds.width, height: ComparisonEditorMetrics.headerHeight).intersection(dirtyRect).fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - ComparisonEditorMetrics.headerHeight, width: bounds.width, height: 1).intersection(dirtyRect).fill()
    }
    required init?(coder: NSCoder) { fatalError() }
    func updateGutterWidth() {
        let width = gutter.preferredWidth
        if gutterWidth.constant != width { gutterWidth.constant = width; needsLayout = true }
    }
    func line(atUTF16 location: Int) -> Int {
        var lower = 0
        var upper = gutter.starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if gutter.starts[middle] <= location { lower = middle + 1 } else { upper = middle }
        }
        return max(lower - 1, 0)
    }
    func line(atY y: CGFloat) -> Int {
        guard let layout = text.layoutManager, let container = text.textContainer, layout.numberOfGlyphs > 0 else { return 0 }
        let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: max(0, y - text.textContainerInset.height)), in: container)
        let character = layout.characterIndexForGlyph(at: min(glyph, layout.numberOfGlyphs - 1))
        var lower = 0
        var upper = gutter.starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if gutter.starts[middle] <= character { lower = middle + 1 } else { upper = middle }
        }
        return max(lower - 1, 0)
    }
    func y(forLine line: Int) -> CGFloat {
        guard let layout = text.layoutManager else { return 0 }
        let character = gutter.starts[min(max(0, line), gutter.starts.count - 1)]
        if character >= gutter.contentLength { return layout.extraLineFragmentRect.minY + text.textContainerInset.height }
        let glyph = layout.glyphIndexForCharacter(at: character)
        return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + text.textContainerInset.height
    }
    /// Own the container width explicitly. TextKit's width tracking and sizeToFit
    /// otherwise compete: one uses the viewport, the other adds the horizontal inset.
    func prepareTextGeometry() {
        let viewport = scroll.contentView.bounds.size
        guard viewport.width > ComparisonEditorMetrics.minimumTextViewportWidth else { return }
        text.textContainer?.widthTracksTextView = false
        if wrapped == true {
            text.setFrameSize(NSSize(width: viewport.width, height: max(text.frame.height, viewport.height)))
            let width = max(1, viewport.width - 2 * text.textContainerInset.width)
            if text.textContainer?.containerSize.width != width {
                invalidateDocumentSize()
                text.textContainer?.containerSize.width = width
            }
        } else {
            if text.textContainer?.containerSize.width != CGFloat.greatestFiniteMagnitude {
                invalidateDocumentSize()
                text.textContainer?.containerSize.width = CGFloat.greatestFiniteMagnitude
            }
            text.setFrameSize(NSSize(width: max(text.frame.width, viewport.width), height: max(text.frame.height, viewport.height)))
        }
    }
    func fitDocument() {
        let viewport = scroll.contentView.bounds.size
        guard viewport.width > ComparisonEditorMetrics.minimumTextViewportWidth else { return }
        let clip = scroll.contentView
        let origin = clip.bounds.origin
        let postsChanges = clip.postsBoundsChangedNotifications
        clip.postsBoundsChangedNotifications = false
        defer { clip.postsBoundsChangedNotifications = postsChanges }
        if measuredDocumentSize == nil {
            text.sizeToFit()
            measuredDocumentSize = text.frame.size
        }
        // Keep wrapped document width fixed after sizeToFit, including after adding
        // paragraph padding or changing an arrow rail width.
        let natural = measuredDocumentSize!
        let width = wrapped == true ? viewport.width : max(natural.width, viewport.width)
        text.setFrameSize(NSSize(width: width, height: max(natural.height, viewport.height, alignedHeight)))
        text.setFrameOrigin(.zero)
        // sizeToFit briefly shrinks aligned documents; that must not clamp the viewport or synchronize other panes.
        clip.scroll(to: NSPoint(x: origin.x, y: min(max(0, origin.y), max(0, text.frame.height - viewport.height))))
        scroll.reflectScrolledClipView(clip)
    }
    override func layout() {
        super.layout()
        guard window != nil else { return }
        let viewport = scroll.contentView.bounds.size
        guard viewport.width > ComparisonEditorMetrics.minimumTextViewportWidth else { return }
        if viewport != lastViewport { lastViewport = viewport; geometryChanged?() }
        prepareTextGeometry()
        fitDocument()
    }
    func wrap(_ enabled: Bool) {
        guard wrapped != enabled else { return }
        wrapped = enabled
        text.isHorizontallyResizable = !enabled
        text.textContainer?.widthTracksTextView = false
        text.autoresizingMask = enabled ? [.width] : []
        prepareTextGeometry()
    }
}
