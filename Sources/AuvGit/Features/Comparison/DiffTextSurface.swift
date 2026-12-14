import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization


/// AppKit lays out a single attributed document per column, keeping large patches
/// out of SwiftUI's view tree. Selection and Cmd-C use standard text editing behavior.
struct DiffTextSurface: NSViewRepresentable {
    let diff: ParsedDiff
    let sourceText: String
    let languagePath: String
    let documentIdentity: String
    let sideBySide: Bool
    let selectedHunk: Int
    let dark: Bool
    @SettingsValue(SettingsKeys.editorAdditionColor) private var additionColor
    @SettingsValue(SettingsKeys.editorDeletionColor) private var deletionColor
    @SettingsValue(SettingsKeys.editorModificationColor) private var modificationColor
    @SettingsValue(SettingsKeys.editorFontName) private var fontName
    @SettingsValue(SettingsKeys.editorSyntaxHighlight) private var syntaxHighlight
    @SettingsValue(SettingsKeys.editorCharacterDiff) private var characterDiff
    @SettingsValue(SettingsKeys.editorTabWidth) private var tabWidth
    @SettingsValue(SettingsKeys.editorShowWhitespace) private var showWhitespace
    let wraps: Bool
    let lineNumbers: Bool
    let synchronized: Bool
    let fontSize: CGFloat
    let compact: Bool
    let searchOptions: ComparisonSearchOptions
    let searchStep: Int
    @Binding var matchCount: Int
    @Binding var matchIndex: Int
    @Binding var searchError: String?
    let scrollsToFirstChange: Bool
    let onFirstScroll: () -> Void
    var changeCommands: ComparisonEditingCommands? = nil
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSStackView {
        let stack = AlignedDiffStackView(); stack.onResize = { [weak coordinator = context.coordinator] in coordinator?.alignWrappedRows() }; stack.orientation = .horizontal; stack.spacing = 1; stack.distribution = .fillEqually
        for _ in 0..<2 {
            let scroll = ComparisonOverviewScrollView(); scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
            scroll.verticalScrollElasticity = .none; scroll.horizontalScrollElasticity = .none
            let view = ReadOnlyDiffTextView(); view.isEditable = false; view.isSelectable = true; view.isRichText = false; view.allowsUndo = false
            view.isHorizontallyResizable = true; view.isVerticallyResizable = true
            view.minSize = .zero; view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.textContainerInset = NSSize(width: 8, height: 8)
            scroll.documentView = view; stack.addArrangedSubview(scroll)
            context.coordinator.scrolls.append(scroll)
            context.coordinator.observers.add(NotificationCenter.default.addObserver(forName: NSTextView.didChangeSelectionNotification, object: nil, queue: .main) { [weak coordinator = context.coordinator] notification in
                let view = notification.object as? NSTextView
                MainActor.assumeIsolated {
                    guard let coordinator, let view, coordinator.scrolls.contains(where: { $0.documentView === view }) else { return }
                    coordinator.highlightCurrentRow(in: view)
                }
            })
            scroll.contentView.postsBoundsChangedNotifications = true
            context.coordinator.observers.add(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak coordinator = context.coordinator, weak scroll] _ in
                MainActor.assumeIsolated {
                    guard let coordinator, let scroll else { return }
                    coordinator.synchronizeScroll(from: scroll)
                }
            })
        }
        return stack
    }
    static func dismantleNSView(_ stack: NSStackView, coordinator: Coordinator) {
        coordinator.cacheAndDetachActiveDocument()
    }
    func updateNSView(_ stack: NSStackView, context: Context) {
        let coordinator = context.coordinator
        coordinator.changeCommands = changeCommands
        changeCommands?.navigateChangeAction = { [weak coordinator] forward in coordinator?.navigateChange(forward: forward) }
        let changedIdentity = coordinator.documentIdentity != documentIdentity
        if changedIdentity {
            coordinator.documentIdentity = documentIdentity
            coordinator.pendingFirstScroll = false
            coordinator.lastHunk = -1
        }
        let signature = sourceText
        coordinator.synchronized = synchronized
        let changedDocument = changedIdentity || coordinator.signature != signature
        if changedDocument { coordinator.changeActiveText = nil; coordinator.changeSelectedHunk = nil }
        let style = "\(compact)|\(additionColor)|\(deletionColor)|\(modificationColor)|\(fontName)|\(syntaxHighlight)|\(characterDiff)|\(tabWidth)|\(showWhitespace)"
        let changedStyle = coordinator.style != style
        coordinator.style = style
        var restored = false
        if changedStyle || changedDocument || coordinator.split != sideBySide || coordinator.dark != dark || coordinator.lineNumbers != lineNumbers || coordinator.fontSize != fontSize || coordinator.wraps != wraps {
            coordinator.syncing = true
            restored = coordinator.activateDocument(.init(source: signature, identity: documentIdentity, languagePath: languagePath, style: style, split: sideBySide, dark: dark, lineNumbers: lineNumbers, fontSize: fontSize, wraps: wraps))
            coordinator.lineNumbers = lineNumbers; coordinator.fontSize = fontSize
            if !restored { coordinator.lastAlignedSignature = nil }
            coordinator.signature = signature; coordinator.split = sideBySide; coordinator.dark = dark
            let documents = restored ? nil : render()
            if let documents { coordinator.hunkRanges = documents.ranges }
            if !restored { coordinator.hunkKinds = diff.hunks.indices.map { index in
                let start = diff.hunks[index].lineIndex
                let end = index + 1 < diff.hunks.count ? diff.hunks[index + 1].lineIndex : diff.lines.count
                let rows = diff.lines[start..<end]
                let additions = rows.contains { $0.kind == .addition }, deletions = rows.contains { $0.kind == .deletion }
                return additions && !deletions ? .addition : deletions && !additions ? .deletion : .modification
            } }
            coordinator.scrolls[1].isHidden = !sideBySide
            for (index, scroll) in coordinator.scrolls.enumerated() {
                let view = scroll.documentView as! NSTextView
                view.backgroundColor = AuvGitStyle.canvasColor
                view.layoutManager?.showsInvisibleCharacters = showWhitespace
                let selection = view.selectedRange()
                let position = scroll.contentView.bounds.origin
                if let documents { view.textStorage?.setAttributedString(documents.text[index]) }
                let length = (view.string as NSString).length
                view.setSelectedRange(changedDocument && scrollsToFirstChange ? NSRange(location: 0, length: 0) : NSRange(location: min(selection.location, length), length: min(selection.length, max(0, length - selection.location))))
                scroll.contentView.scroll(to: changedDocument && scrollsToFirstChange ? .zero : position)
            }
            coordinator.searchOptions = nil
            coordinator.searchDocuments = nil
            coordinator.syncing = false
        }
        coordinator.syncing = true
        for scroll in coordinator.scrolls {
            guard let view = scroll.documentView as? NSTextView else { continue }
            scroll.hasHorizontalScroller = !wraps
            if coordinator.wraps != wraps {
                let position = scroll.contentView.bounds.origin
                view.isHorizontallyResizable = !wraps
                view.autoresizingMask = wraps ? [.width] : []
                view.textContainer?.widthTracksTextView = wraps
                view.textContainer?.containerSize = NSSize(width: wraps ? max(1, scroll.contentSize.width) : CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                if wraps { view.setFrameSize(NSSize(width: scroll.contentSize.width, height: view.frame.height)) }
                scroll.contentView.scroll(to: position)
            }
        }
        coordinator.syncing = false
        coordinator.wraps = wraps
        coordinator.alignWrappedRows()
        if restored { coordinator.refreshOverviews() }
        if coordinator.searchOptions != searchOptions {
            coordinator.startSearch(searchOptions) { count, error in
                self.matchCount = count; self.matchIndex = 0; self.searchError = error
            }
        }
        if coordinator.searchStep != searchStep {
            let direction = searchStep > coordinator.searchStep ? 1 : -1
            coordinator.searchStep = searchStep
            coordinator.navigateSearch(direction: direction) { self.matchIndex = $0 }
        }

        if scrollsToFirstChange, !coordinator.pendingFirstScroll, let firstIndex = coordinator.hunkRanges.firstIndex(where: { $0[0].length > 0 || $0[1].length > 0 }) {
            let first = coordinator.hunkRanges[firstIndex]
            coordinator.pendingFirstScroll = true
            DispatchQueue.main.async {
                guard coordinator.documentIdentity == documentIdentity else { return }
                guard coordinator.signature == signature else { coordinator.pendingFirstScroll = false; return }
                coordinator.alignWrappedRows()
                coordinator.navigate(column: 0, range: first[0])
                coordinator.lastHunk = firstIndex; self.onFirstScroll()
            }
        }
        coordinator.scheduleChangeTargets()
        if changeCommands == nil, !scrollsToFirstChange, selectedHunk >= 0, selectedHunk < coordinator.hunkRanges.count, selectedHunk != coordinator.lastHunk {
            coordinator.lastHunk = selectedHunk
            coordinator.navigate(column: 0, range: coordinator.hunkRanges[selectedHunk][0])
        }
    }
    private func render() -> (text: [NSAttributedString], ranges: [[NSRange]]) {
        let left = NSMutableAttributedString(), right = NSMutableAttributedString()
        var ranges: [[NSRange]] = []
        let font = EditorPreferences.font(name: fontName, size: Double(fontSize))
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = []
        paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(min(16, max(1, tabWidth)))
        func append(_ line: DiffLine?, to output: NSMutableAttributedString, number: Int?, prefix: String = "") {
            let kind = line?.kind ?? .context
            let background: NSColor = kind == .addition ? DiffVisualStyle.lineBackground(EditorPreferences.color(additionColor, fallback: .systemGreen), dark: dark) : kind == .deletion ? DiffVisualStyle.lineBackground(EditorPreferences.color(deletionColor, fallback: .systemRed), dark: dark) : kind == .hunk ? NSColor.systemBlue.withAlphaComponent(0.12) : AuvGitStyle.canvasColor
            let gutter = lineNumbers ? ((number.map { String(format: "%6d", $0) } ?? "      ") + "  ") : ""
            let marker = sideBySide ? (kind == .addition ? "+ " : kind == .deletion ? "− " : "  ") : ""
            let rowOffset = output.length
            let contentOffset = rowOffset + gutter.utf16.count + marker.utf16.count + prefix.utf16.count
            output.append(NSAttributedString(string: gutter + marker + prefix + (line?.text ?? "") + "\n", attributes: [.font: font, .paragraphStyle: paragraph, .foregroundColor: kind == .metadata || kind == .hunk ? NSColor.secondaryLabelColor : NSColor.textColor, .backgroundColor: background]))
            if kind == .addition || kind == .deletion {
                output.addAttribute(.auvGitDiffRowBackground, value: background, range: NSRange(location: rowOffset, length: output.length - rowOffset))
            }
            if lineNumbers {
                // Style only the number columns; preserve the original text and offsets.
                let numberColumnsLength = gutter.utf16.count + (sideBySide ? 0 : 7)
                output.addAttributes([.font: DiffVisualStyle.lineNumberFont(codeSize: fontSize), .foregroundColor: DiffVisualStyle.lineNumberColor], range: NSRange(location: rowOffset, length: numberColumnsLength))
            }
            // Gutter and marker are display decoration, excluded from plain-text copy.
            if contentOffset > rowOffset {
                output.addAttribute(.auvGitDiffDecoration, value: true, range: NSRange(location: rowOffset, length: contentOffset - rowOffset))
            }
            if sideBySide, line == nil {
                output.addAttribute(.auvGitDiffDecoration, value: true, range: NSRange(location: rowOffset, length: output.length - rowOffset))
                output.removeAttribute(.backgroundColor, range: NSRange(location: rowOffset, length: output.length - rowOffset))
            }
            if sideBySide, kind == .addition || kind == .deletion {
                let color = kind == .addition ? EditorPreferences.color(additionColor, fallback: .systemGreen) : EditorPreferences.color(deletionColor, fallback: .systemRed)
                output.addAttribute(.foregroundColor, value: color, range: NSRange(location: rowOffset + gutter.utf16.count, length: 1))
            }
            if syntaxHighlight, let line, [.context, .addition, .deletion].contains(line.kind) {
                for token in SyntaxHighlighter.tokens(in: line.text, path: languagePath) {
                    let color: NSColor
                    switch token.kind { case .keyword: color = .systemPurple; case .string: color = .systemRed; case .comment: color = .secondaryLabelColor; case .number: color = .systemBlue }
                    output.addAttribute(.foregroundColor, value: color, range: NSRange(location: contentOffset + token.range.location, length: token.range.length))
                }
            }
        }
        ranges = Array(repeating: [NSRange(location: 0, length: 0), NSRange(location: 0, length: 0)], count: diff.hunks.count)
        var anchored: Set<Int> = []
        for row in PatchPreviewRows.make(diff, sideBySide: sideBySide, compact: compact) {
            if row.isChange, let hunk = row.hunk, ranges.indices.contains(hunk), anchored.insert(hunk).inserted {
                ranges[hunk] = [NSRange(location: left.length, length: 1), NSRange(location: right.length, length: sideBySide ? 1 : 0)]
            }
            if sideBySide {
                let leftStart = left.length, rightStart = right.length
                let leftOffset = left.length + (lineNumbers ? 8 : 0) + 2, rightOffset = right.length + (lineNumbers ? 8 : 0) + 2
                append(row.left, to: left, number: row.left?.oldNumber)
                append(row.right, to: right, number: row.right?.newNumber)
                if row.left == nil, row.right?.kind == .addition {
                    left.addAttribute(.auvGitDiffMissingRowColor, value: EditorPreferences.color(deletionColor, fallback: .systemRed), range: NSRange(location: leftStart, length: left.length - leftStart))
                }
                if row.right == nil, row.left?.kind == .deletion {
                    right.addAttribute(.auvGitDiffMissingRowColor, value: EditorPreferences.color(additionColor, fallback: .systemGreen), range: NSRange(location: rightStart, length: right.length - rightStart))
                }
                if characterDiff, let a = row.left, let b = row.right, row.isChange {
                    let character = CharacterDiff(source: a.text, target: b.text)
                    for range in character.source { left.addAttribute(.backgroundColor, value: DiffVisualStyle.characterBackground(EditorPreferences.color(deletionColor, fallback: .systemRed), dark: dark), range: NSRange(location: leftOffset + range.location, length: range.length)) }
                    for range in character.target { right.addAttribute(.backgroundColor, value: DiffVisualStyle.characterBackground(EditorPreferences.color(additionColor, fallback: .systemGreen), dark: dark), range: NSRange(location: rightOffset + range.location, length: range.length)) }
                }
            } else if let line = row.left {
                let old = lineNumbers ? ((line.oldNumber.map { String(format: "%6d", $0) } ?? "      ") + " ") : ""
                append(line, to: left, number: line.newNumber, prefix: old + (line.kind == .addition ? "+ " : line.kind == .deletion ? "− " : "  "))
            }
            if row.isChange, let hunk = row.hunk, ranges.indices.contains(hunk) {
                ranges[hunk][0].length = left.length - ranges[hunk][0].location
                if sideBySide { ranges[hunk][1].length = right.length - ranges[hunk][1].location }
            }
        }
        return ([left, right], ranges)
    }
}
