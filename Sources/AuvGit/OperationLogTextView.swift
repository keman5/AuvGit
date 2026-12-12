import AppKit
import SwiftUI

/// A native responder gives Select All / Copy their normal macOS behavior.
/// Expanding a row never steals keyboard focus; focus arrives only by
/// clicking or tabbing into the text, and is reported back through onFocus
/// either way. Content reloads (late child commands) preserve the scroll
/// position and selection instead of jumping to the top.
struct OperationLogTextView: NSViewRepresentable {
    let content: String
    let focused: Bool
    let onFocus: () -> Void
    final class Coordinator { var focused = false }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let text = OperationDetailTextView(frame: NSRect(x: 0, y: 0, width: 680, height: 100))
        text.isEditable = false; text.isSelectable = true; text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.textContainerInset = NSSize(width: 5, height: 5)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize.height = CGFloat.greatestFiniteMagnitude
        text.drawsBackground = false
        let scroll = NSScrollView(); scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = text
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? OperationDetailTextView else { return }
        text.onFocus = onFocus
        context.coordinator.focused = focused
        guard text.string != content else { return }
        let visibleOrigin = scroll.contentView.bounds.origin
        let selection = text.selectedRange()
        text.string = content
        text.sizeToFit()
        let length = (content as NSString).length
        if selection.location <= length {
            text.setSelectedRange(NSRange(location: selection.location,
                                          length: min(selection.length, length - selection.location)))
        }
        // Restore the scroll offset, clamped to the new content height.
        let maxY = max(0, text.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: visibleOrigin.x, y: min(visibleOrigin.y, maxY)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}
private final class OperationDetailTextView: NSTextView {
    var onFocus: (() -> Void)?
    override func mouseDown(with event: NSEvent) { onFocus?(); super.mouseDown(with: event) }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }
}
