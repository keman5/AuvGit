import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension DiffTextSurface {
    @MainActor
    final class Coordinator {
        struct DocumentKey: Hashable {
            let source: String
            let identity: String
            let languagePath: String
            let style: String
            let split: Bool
            let dark: Bool
            let lineNumbers: Bool
            let fontSize: CGFloat
            let wraps: Bool
        }
        @MainActor
        private struct NativeDocument {
            let key: DocumentKey
            let views: [NSTextView]
            let positions: [NSPoint]
            let hunkRanges: [[NSRange]]
            let hunkKinds: [ComparisonOverviewMarker.Kind]
            let alignedSignature: String?
            let alignedWidths: [CGFloat]
            let alignedWrap: Bool?
            var cost: Int { views.reduce(0) { $0 + ($1.textStorage?.length ?? 0) } }
        }
        private var activeDocument: DocumentKey?
        private static var documents: [NativeDocument] = []
        static func clearDocumentCache() { documents.removeAll() }
        func cacheAndDetachActiveDocument() {
            guard let activeDocument else { return }
            let entry = NativeDocument(key: activeDocument, views: scrolls.compactMap { $0.documentView as? NSTextView }, positions: scrolls.map { $0.contentView.bounds.origin }, hunkRanges: hunkRanges, hunkKinds: hunkKinds, alignedSignature: lastAlignedSignature, alignedWidths: lastAlignedWidths, alignedWrap: lastAlignedWrap)
            Self.documents.removeAll { $0.key == activeDocument }
            if entry.views.count == 2, entry.cost <= 2_000_000 { Self.documents.append(entry) }
            scrolls.forEach { $0.documentView = nil }
            self.activeDocument = nil
            trimDocumentCache()
        }
        private func trimDocumentCache() {
            while Self.documents.count > 4 || Self.documents.reduce(0, { $0 + $1.cost }) > 2_000_000 { Self.documents.removeFirst() }
        }
        /// Keep TextKit's glyphs and line fragments, rather than rebuilding them on every return.
        /// Only detached documents enter the bounded cache; live surfaces never share a text view.
        @discardableResult
        func activateDocument(_ key: DocumentKey) -> Bool {
            if activeDocument == key { return false }
            if let activeDocument {
                let entry = NativeDocument(key: activeDocument, views: scrolls.compactMap { $0.documentView as? NSTextView }, positions: scrolls.map { $0.contentView.bounds.origin }, hunkRanges: hunkRanges, hunkKinds: hunkKinds, alignedSignature: lastAlignedSignature, alignedWidths: lastAlignedWidths, alignedWrap: lastAlignedWrap)
                Self.documents.removeAll { $0.key == activeDocument }
                if entry.views.count == scrolls.count, entry.cost <= 2_000_000 { Self.documents.append(entry) }
            }
            let cached = Self.documents.firstIndex { $0.key == key }.map { Self.documents.remove(at: $0) }
            activeDocument = key
            if let cached {
                for (index, scroll) in scrolls.enumerated() {
                    scroll.documentView = cached.views[index]
                    scroll.contentView.scroll(to: cached.positions[index])
                }
                hunkRanges = cached.hunkRanges; hunkKinds = cached.hunkKinds
                lastAlignedSignature = cached.alignedSignature; lastAlignedWidths = cached.alignedWidths; lastAlignedWrap = cached.alignedWrap
                wraps = cached.alignedWrap
            } else if Self.documents.last?.views.first === scrolls.first?.documentView {
                // The outgoing text systems are cached; install fresh ones before editing.
                for scroll in scrolls {
                    let view = ReadOnlyDiffTextView()
                    view.isEditable = false; view.isSelectable = true; view.isRichText = false; view.allowsUndo = false
                    view.isHorizontallyResizable = true; view.isVerticallyResizable = true
                    view.minSize = .zero; view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                    view.textContainer?.widthTracksTextView = false
                    view.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                    view.textContainerInset = NSSize(width: 8, height: 8)
                    scroll.documentView = view
                }
                wraps = nil
            }
            trimDocumentCache()
            return cached != nil
        }
        var style = ""
        var scrolls: [NSScrollView] = []
        let observers = ObserverTokens()
        var syncing = false, split = true, dark = false
        var synchronized = true, lineNumbers = true
        var wraps: Bool? = nil
        var fontSize: CGFloat = 12
        struct SearchDocument { let text: String; let segments: [NSRange] }
        var searchDocuments: [SearchDocument]?
        var searchTask: Task<Void, Never>?
        var searchGeneration = UUID()
        var searching = false
        var pendingSearchNavigation: (Int, (Int) -> Void)?
        var searchOptions: ComparisonSearchOptions?
        var pendingFirstScroll = false
        var searchStep = 0, matchIndex = -1
        var matches: [(Int, NSRange)] = []
        var signature = "", lastHunk = -1
        var documentIdentity = ""
        var hunkRanges: [[NSRange]] = []
        var hunkKinds: [ComparisonOverviewMarker.Kind] = []
        var lastAlignedSignature: String?
        var lastAlignedWidths: [CGFloat] = []
        var lastAlignedWrap: Bool?
        var aligning = false
        weak var changeCommands: ComparisonEditingCommands?
        weak var changeActiveText: NSTextView?
        var changeSelectedHunk: Int?
        var selectingChange = false
        var changeUpdateScheduled = false
        deinit { searchTask?.cancel() }
    }
}
