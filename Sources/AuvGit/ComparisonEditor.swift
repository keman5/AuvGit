import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

enum ComparisonEditorMetrics {
    static let textInset = NSSize(width: 3, height: 4)
    static let lineFragmentPadding: CGFloat = 2
    static var minimumTextViewportWidth: CGFloat { 2 * (textInset.width + lineFragmentPadding) }
    static let headerHeight: CGFloat = 28
    static let actionButtonWidth: CGFloat = 20
    static let actionRailWidth = actionButtonWidth * 2 + 4
    static func signWidth(codeFont: NSFont) -> CGFloat {
        max(12, ceil(codeFont.pointSize * 0.65) + 4)
    }
    static func signPath(addition: Bool, center: NSPoint, codeSize: CGFloat) -> NSBezierPath {
        // Avoid CoreText's system-font fallback for U+2212 while drawing the gutter.
        let half = max(3, codeSize * 0.25)
        let path = NSBezierPath()
        path.lineWidth = max(1, codeSize / 10)
        path.move(to: NSPoint(x: center.x - half, y: center.y))
        path.line(to: NSPoint(x: center.x + half, y: center.y))
        if addition {
            path.move(to: NSPoint(x: center.x, y: center.y - half))
            path.line(to: NSPoint(x: center.x, y: center.y + half))
        }
        return path
    }
    static func gutterWidth(firstLine: Int, lineCount: Int, codeFont: NSFont, showsNumbers: Bool) -> CGFloat {
        let sign = signWidth(codeFont: codeFont)
        guard showsNumbers else { return sign + 6 }
        let digits = max(3, String(max(firstLine, firstLine + max(0, lineCount - 1))).count)
        let numberFont = DiffVisualStyle.lineNumberFont(codeSize: codeFont.pointSize)
        let numbers = (String(repeating: "8", count: digits) as NSString).size(withAttributes: [.font: numberFont]).width
        return ceil(numbers) + sign + 6
    }
}

enum DiffVisualStyle {
    static let actionBackgroundColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(white: dark ? 0.16 : 0.93, alpha: 1)
    }
    static let actionColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(white: dark ? 0.72 : 0.40, alpha: 1)
    }
    static func lineNumberFont(codeSize: CGFloat) -> NSFont {
        .monospacedDigitSystemFont(ofSize: max(8, codeSize - 2), weight: .regular)
    }
    static var lineNumberColor: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor.labelColor.withAlphaComponent(dark ? 0.48 : 0.40)
        }
    }
    static func lineBackground(_ color: NSColor, dark: Bool) -> NSColor {
        color.withAlphaComponent(dark ? 0.18 : 0.10)
    }
    static func characterBackground(_ color: NSColor, dark: Bool) -> NSColor {
        color.withAlphaComponent(dark ? 0.48 : 0.43)
    }
}

struct ComparisonEditorColumn: Identifiable, Equatable {
    let id: String
    let title: String
    let text: String
    let isEditable: Bool
    let message: String?
    var firstLine: Int = 1
    var detail: String = ""
    var preservesUndo: Bool = false
    var lineEnding: ComparisonLineEnding = .lf

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.isEditable == rhs.isEditable &&
            lhs.message == rhs.message && lhs.firstLine == rhs.firstLine && lhs.detail == rhs.detail &&
            lhs.preservesUndo == rhs.preservesUndo && lhs.lineEnding == rhs.lineEnding &&
            FileText.matches(lhs.text, rhs.text)
    }
}

struct ComparisonCursorStatus {
    let line: Int
    let column: Int
    let selectedCharacters: Int
}

struct ComparisonEditor: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("editor.additionColor") private var additionColor = ""
    @AppStorage("editor.deletionColor") private var deletionColor = ""
    @AppStorage("editor.modificationColor") private var modificationColor = ""
    @AppStorage("editor.fontName") private var fontName = ""
    @AppStorage("editor.fontSize") private var fontSize = 12.0
    @AppStorage("editor.tabWidth") private var tabWidth = 4
    @AppStorage("editor.syntaxHighlight") private var syntaxHighlight = true
    @AppStorage("editor.characterDiff") private var characterDiff = true
    @AppStorage("editor.showWhitespace") private var showWhitespace = false
    @AppStorage("editor.highlightCurrentLine") private var highlightCurrentLine = true
    let columns: [ComparisonEditorColumn]
    let wrapLines: Bool
    let showLineNumbers: Bool
    let synchronizeScroll: Bool
    let search: String
    let navigation: Int
    let changeNavigation: Int
    let onEdit: (String, String) -> Void
    var languagePath: String = ""
    var comparisonRules = ComparisonRules()
    var mergeResultBelow = false
    var publishesChangeNavigation = true
    var onStageEdit: ((String, NSRange, ComparisonTransfer.Granularity, Bool) -> Void)? = nil
    var resolver: ComparisonResolverState? = nil
    var onCursorChange: ((ComparisonCursorStatus) -> Void)? = nil
    var onActivePaneChange: ((String) -> Void)? = nil
    var editingCommands: ComparisonEditingCommands? = nil
    var revealRequest: ComparisonRevealRequest? = nil
    var overviewMarkers: [ComparisonOverviewMarker]? = nil
    var onOverviewJump: ((Int) -> Void)? = nil
    var onOverviewNavigate: ((Double) -> Void)? = nil
    var scrollsToFirstChangeOnOpen = false
    var searchOptions: ComparisonSearchOptions? = nil
    var readOnlyDocumentIdentity: String? = nil
    var effectiveSearch: ComparisonSearchOptions { searchOptions ?? ComparisonSearchOptions(query: search) }

    func makeCoordinator() -> Coordinator {
        if let cached = Coordinator.takeReadOnlyDocument(for: self) { return cached }
        return Coordinator(self)
    }
    func makeNSView(context: Context) -> NSSplitView {
        if let retained = context.coordinator.retainedSplit {
            context.coordinator.retainedSplit = nil
            context.coordinator.update(self)
            return retained
        }
        let split = ComparisonSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        context.coordinator.split = split
        split.onAttach = { [weak coordinator = context.coordinator] in coordinator?.scheduleAlignment() }
        context.coordinator.update(self)
        return split
    }
    func updateNSView(_ nsView: NSSplitView, context: Context) { context.coordinator.update(self) }
    static func dismantleNSView(_ nsView: NSSplitView, coordinator: Coordinator) {
        coordinator.cacheReadOnlyDocument(nsView)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var model: ComparisonEditor
        weak var split: NSSplitView?
        var retainedSplit: NSSplitView?
        private var cachedScrollPositions: [NSPoint]?
        private var cachedConflictSelection: Int?
        private static var readOnlyDocuments: [Coordinator] = []
        static func clearReadOnlyDocumentCache() { readOnlyDocuments.removeAll() }
        static func takeReadOnlyDocument(for value: ComparisonEditor) -> Coordinator? {
            guard value.readOnlyDocumentIdentity != nil, value.columns.allSatisfy({ !$0.isEditable }),
                  let index = readOnlyDocuments.firstIndex(where: {
                      $0.retainedSplit?.window == nil && $0.retainedSplit?.superview == nil &&
                      $0.model.readOnlyDocumentIdentity == value.readOnlyDocumentIdentity &&
                      $0.model.languagePath == value.languagePath && $0.model.columns == value.columns
                  }) else { return nil }
            let coordinator = readOnlyDocuments.remove(at: index)
            coordinator.lastNavigation = value.navigation
            coordinator.lastChangeNavigation = value.changeNavigation
            return coordinator
        }
        func cacheReadOnlyDocument(_ split: NSSplitView) {
            guard model.readOnlyDocumentIdentity != nil, model.columns.allSatisfy({ !$0.isEditable }) else { return }
            let cost = model.columns.reduce(0) { $0 + $1.text.utf16.count }
            guard cost <= 2_000_000 else { return }
            retainedSplit = split
            cachedScrollPositions = panes.map { $0.scroll.contentView.bounds.origin }
            cachedConflictSelection = model.resolver?.selectedBlock
            Self.readOnlyDocuments.removeAll { $0 === self }
            Self.readOnlyDocuments.append(self)
            while Self.readOnlyDocuments.count > 4 || Self.readOnlyDocuments.reduce(0, { total, value in
                total + value.model.columns.reduce(0) { $0 + $1.text.utf16.count }
            }) > 2_000_000 { Self.readOnlyDocuments.removeFirst() }
        }
        fileprivate var panes: [Pane] = []
        fileprivate var paneCache: [String: Pane] = [:]
        var alignedTexts: [String] = []
        private var naturalLayouts: [String: (text: String, geometry: String, heights: [Double])] = [:]
        private var appliedPadding: [String: (text: String, geometry: String, before: Double, after: [Double])] = [:]
        private(set) var naturalLayoutBuildCount = 0
        private var cachedAlignmentTexts: [String] = []
        private var cachedAlignmentBaseline = -1
        private var cachedConflictMode = false
        private var cachedAlignment: ComparisonAlignment?
        private var cachedConflictText: String?
        private var cachedConflictBlocks: [ConflictDraft.Block] = []
        private var diffTexts: [String] = []
        private var cachedDiffs: [String: TextLineDiff] = [:]
        private let editWorker = ComparisonEditWorker()
        private var editTask: Task<Void, Never>?
        private var editGeneration = UUID()
        private var editRequest: ComparisonEditRequest?
        private var characterCache: [String: [Int: CharacterDiff]] = [:]
        private(set) var analyzingEdit = false
        private var searchTask: Task<Void, Never>?
        private var searchGeneration = UUID()
        private var searchTexts: [String] = []
        private var completedSearch: ComparisonSearchOptions?
        private var searchMatches: [String: [NSRange]] = [:]
        private var pendingSearchNavigation: Bool?
        private(set) var decorationBuildCount = 0
        private(set) var searchBuildCount = 0
        private(set) var searching = false
        private var syntaxCache: [String: (String, String, [SyntaxToken])] = [:]
        private(set) var alignmentBuildCount = 0
        var alignmentGeometry = ""
        var scrollSourceID: String?
        var alignmentScheduled = false
        var aligning = false
        var scrolling = false
        var updating = false
        var didScrollToInitialChange = false
        var searchIndices: [String: Int] = [:]
        var searchTotals: [String: Int] = [:]
        var navigationTexts: [String] = []
        var navigationBaseline = -1
        var navigationBands: [[Range<Int>]] = []
        private var consumedRevealRequest: UUID?
        var changeBandIndex: Int?
        var navigatingChange = false
        var lastNavigation: Int
        var lastChangeNavigation: Int
        var preferenceSignature = ""
        var changedRanges: [String: [NSRange]] = [:]
        var lineDiffs: [String: TextLineDiff] = [:]
        weak var active: NSTextView?
        init(_ model: ComparisonEditor) { self.model = model; lastNavigation = model.navigation; lastChangeNavigation = model.changeNavigation }
        deinit { editTask?.cancel(); searchTask?.cancel(); NotificationCenter.default.removeObserver(self) }

        func update(_ value: ComparisonEditor) {
            updating = true
            defer { updating = false }
            let rebuild = panes.map(\.id) != value.columns.map(\.id) || model.mergeResultBelow != value.mergeResultBelow
            if rebuild { cancelEditAnalysis() }
            let previousSearch = model.effectiveSearch
            let previousLanguage = model.languagePath
            let rulesChanged = model.comparisonRules != value.comparisonRules || model.columns.map(\.lineEnding) != value.columns.map(\.lineEnding)
            if rulesChanged { cachedAlignment = nil; diffTexts = []; cachedDiffs = [:]; navigationTexts = []; navigationBands = []; changeBandIndex = nil; alignedTexts = []; alignmentGeometry = ""; cancelEditAnalysis() }
            let paneConfigurationChanged = model.columns != value.columns || model.wrapLines != value.wrapLines || model.showLineNumbers != value.showLineNumbers
            let settings = "\(value.fontName)|\(value.fontSize)|\(value.tabWidth)|\(value.syntaxHighlight)|\(value.characterDiff)|\(value.showWhitespace)|\(value.highlightCurrentLine)|\(value.additionColor)|\(value.deletionColor)|\(value.modificationColor)|\(value.colorScheme)"
            let preferencesChanged = preferenceSignature != settings
            if preferencesChanged || rebuild { alignmentGeometry = ""; naturalLayouts = [:]; appliedPadding = [:] }
            preferenceSignature = settings
            if previousSearch != value.effectiveSearch { searchIndices = [:]; scheduleSearchStatus() }
            model = value
            value.resolver?.select = { [weak self] index in self?.selectConflict(index) }
            value.resolver?.accept = { [weak self] side, index in self?.acceptConflict(side, index: index) }
            value.editingCommands?.navigateChangeAction = { [weak self] forward in self?.navigateChange(forward: forward) }
            value.editingCommands?.takeBlockAction = { [weak self] fromLeft in self?.takeBlock(fromLeft: fromLeft) ?? false }
            value.editingCommands?.focusEditorAction = { [weak self] in
                guard let self, let pane = self.historyTarget() ?? self.panes.first(where: { $0.id == "worktree" }) ?? self.panes.first else { return }
                pane.text.window?.makeFirstResponder(pane.text); self.active = pane.text
            }
            value.editingCommands?.selectReadOnlyRangeAction = { [weak self] id, range in
                guard let self, let pane = self.panes.first(where: { $0.id == id }) else { return }
                let location = min(range.location, pane.text.string.utf16.count)
                pane.text.setSelectedRange(NSRange(location: location, length: min(range.length, pane.text.string.utf16.count - location)))
                self.didScrollToInitialChange = true
                self.scrollAll(to: pane.y(forLine: pane.line(atUTF16: location)) - 24)
                self.active = pane.text
            }
            value.editingCommands?.revealLineAction = { [weak self] id, number in
                guard let self, let pane = self.panes.first(where: { $0.id == id }) else { return }
                let line = max(0, number - pane.gutter.firstLine)
                if !pane.text.isEditable, let editable = self.historyTarget(), let sourceIndex = self.panes.firstIndex(where: { $0 === pane }), let targetIndex = self.panes.firstIndex(where: { $0 === editable }) {
                    let texts = self.paneTexts()
                    let baseline = self.model.resolver != nil ? targetIndex : 0
                    let alignment = ComparisonAlignment(texts: texts, baseline: baseline, conflictBlocks: self.model.resolver != nil ? conflictBlocks(in: texts[baseline]) : [], rules: self.model.comparisonRules, endings: self.model.columns.map(\.lineEnding))
                    if let band = alignment.bands.first(where: { $0[sourceIndex].contains(line) }) { self.revealLine(editable, line: band[targetIndex].lowerBound); return }
                }
                self.revealLine(pane, line: line)
            }
            value.editingCommands?.replaceSearchAction = { [weak self] options, replacement, all in
                guard let self, let pane = self.historyTarget() else { return comparisonSearchText("This preview is read-only.") }
                switch ComparisonSearch.replacementEdit(in: pane.text.string, options: options, replacement: replacement, all: all, selected: pane.text.selectedRange()) {
                case .failure: return comparisonSearchText("Invalid regular expression")
                case .success(let edit):
                    guard let edit else { return nil }
                    pane.text.replaceAsUndoableEdit(edit.text, range: edit.range, actionName: comparisonSearchText(all ? "Replace all" : "Replace"))
                    self.active = pane.text
                    return nil
                }
            }
            value.editingCommands?.connect(undo: { [weak self] in self?.performHistory(redo: false) }, redo: { [weak self] in self?.performHistory(redo: true) })
            if rebuild, let split {
                NotificationCenter.default.removeObserver(self)
                NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didBecomeKeyNotification, object: nil)
                NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didResignKeyNotification, object: nil)
                let focusedID = panes.first(where: { $0.text === split.window?.firstResponder })?.id
                split.subviews.forEach { $0.removeFromSuperview() }
                panes = value.columns.map { column in
                    let pane = paneCache[column.id] ?? Pane(column: column)
                    paneCache[column.id] = pane
                    pane.text.focusChanged = { [weak self, weak pane] in
                        guard let self, let pane else { return }
                        self.redrawCurrentLines()
                        if pane.text.window?.firstResponder === pane.text {
                            self.active = pane.text
                            self.reportCursor(in: pane)
                            self.scheduleCommandState()
                            self.scheduleSearchStatus()
                        }
                    }
                    pane.text.historyChanged = { [weak self] in self?.scheduleCommandState() }
                    pane.text.delegate = self
                    pane.geometryChanged = { [weak self] in self?.scheduleAlignment() }
                    pane.text.blockMenu = { [weak self, weak pane] line in
                        guard let self, let pane else { return [] }
                        return self.acceptActions(for: pane, line: line) + self.selectionActions(for: pane, line: line)
                    }
                    pane.scroll.contentView.postsBoundsChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(didScroll(_:)), name: NSView.boundsDidChangeNotification, object: pane.scroll.contentView)
                    if !value.mergeResultBelow { split.addArrangedSubview(pane) }
                    return pane
                }
                if value.mergeResultBelow {
                    split.isVertical = false
                    let sources = ComparisonSplitView(frame: NSRect(x: 0, y: 0, width: split.bounds.width, height: max(1, split.bounds.height / 2))); sources.isVertical = true; sources.dividerStyle = .thin
                    for pane in panes where pane.id != "worktree" { sources.addArrangedSubview(pane) }
                    split.addArrangedSubview(sources)
                    if let result = panes.first(where: { $0.id == "worktree" }) { split.addArrangedSubview(result) }
                } else { split.isVertical = true }
                if let focusedID, let pane = panes.first(where: { $0.id == focusedID }) {
                    split.window?.makeFirstResponder(pane.text)
                }
                (split as? ComparisonSplitView)?.resetDistribution()
            }
            var changed = preferencesChanged || rebuild || rulesChanged || previousLanguage != value.languagePath
            for (pane, column) in zip(panes, value.columns) where rebuild || preferencesChanged || paneConfigurationChanged {
                pane.title.stringValue = column.title
                pane.title.toolTip = column.title
                pane.detail.stringValue = column.detail
                pane.detail.toolTip = column.detail
                pane.preservesUndo = pane.preservesUndo || column.preservesUndo || column.isEditable
                pane.text.isEditable = column.isEditable && column.message == nil
                // Keep undo enabled during save/loading; changing this property clears native history.
                if !pane.text.allowsUndo { pane.text.allowsUndo = true }
                pane.message.stringValue = column.message ?? ""
                pane.message.isHidden = column.message == nil
                pane.scroll.isHidden = column.message != nil
                pane.wrap(value.wrapLines)
                let font = EditorPreferences.font(name: value.fontName, size: value.fontSize)
                if pane.text.font != font { pane.text.font = font }
                // Install the paragraph style before replacing the text so the
                // new storage inherits it from the typing attributes and the
                // whole-document attribute pass below can be skipped.
                let paragraph = NSMutableParagraphStyle()
                paragraph.tabStops = []
                paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(min(16, max(1, value.tabWidth)))
                pane.text.defaultParagraphStyle = paragraph
                pane.text.typingAttributes[.paragraphStyle] = paragraph
                if !FileText.matches(pane.text.string, column.text) {
                    pane.invalidateDocumentSize()
                    let selected = pane.text.selectedRange()
                    if pane.preservesUndo && pane.hasLoadedContent {
                        pane.text.replaceAsUndoableEdit(column.text)
                        active = pane.text
                    } else { pane.text.string = column.text }
                    let length = (column.text as NSString).length
                    if pane.hasLoadedContent { pane.text.setSelectedRange(NSRange(location: min(selected.location, length), length: 0)) }
                    changed = true
                }
                pane.hasLoadedContent = true
                pane.gutter.isHidden = false
                if preferencesChanged || rebuild {
                    pane.invalidateDocumentSize()
                    if let storage = pane.text.textStorage, !storageHasParagraphStyle(paragraph, in: storage) {
                        storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
                    }
                }
                pane.text.layoutManager?.showsInvisibleCharacters = value.showWhitespace
                pane.text.highlightCurrentLine = value.highlightCurrentLine
                pane.text.needsDisplay = true
                pane.gutter.additionColor = EditorPreferences.color(value.additionColor, fallback: .systemGreen)
                pane.gutter.deletionColor = EditorPreferences.color(value.deletionColor, fallback: .systemRed)
                pane.gutter.showsLineNumbers = value.showLineNumbers
                pane.gutter.firstLine = column.firstLine
                pane.gutter.setContent(column.text)
                pane.updateGutterWidth()
                pane.gutter.needsDisplay = true
                pane.needsLayout = true
            }
            if changed {
                if analyzingEdit || value.comparisonRules.boundedComparison { scheduleEditAnalysis() }
                else { characterCache = [:]; decorate() }
            }
            if !analyzingEdit, changed || previousSearch != value.effectiveSearch { requestSearch() }
            updateConflictGutters()
            scheduleAlignment()
            scheduleCommandState()
            if value.overviewMarkers != nil { refreshOverviews() }
            if lastChangeNavigation != value.changeNavigation || lastNavigation != value.navigation { alignDisplay() }
            if lastChangeNavigation != value.changeNavigation {
                didScrollToInitialChange = true
                navigateChange(forward: value.changeNavigation > lastChangeNavigation)
                lastChangeNavigation = value.changeNavigation
            }
            if lastNavigation != value.navigation {
                didScrollToInitialChange = true
                navigate(forward: value.navigation > lastNavigation)
                lastNavigation = value.navigation
            }
            if let request = value.revealRequest { scheduleReveal(request) }
            scheduleChangeNavigationState()
        }
        private func scheduleReveal(_ request: ComparisonRevealRequest) {
            guard consumedRevealRequest != request.id else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.consumedRevealRequest != request.id, self.model.revealRequest?.id == request.id,
                      let pane = self.panes.first(where: { $0.id == request.paneID }), pane.gutter.firstLine == request.firstLine else { return }
                self.consumedRevealRequest = request.id
                self.alignDisplay()
                if let range = request.range { self.model.editingCommands?.revealRange(paneID: request.paneID, range: range) }
                else if let line = request.number { self.revealLine(pane, line: max(0, line - pane.gutter.firstLine)) }
            }
        }
        private func scheduleSearchStatus() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let pane = self.historyTarget() ?? self.panes.first(where: { $0.id == "worktree" }) ?? self.panes.first else { return }
                let total = self.searchTotals[pane.id] ?? 0
                let current = self.searchIndices[pane.id].map { min($0 + 1, total) } ?? 0
                self.model.editingCommands?.updateSearch(current: current, total: total)
            }
        }
        private var commandStateScheduled = false
        func scheduleCommandState() {
            guard !commandStateScheduled else { return }
            commandStateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.commandStateScheduled = false
                let target = self.historyTarget()
                self.model.editingCommands?.update(canUndo: target?.text.editingUndoManager.canUndo == true,
                    canRedo: target?.text.editingUndoManager.canRedo == true)
            }
        }
        private func historyTarget() -> Pane? {
            let editable = panes.filter { $0.preservesUndo && $0.text.isEditable && !$0.scroll.isHidden }
            return editable.first(where: { $0.text === split?.window?.firstResponder })
                ?? editable.first(where: { $0.text === active })
                ?? editable.first(where: { $0.id == "worktree" }) ?? editable.first
        }
        private func performHistory(redo: Bool) {
            guard let target = historyTarget() else { return }
            target.text.breakUndoCoalescing()
            target.text.window?.makeFirstResponder(target.text)
            active = target.text
            let manager = target.text.editingUndoManager
            if redo { if manager.canRedo { manager.redo() } }
            else { if manager.canUndo { manager.undo() } }
            scheduleCommandState()
        }
        func selectConflict(_ index: Int) {
            guard let pane = panes.first(where: { $0.id == "worktree" }) else { return }
            alignDisplay()
            let blocks = conflictBlocks(in: pane.text.string)
            guard blocks.indices.contains(index) else { return }
            model.resolver?.selectedBlock = index
            pane.text.setSelectedRange(NSRange(location: blocks[index].range.location, length: 0))
            pane.text.scrollRangeToVisible(NSRange(location: blocks[index].range.location, length: 0))
            pane.text.window?.makeFirstResponder(pane.text)
            active = pane.text
            updateConflictGutters()
        }
        func acceptConflict(_ side: ConflictDraft.Side, index: Int) {
            guard let pane = panes.first(where: { $0.id == "worktree" }), pane.text.isEditable,
                  let replacement = ConflictDraft.replacement(accepting: side, block: index, in: pane.text.string) else { return }
            pane.text.window?.makeFirstResponder(pane.text)
            active = pane.text
            pane.text.replaceAsUndoableEdit(replacement.text, range: replacement.range, actionName: resolverText("Resolve Conflict"))
            let blocks = conflictBlocks(in: pane.text.string)
            if !blocks.isEmpty { selectConflict(min(index, blocks.count - 1)) }
            else { model.resolver?.selectedBlock = 0; updateConflictGutters() }
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            if let text = notification.object as? NSTextView, let paragraph = text.defaultParagraphStyle {
                text.typingAttributes[.paragraphStyle] = paragraph
            }
            guard !updating, let text = notification.object as? NSTextView,
                  let pane = panes.first(where: { $0.text === text }) else { return }
            reportCursor(in: pane)
            active = text
            redrawCurrentLines()
            if !navigatingChange { changeBandIndex = nil; panes.forEach { $0.text.navigationHighlightRect = nil; $0.gutter.navigationHighlightRect = nil } }
            scheduleCommandState()
            scheduleChangeNavigationState()
            if model.resolver != nil, pane.id == "worktree" {
                if !analyzingEdit, !FileText.matches(text.string, model.columns.first(where: { $0.id == pane.id })?.text),
                   panes.reduce(0, { $0 + $1.text.string.utf16.count }) > 8_192 { scheduleEditAnalysis() }
                guard !analyzingEdit, let index = ConflictDraft.blockIndex(atUTF16Offset: text.selectedRange().location, in: text.string) else { return }
                model.resolver?.selectedBlock = index
                updateConflictGutters()
            }
        }
        private func reportCursor(in pane: Pane) {
            let source = pane.text.string as NSString
            let selection = pane.text.selectedRange()
            let location = min(selection.location, source.length)
            let line = pane.line(atUTF16: location)
            let lineStart = pane.gutter.starts[min(line, pane.gutter.starts.count - 1)]
            let selected = source.substring(with: NSIntersectionRange(selection, NSRange(location: 0, length: source.length)))
            let column = source.substring(with: NSRange(location: lineStart, length: max(0, location - lineStart))).count + 1
            let status = ComparisonCursorStatus(line: line + pane.gutter.firstLine, column: column, selectedCharacters: selected.count)
            // Toolbar navigation can run inside updateNSView, where delegate
            // callbacks are deliberately suppressed. Publish its final focused
            // selection after that update completes.
            DispatchQueue.main.async { [weak self, weak pane] in
                guard let self, let pane else { return }
                if self.active === pane.text { self.model.onActivePaneChange?(pane.id) }
                self.model.onCursorChange?(status)
            }
        }
        func updateConflictGutters() {
            guard !analyzingEdit else { return }
            for pane in panes {
                pane.gutter.conflictBlocks = model.resolver != nil && pane.id == "worktree" ? conflictBlocks(in: pane.text.string) : []
                pane.gutter.selectedConflict = model.resolver?.selectedBlock ?? 0
                pane.text.conflictBlocks = pane.gutter.conflictBlocks
                pane.text.selectedConflict = pane.gutter.selectedConflict
                pane.text.needsDisplay = true
                pane.gutter.needsDisplay = true
            }
            updateActionRails()
        }
        func updateActionRails() {
            func characterRange(_ lines: Range<Int>, in pane: Pane) -> NSRange {
                let start = pane.gutter.starts[min(lines.lowerBound, pane.gutter.starts.count - 1)]
                let end = lines.upperBound < pane.gutter.starts.count ? pane.gutter.starts[lines.upperBound] : pane.text.string.utf16.count
                return NSRange(location: start, length: max(0, end - start))
            }
            for (position, pane) in panes.enumerated() {
                for (rail, neighbor, pointsRight) in [(pane.leftRail, position - 1, true), (pane.rightRail, position + 1, false)] {
                    rail.pointsRight = pointsRight
                    rail.oppositeRail = panes.indices.contains(neighbor) ? (pointsRight ? panes[neighbor].rightRail : panes[neighbor].leftRail) : nil
                    rail.color = model.resolver != nil ? .systemOrange : EditorPreferences.color(model.modificationColor, fallback: .systemOrange)
                    var entries: [ComparisonActionRail.Entry] = []
                    if pane.text.isEditable, panes.indices.contains(neighbor), !panes[neighbor].scroll.isHidden {
                        let source = panes[neighbor]
                        if model.resolver != nil, pane.id == "worktree" {
                            let side: ConflictDraft.Side? = source.id == "ours" ? .ours : source.id == "theirs" ? .theirs : nil
                            if let side {
                                let bands = currentAlignment(paneTexts(), baseline: position).bands
                                entries = conflictBlocks(in: pane.text.string).enumerated().map { index, block in
                                    let band = bands.first {
                                        $0[position].overlaps((block.startLine - 1)..<block.endLine)
                                    }
                                    return ComparisonActionRail.Entry(text: pane.text, range: block.range,
                                        sourceText: source.text, sourceRange: band.map { characterRange($0[neighbor], in: source) },
                                        sourceInsertionLine: band.flatMap { $0[neighbor].isEmpty ? $0[neighbor].lowerBound : nil },
                                        title: resolverText(side == .ours ? "Use Ours" : "Use Theirs") + " — " + resolverText("Apply to the current conflict only"),
                                        action: { [weak self] in self?.acceptConflict(side, index: index) })
                                }
                            }
                        } else if model.resolver == nil {
                            let diff = difference(source, pane)
                            entries = diff.blocks().map { block in
                                let leftLines = pointsRight ? block.sourceLines : block.targetLines
                                let rightLines = pointsRight ? block.targetLines : block.sourceLines
                                return ComparisonActionRail.Entry(text: pane.text, range: characterRange(block.targetLines, in: pane),
                                    sourceText: source.text, sourceRange: characterRange(block.sourceLines, in: source),
                                    insertionLine: block.targetLines.isEmpty ? block.targetLines.lowerBound : nil,
                                    sourceInsertionLine: block.sourceLines.isEmpty ? block.sourceLines.lowerBound : nil,
                                    tint: leftLines.isEmpty ? EditorPreferences.color(model.additionColor, fallback: .systemGreen)
                                        : rightLines.isEmpty ? EditorPreferences.color(model.deletionColor, fallback: .systemRed) : nil,
                                    title: block.sourceLines.isEmpty ? L10n.text("Delete change", table: "AdvancedDiff") : L10n.text("acceptBlock", table: "AdvancedDiff", arguments: [source.title.stringValue]),
                                    deletesContent: block.sourceLines.isEmpty,
                                    action: { [weak self, weak pane, weak source] in
                                        guard let self, let pane, let source, pane.text.isEditable else { return }
                                        let current = self.difference(source, pane)
                                        guard current.blocks().contains(block) else { return }
                                        let value = TextLineDiff.accepting(block, source: source.text.string, target: pane.text.string)
                                        pane.text.window?.makeFirstResponder(pane.text)
                                        self.active = pane.text
                                        pane.text.replaceAsUndoableEdit(value)
                                        self.updateActionRails()
                                    })
                            }
                        }
                    }
                    rail.setEntries(entries)
                    // Reserve the slot for the pane relationship, including while
                    // saving and after the last change is accepted. Draft content
                    // must never change the text container's horizontal geometry.
                    let hasSource = panes.indices.contains(neighbor) && !panes[neighbor].scroll.isHidden
                    let acceptsSource = model.resolver == nil || (pane.id == "worktree" && hasSource && ["ours", "theirs"].contains(panes[neighbor].id))
                    let shared = model.resolver == nil && hasSource && panes[neighbor].preservesUndo
                    let width = pane.preservesUndo && hasSource && acceptsSource ? ComparisonEditorMetrics.actionRailWidth / (shared ? 2 : 1) : CGFloat(0)
                    let constraint = pointsRight ? pane.leftRailWidth! : pane.rightRailWidth!
                    if constraint.constant != width { constraint.constant = width; pane.needsLayout = true }
                }
            }
        }
        func undoManager(for view: NSTextView) -> UndoManager? { (view as? ComparisonTextView)?.editingUndoManager }
        func textDidBeginEditing(_ notification: Notification) { active = notification.object as? NSTextView; scheduleCommandState() }
        func textDidChange(_ notification: Notification) {
            guard !updating, let text = notification.object as? NSTextView, let pane = panes.first(where: { $0.text === text }) else { return }
            active = text
            pane.invalidateDocumentSize()
            pane.gutter.setContent(text.string)
            pane.updateGutterWidth()
            pane.gutter.needsDisplay = true
            // Drafts/undo update immediately. Full-document analysis must never
            // execute in AppKit's synchronous typing notification for large files.
            if panes.reduce(0, { $0 + $1.text.string.utf16.count }) > 8_192 {
                scheduleEditAnalysis()
            } else {
                cancelEditAnalysis(); characterCache = [:]
                panes.forEach { $0.leftRail.isHidden = false; $0.rightRail.isHidden = false }
                decorate(); requestSearch(); updateConflictGutters(); scheduleAlignment()
            }
            model.onEdit(pane.id, text.string)
            scheduleCommandState()
        }
        private func cancelEditAnalysis() {
            editTask?.cancel(); editTask = nil; editGeneration = UUID()
            editRequest = nil; analyzingEdit = false
        }
        private func scheduleEditAnalysis() {
            let request = ComparisonEditRequest(ids: panes.map(\.id), texts: paneTexts(), language: model.languagePath,
                syntax: model.syntaxHighlight, characters: model.characterDiff, conflict: model.resolver != nil, rules: model.comparisonRules, endings: model.columns.map(\.lineEnding))
            guard !request.ids.isEmpty, !analyzingEdit || editRequest != request else { return }
            editTask?.cancel(); searchTask?.cancel()
            let generation = UUID(); editGeneration = generation; editRequest = request; analyzingEdit = true
            for pane in panes {
                pane.leftRail.isHidden = true; pane.rightRail.isHidden = true
                pane.text.conflictBlocks = []; pane.gutter.conflictBlocks = []
                pane.text.navigationHighlightRect = nil; pane.gutter.navigationHighlightRect = nil
            }
            let worker = editWorker
            editTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(150))
                    let result = try await worker.prepare(request)
                    guard !Task.isCancelled, let self, self.editGeneration == generation else { return }
                    self.diffTexts = request.texts; self.cachedDiffs = result.diffs
                    self.cachedAlignmentTexts = request.texts; self.cachedAlignmentBaseline = request.baseline
                    self.cachedConflictMode = request.conflict; self.cachedAlignment = result.alignment
                    self.navigationTexts = request.texts; self.navigationBaseline = request.baseline
                    self.navigationBands = result.navigation; self.changeBandIndex = nil
                    self.alignmentBuildCount += 1
                    self.characterCache = result.characters
                    if request.conflict {
                        self.cachedConflictText = request.texts[request.baseline]; self.cachedConflictBlocks = result.conflicts
                    }
                    for index in request.ids.indices {
                        self.syntaxCache[request.ids[index]] = (request.texts[index], request.language, result.tokens[index])
                    }
                    self.analyzingEdit = false; self.editTask = nil
                    self.panes.forEach { $0.leftRail.isHidden = false; $0.rightRail.isHidden = false }
                    self.decorate(); self.requestSearch(); self.updateConflictGutters(); self.scheduleAlignment(); self.scheduleChangeNavigationState()
                } catch { /* A newer draft supersedes this analysis. */ }
            }
        }
        func scheduleAlignment() {
            guard !alignmentScheduled, !aligning else { return }
            alignmentScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.alignmentScheduled = false
                guard self.split?.window != nil else { return }
                self.alignDisplay()
            }
        }
        /// The unpadded paragraph style alignment measurement assumes.
        private func unpaddedParagraphStyle(for pane: Pane) -> NSMutableParagraphStyle {
            let paragraph = (pane.text.defaultParagraphStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            paragraph.paragraphSpacing = 0; paragraph.paragraphSpacingBefore = 0
            return paragraph
        }
        /// Re-applying an identical paragraph style over the whole document
        /// still invalidates TextKit layout, forcing a full re-layout of a
        /// large file. Skip the attribute write when storage already carries
        /// exactly the desired style in every run (the cold-open case, where
        /// no alignment padding has ever been applied).
        private func storageHasParagraphStyle(_ desired: NSParagraphStyle, in storage: NSTextStorage) -> Bool {
            guard storage.length > 0 else { return true }
            var matches = true
            storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length), options: []) { value, _, stop in
                if (value as? NSParagraphStyle) != desired { matches = false; stop.pointee = true }
            }
            return matches
        }
        private func conflictBlocks(in text: String) -> [ConflictDraft.Block] {
            var text = text
            text.makeContiguousUTF8()
            if !FileText.matches(cachedConflictText, text) {
                cachedConflictText = text
                cachedConflictBlocks = ConflictDraft.blocks(in: text)
            }
            return cachedConflictBlocks
        }
        private func restoreCachedViewport() {
            guard retainedSplit == nil, split?.window != nil, let positions = cachedScrollPositions else { return }
            cachedScrollPositions = nil
            if let index = cachedConflictSelection, model.resolver?.selectedBlock != index {
                model.resolver?.selectedBlock = index
                updateConflictGutters()
            }
            cachedConflictSelection = nil
            for (pane, origin) in zip(panes, positions) {
                pane.fitDocument()
                pane.scroll.contentView.scroll(to: origin)
                pane.scroll.reflectScrolledClipView(pane.scroll.contentView)
            }
        }
        private func currentAlignment(_ texts: [String], baseline: Int) -> ComparisonAlignment {
            if cachedAlignment == nil || !FileText.matches(texts, cachedAlignmentTexts) || baseline != cachedAlignmentBaseline || cachedConflictMode != (model.resolver != nil) {
                cachedAlignmentTexts = texts; cachedAlignmentBaseline = baseline; cachedConflictMode = model.resolver != nil
                // Reuse the coordinator's diff cache instead of letting the
                // alignment recompute every baseline diff (including the
                // baseline against itself) from scratch. Callers always pass
                // paneTexts(), so indices line up with panes/columns; fall
                // back to the self-contained initializer if they ever don't.
                let diffs: [TextLineDiff]? = texts.count == panes.count && texts.indices.contains(baseline)
                    ? texts.indices.map { index in
                        index == baseline ? TextLineDiff.identity(lineCount: paneLineCount(index))
                            : difference(sourceIndex: baseline, targetIndex: index, texts: texts)
                      }
                    : nil
                cachedAlignment = ComparisonAlignment(texts: texts, baseline: baseline, conflictBlocks: model.resolver != nil ? conflictBlocks(in: texts[baseline]) : [], diffs: diffs, rules: model.comparisonRules, endings: model.columns.map(\.lineEnding))
                alignmentBuildCount += 1
            }
            return cachedAlignment!
        }
        private func paneLineCount(_ index: Int) -> Int {
            panes.indices.contains(index) ? panes[index].gutter.starts.count : 1
        }
        private func comparisonText(_ pane: Pane) -> String {
            model.comparisonRules.textKey(pane.text.string, ending: model.columns.first(where: { $0.id == pane.id })?.lineEnding ?? .lf)
        }
        private func paneTexts() -> [String] {
            panes.map {
                var text = $0.text.string
                // Avoid canonical Unicode comparison through NSTextStorage's mutable NSString bridge.
                text.makeContiguousUTF8()
                return text
            }
        }
        private func difference(_ source: Pane, _ target: Pane) -> TextLineDiff {
            let texts = paneTexts()
            if !FileText.matches(diffTexts, texts) { diffTexts = texts; cachedDiffs = [:] }
            let key = source.id + "→" + target.id
            if let cached = cachedDiffs[key] { return cached }
            let diff = TextLineDiff(source: comparisonText(source), target: comparisonText(target), rules: model.comparisonRules)
            cachedDiffs[key] = diff; return diff
        }
        /// Same cache as `difference(_:_:)`, for callers that already hold the
        /// pane texts: avoids re-copying every pane out of TextKit (and
        /// re-comparing the copies) once per diff on the cold path.
        private func difference(sourceIndex: Int, targetIndex: Int, texts: [String]) -> TextLineDiff {
            if !FileText.matches(diffTexts, texts) { diffTexts = texts; cachedDiffs = [:] }
            let key = panes[sourceIndex].id + "→" + panes[targetIndex].id
            if let cached = cachedDiffs[key] { return cached }
            let endings = model.columns.map(\.lineEnding)
            let diff = TextLineDiff(
                source: model.comparisonRules.textKey(texts[sourceIndex], ending: endings.indices.contains(sourceIndex) ? endings[sourceIndex] : .lf),
                target: model.comparisonRules.textKey(texts[targetIndex], ending: endings.indices.contains(targetIndex) ? endings[targetIndex] : .lf),
                rules: model.comparisonRules)
            cachedDiffs[key] = diff; return diff
        }
        func geometrySignature() -> String {
            panes.map { pane in
                "\(pane.id)|\(pane.scroll.contentView.bounds.width)|\(pane.text.textContainer?.containerSize.width ?? 0)|\(pane.leftRailWidth.constant)|\(pane.rightRailWidth.constant)"
            }.joined(separator: ";") + "|\(model.fontName)|\(model.fontSize)|\(model.tabWidth)|\(model.wrapLines)|\(model.resolver != nil)"
        }
        func alignDisplay() {
            guard !analyzingEdit, !aligning, !panes.isEmpty, panes.allSatisfy({ !$0.scroll.isUpdatingGeometry && ($0.scroll.isHidden || $0.scroll.contentView.bounds.width > ComparisonEditorMetrics.minimumTextViewportWidth) }) else { return }
            let origins = panes.map { $0.scroll.contentView.bounds.origin }
            let sourceIndex = panes.firstIndex(where: { $0.id == scrollSourceID }) ?? panes.firstIndex(where: { $0.text === active }) ?? 0
            let sharedY = origins[sourceIndex].y
            aligning = true
            defer {
                restoreCachedViewport()
                aligning = false
                if geometrySignature() != alignmentGeometry { scheduleAlignment() }
                else { scrollToInitialChangeIfReady() }
            }
            // Apply rail/gutter constraints before measuring wrapped line fragments.
            split?.layoutSubtreeIfNeeded()
            panes.forEach { $0.prepareTextGeometry() }
            let texts = paneTexts()
            let geometry = geometrySignature()
            guard !FileText.matches(texts, alignedTexts) || geometry != alignmentGeometry else { return }
            alignedTexts = texts
            alignmentGeometry = geometry
            let baseline = model.resolver != nil ? (panes.firstIndex(where: { $0.id == "worktree" }) ?? 0) : 0
            let alignment = currentAlignment(texts, baseline: baseline)
            var naturalLayoutsMeasured: Set<String> = []
            let heights = panes.enumerated().map { index, pane -> [Double] in
                let naturalGeometry = "\(model.wrapLines)|\(model.fontName)|\(model.fontSize)|\(model.tabWidth)|" + (model.wrapLines ? String(describing: pane.text.textContainer?.containerSize.width) : "unwrapped")
                if let cached = naturalLayouts[pane.id], FileText.matches(cached.text, texts[index]), cached.geometry == naturalGeometry { return cached.heights }
                let font = pane.text.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
                let fallback = Double(pane.text.layoutManager?.defaultLineHeight(for: font) ?? font.pointSize)
                let measured: [Double]
                if !model.wrapLines {
                    // Unwrapped logical lines have one font height. No full-document
                    // natural-layout pass is needed before applying alignment spacers.
                    measured = Array(repeating: fallback, count: pane.gutter.starts.count)
                } else if let storage = pane.text.textStorage, let layout = pane.text.layoutManager, let container = pane.text.textContainer {
                    // Only rewrite the paragraph style when alignment padding
                    // (or anything else) actually changed it. On cold open the
                    // storage already carries the unpadded style and TextKit
                    // has laid the document out for sizing, so ensureLayout
                    // below is a no-op instead of a second full layout.
                    let paragraph = unpaddedParagraphStyle(for: pane)
                    if !storageHasParagraphStyle(paragraph, in: storage) {
                        storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
                    }
                    pane.text.textContainerInset.height = ComparisonEditorMetrics.textInset.height
                    layout.ensureLayout(for: container)
                    naturalLayoutsMeasured.insert(pane.id)
                    let tops = pane.gutter.starts.indices.map { pane.y(forLine: $0) }
                    let documentBottom = layout.usedRect(for: container).maxY + ComparisonEditorMetrics.textInset.height
                    measured = tops.indices.map { line in
                        let bottom = line + 1 < tops.count ? tops[line + 1] : documentBottom
                        return max(fallback, Double(bottom - tops[line]))
                    }
                } else { measured = Array(repeating: fallback, count: pane.gutter.starts.count) }
                naturalLayoutBuildCount += 1
                naturalLayouts[pane.id] = (texts[index], naturalGeometry, measured)
                return measured
            }
            let padding = alignment.padding(lineHeights: heights)
            var sharedHeight: CGFloat = 2 * ComparisonEditorMetrics.textInset.height
            for index in panes.indices {
                let naturalHeight = heights[index].reduce(0.0, +)
                let trailingPadding = padding.after[index].reduce(0.0, +)
                let documentHeight = CGFloat(naturalHeight + trailingPadding + 2.0 * padding.before[index]) + 2 * ComparisonEditorMetrics.textInset.height
                sharedHeight = max(sharedHeight, documentHeight)
            }
            for (index, pane) in panes.enumerated() {
                guard let storage = pane.text.textStorage else { continue }
                if let applied = appliedPadding[pane.id], FileText.matches(applied.text, texts[index]), applied.geometry == geometry,
                   applied.before == padding.before[index], applied.after == padding.after[index] {
                    pane.alignedHeight = sharedHeight; pane.fitDocument(); continue
                }
                pane.invalidateDocumentSize()
                let hasPadding = padding.after[index].contains(where: { $0 > 0 })
                // Resetting to the unpadded style is only needed when storage
                // does not already carry it (previous padding, stale edits).
                // When neither that nor new padding applies, leave storage and
                // its valid layout untouched.
                let paragraph = unpaddedParagraphStyle(for: pane)
                let needsReset = !naturalLayoutsMeasured.contains(pane.id) && !storageHasParagraphStyle(paragraph, in: storage)
                if needsReset || hasPadding {
                    storage.beginEditing()
                    if needsReset {
                        storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
                    }
                    for line in pane.gutter.starts.indices where padding.after[index][line] > 0 {
                        let start = pane.gutter.starts[line]
                        let end = line + 1 < pane.gutter.starts.count ? pane.gutter.starts[line + 1] : storage.length
                        guard end > start else { continue }
                        let padded = (pane.text.defaultParagraphStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                        padded.paragraphSpacing = padding.after[index][line]
                        storage.addAttribute(.paragraphStyle, value: padded, range: NSRange(location: start, length: end - start))
                    }
                    storage.endEditing()
                }
                pane.text.textContainerInset.height = ComparisonEditorMetrics.textInset.height + padding.before[index]
                if needsReset || hasPadding {
                    if let container = pane.text.textContainer { pane.text.layoutManager?.ensureLayout(for: container) }
                }
                appliedPadding[pane.id] = (texts[index], geometry, padding.before[index], padding.after[index])
                pane.alignedHeight = sharedHeight
                pane.fitDocument()
                pane.gutter.needsDisplay = true
                pane.text.needsDisplay = true
            }
            refreshOverviews()
            // TextKit may shrink the document while measuring its unpadded layout. Restore
            // the viewport only after every pane has its final aligned document geometry.
            for (index, pane) in panes.enumerated() {
                let clip = pane.scroll.contentView
                let y = model.synchronizeScroll ? sharedY : origins[index].y
                clip.scroll(to: NSPoint(x: origins[index].x, y: min(max(0, y), max(0, pane.text.bounds.height - clip.bounds.height))))
                pane.scroll.reflectScrolledClipView(clip)
            }
            panes.forEach { $0.leftRail.refresh(); $0.rightRail.refresh() }
        }
        /// Runs only after TextKit and every pane have their final shared geometry.
        /// Inspect the first actual range directly; next-change navigation intentionally
        /// skips the current caret and therefore cannot implement initial positioning.
        private func scrollToInitialChangeIfReady() {
            guard model.scrollsToFirstChangeOnOpen, !didScrollToInitialChange,
                  split?.window != nil, !panes.isEmpty,
                  panes.allSatisfy({ $0.scroll.isHidden || ($0.scroll.contentView.bounds.width > 0 && $0.scroll.contentView.bounds.height > 0) }) else { return }
            didScrollToInitialChange = true
            let candidates = panes.filter { !$0.scroll.isHidden }.compactMap { pane -> (Pane, NSRange, CGFloat)? in
                guard let range = changedRanges[pane.id]?.min(by: { $0.location < $1.location }) else { return nil }
                let line = pane.line(atUTF16: range.location)
                return (pane, range, pane.y(forLine: line))
            }
            guard let first = candidates.min(by: { $0.2 < $1.2 }) else { return }
            // Keep a small amount of context and scroll all columns to the same
            // aligned row even when subsequent scrolling is independent.
            let y = max(0, first.2 - 24)
            scrolling = true
            for pane in panes where !pane.scroll.isHidden {
                let clip = pane.scroll.contentView
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(y, max(0, pane.text.bounds.height - clip.bounds.height))))
                pane.scroll.reflectScrolledClipView(clip)
            }
            scrolling = false
            first.0.text.setSelectedRange(NSRange(location: first.1.location, length: 0))
            active = first.0.text
            scheduleChangeNavigationState()
            scrollSourceID = first.0.id
        }
        @objc func didScroll(_ notification: Notification) {
            guard !aligning, !updating, !scrolling, let clip = notification.object as? NSClipView else { return }
            defer { panes.forEach { $0.gutter.needsDisplay = true; $0.leftRail.refresh(); $0.rightRail.refresh() } }
            guard let source = panes.first(where: { $0.scroll.contentView === clip }) else { return }
            guard !source.scroll.isUpdatingGeometry else { return }
            scrollSourceID = source.id
            let origin = clip.constrainBoundsRect(clip.bounds).origin
            guard model.synchronizeScroll || !model.wrapLines else { return }
            scrolling = true
            defer { scrolling = false }
            for pane in panes where pane !== source {
                let target = pane.scroll.contentView
                let y = model.synchronizeScroll ? origin.y : target.bounds.minY
                let x = model.wrapLines ? target.bounds.minX : min(origin.x, max(0, pane.text.bounds.width - target.bounds.width))
                target.scroll(to: NSPoint(x: x, y: min(y, max(0, pane.text.bounds.height - target.bounds.height))))
                pane.scroll.reflectScrolledClipView(target)
            }
        }
        func takeBlock(fromLeft: Bool) -> Bool {
            guard !analyzingEdit else { return false }
            guard let target = historyTarget(), target.text.isEditable,
                  let targetIndex = panes.firstIndex(where: { $0 === target }) else { return false }
            let candidates = panes.enumerated().filter { $0.offset != targetIndex && !$0.element.scroll.isHidden }
            let source = fromLeft ? candidates.last(where: { $0.offset < targetIndex })?.element : candidates.first(where: { $0.offset > targetIndex })?.element
            guard let source else { return false }
            if model.resolver != nil {
                guard let index = model.resolver?.selectedBlock,
                      conflictBlocks(in: target.text.string).indices.contains(index), ["ours", "theirs"].contains(source.id) else { return false }
                acceptConflict(source.id == "ours" ? .ours : .theirs, index: index)
                return true
            }
            let line = target.line(atUTF16: target.text.selectedRange().location)
            let title = L10n.text("acceptBlock", table: "AdvancedDiff", arguments: [source.title.stringValue])
            guard let action = acceptActions(for: target, line: line).first(where: { $0.0 == title }) else { return false }
            action.1(); return true
        }
        fileprivate func selectionActions(for target: Pane, line: Int) -> [(String, () -> Void)] {
            var actions: [(String, () -> Void)] = []
            var selection = target.text.selectedRange()
            if selection.length == 0, target.line(atUTF16: selection.location) != line { selection.location = target.gutter.starts[min(line, target.gutter.starts.count - 1)] }
            if target.text.isEditable {
                for source in panes where source !== target {
                    for (key, kind) in [("applyLine", ComparisonTransfer.Granularity.line), ("applySelection", .selection), ("applyInner", .innerLine)] {
                        guard let edit = ComparisonTransfer.edit(source: source.text.string, target: target.text.string, selection: selection, granularity: kind, rules: model.comparisonRules) else { continue }
                        let original = target.text.string, sourceText = source.text.string
                        actions.append((comparisonParityText(key) + " — " + source.title.stringValue, { [weak target, weak source] in
                            guard let target, let source, FileText.matches(target.text.string, original), FileText.matches(source.text.string, sourceText) else { return }
                            target.text.replaceAsUndoableEdit(edit.replacement, range: edit.range)
                        }))
                    }
                }
            }
            if let stage = model.onStageEdit, ["worktree", "index"].contains(target.id) {
                for (key, kind) in [("stageLine", ComparisonTransfer.Granularity.line), ("stageSelection", .selection), ("stageInner", .innerLine)] {
                    actions.append((comparisonParityText(target.id == "index" ? "un" + key : key), { stage(target.id, selection, kind, target.id == "index") }))
                }
            }
            return actions
        }
        fileprivate func acceptActions(for target: Pane, line: Int) -> [(String, () -> Void)] {
            guard target.text.isEditable else { return [] }
            if model.resolver != nil, target.id == "worktree" {
                let blocks = conflictBlocks(in: target.text.string)
                if let index = blocks.firstIndex(where: { ($0.startLine - 1)..<$0.endLine ~= line }) {
                    var choices: [(String, ConflictDraft.Side)] = [("Use Ours", .ours), ("Use Theirs", .theirs), ("Ours → Theirs", .oursThenTheirs), ("Theirs → Ours", .theirsThenOurs)]
                    if blocks[index].base != nil { choices.append(("Use Base", .base)) }
                    let targetText = target.text.string
                    return choices.map { title, side in (resolverText(title), { [weak self, weak target] in
                        guard let target, target.text.isEditable, FileText.matches(target.text.string, targetText) else { return }
                        self?.acceptConflict(side, index: index)
                    }) }
                }
                return []
            }
            return panes.filter { $0 !== target && !$0.scroll.isHidden }.compactMap { source in
                let diff = difference(source, target)
                guard let block = diff.blocks().first(where: { $0.targetLines.contains(line) || ($0.targetLines.isEmpty && ($0.targetLines.lowerBound == line || $0.targetLines.lowerBound == line + 1)) }) else { return nil }
                let title = L10n.text("acceptBlock", table: "AdvancedDiff", arguments: [source.title.stringValue])
                let sourceText = source.text.string, targetText = target.text.string
                return (title, { [weak target, weak source] in
                    guard let target, let source, target.text.isEditable,
                          FileText.matches(source.text.string, sourceText), FileText.matches(target.text.string, targetText) else { return }
                    let value = TextLineDiff.accepting(block, source: sourceText, target: targetText)
                    target.text.window?.makeFirstResponder(target.text)
                    target.text.replaceAsUndoableEdit(value)
                })
            }
        }
        func decorate() {
            guard let baseline = panes.first else { return }
            decorationBuildCount += 1
            panes.forEach { $0.text.missingLineAnchors = [:] }
            lineDiffs = [:]
            var lineChanges: [String: Set<Int>] = [:]
            var lineColors: [String: [Int: NSColor]] = [:]
            func recordColors(_ diff: TextLineDiff, source: Pane, target: Pane) {
                for block in diff.blocks() {
                    if model.resolver == nil, block.sourceLines.isEmpty { source.text.missingLineAnchors[block.sourceLines.lowerBound] = EditorPreferences.color(model.additionColor, fallback: .systemGreen) }
                    if model.resolver == nil, block.targetLines.isEmpty { target.text.missingLineAnchors[block.targetLines.lowerBound] = EditorPreferences.color(model.deletionColor, fallback: .systemRed) }
                    let sourceColor = EditorPreferences.color(block.targetLines.isEmpty ? model.deletionColor : model.modificationColor, fallback: block.targetLines.isEmpty ? .systemRed : .systemOrange)
                    let targetColor = EditorPreferences.color(block.sourceLines.isEmpty ? model.additionColor : model.modificationColor, fallback: block.sourceLines.isEmpty ? .systemGreen : .systemOrange)
                    for line in block.sourceLines { lineColors[source.id, default: [:]][line] = sourceColor }
                    for line in block.targetLines { lineColors[target.id, default: [:]][line] = targetColor }
                }
            }
            let texts = paneTexts()
            for (index, pane) in panes.enumerated().dropFirst() {
                let diff = difference(sourceIndex: 0, targetIndex: index, texts: texts)
                lineDiffs[pane.id] = diff
                lineChanges[baseline.id, default: []].formUnion(diff.sourceChangedLines)
                lineChanges[pane.id] = diff.targetChangedLines
                recordColors(diff, source: baseline, target: pane)
            }
            var signs: [String: [Int: Bool]] = [:]
            for pane in panes {
                for line in lineChanges[pane.id] ?? [] {
                    signs[pane.id, default: [:]][line] = pane !== baseline
                }
            }
            for index in panes.indices.dropFirst() {
                let source = panes[index - 1], target = panes[index]
                let diff = difference(sourceIndex: index - 1, targetIndex: index, texts: texts)
                recordColors(diff, source: source, target: target)
                for line in diff.sourceChangedLines { signs[source.id, default: [:]][line] = false }
                for line in diff.targetChangedLines { signs[target.id, default: [:]][line] = true }
            }
            if model.resolver != nil, let resultIndex = panes.firstIndex(where: { $0.id == "worktree" }) {
                let result = panes[resultIndex]
                let blocks = conflictBlocks(in: texts[resultIndex])
                let alignment = currentAlignment(texts, baseline: resultIndex)
                for band in alignment.bands where blocks.contains(where: { (($0.startLine - 1)..<$0.endLine).overlaps(band[resultIndex]) }) {
                    for (index, pane) in panes.enumerated() {
                        if pane.id == "ours" || pane.id == "theirs" {
                            for line in band[index] { signs[pane.id, default: [:]][line] = pane.id == "theirs" }
                        }
                    }
                }
                for block in blocks {
                    for line in (block.startLine - 1)..<block.endLine { signs[result.id]?[line] = nil }
                    for (section, value) in ConflictVisualStyle.sections(block, in: result.text.string).enumerated() {
                        let range = value.0
                        let addition = section == 1
                        for (line, start) in result.gutter.starts.enumerated() where NSLocationInRange(start, range) {
                            signs[result.id, default: [:]][line] = addition
                        }
                    }
                }
            }
            // Logical line text from the gutter's line starts, without
            // splitting a whole large document for a few changed lines.
            func lineText(_ pane: Pane, _ line: Int) -> String {
                let content = pane.text.string as NSString
                let start = pane.gutter.starts[min(max(0, line), pane.gutter.starts.count - 1)]
                let end = line + 1 < pane.gutter.starts.count ? pane.gutter.starts[line + 1] - 1 : content.length
                return content.substring(with: NSRange(location: start, length: max(0, min(end, content.length) - start)))
            }
            for (paneIndex, pane) in panes.enumerated() {
                pane.gutter.lineSigns = signs[pane.id] ?? [:]
                guard let layout = pane.text.layoutManager else { continue }
                let content = pane.text.string as NSString
                let dark = model.colorScheme == .dark
                let whole = NSRange(location: 0, length: content.length)
                layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole)
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
                let tokens: [SyntaxToken]
                if !model.syntaxHighlight { tokens = [] }
                else if let cached = syntaxCache[pane.id], FileText.matches(cached.0, pane.text.string), cached.1 == model.languagePath { tokens = cached.2 }
                else { tokens = SyntaxHighlighter.tokens(in: pane.text.string, path: model.languagePath); syntaxCache[pane.id] = (pane.text.string, model.languagePath, tokens) }
                for token in tokens {
                    let color: NSColor
                    switch token.kind { case .keyword: color = .systemPurple; case .string: color = .systemRed; case .comment: color = .secondaryLabelColor; case .number: color = .systemBlue }
                    layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: token.range)
                }
                let conflictBlocks = pane.id == "worktree" ? conflictBlocks(in: texts[paneIndex]) : []
                let conflictLines = Set(conflictBlocks.flatMap { ($0.startLine - 1)..<$0.endLine })
                let conflictColor = EditorPreferences.color(model.deletionColor, fallback: .systemRed)
                let changedLines = (lineChanges[pane.id] ?? []).union(conflictLines).union(pane.gutter.lineSigns.keys)
                pane.gutter.lineBackgrounds = [:]
                pane.gutter.changedLines = changedLines
                pane.gutter.needsDisplay = true
                var changes: [NSRange] = []
                var backgrounds: [Int: NSColor] = [:]
                // Same offsets/lengths as splitting on "\n": each line spans
                // to the next line start (including its newline), the last
                // line to the end of the document.
                for (index, offset) in pane.gutter.starts.enumerated() {
                    let displayedLength = (index + 1 < pane.gutter.starts.count ? pane.gutter.starts[index + 1] : content.length) - offset
                    if changedLines.contains(index) {
                        if let last = changes.last, NSMaxRange(last) == offset {
                            changes[changes.count - 1].length += displayedLength
                        } else { changes.append(NSRange(location: offset, length: displayedLength)) }
                        if displayedLength > 0 && !(model.resolver != nil && pane.id == "worktree" && conflictLines.contains(index)) {
                            var color = conflictLines.contains(index) ? conflictColor : (lineColors[pane.id]?[index] ?? EditorPreferences.color(model.modificationColor, fallback: .systemOrange))
                            if lineColors[pane.id]?[index] == nil, (model.resolver == nil || pane.id != "worktree"), let addition = pane.gutter.lineSigns[index] {
                                color = EditorPreferences.color(addition ? model.additionColor : model.deletionColor, fallback: addition ? .systemGreen : .systemRed)
                            }
                            pane.gutter.lineBackgrounds[index] = DiffVisualStyle.lineBackground(color, dark: dark)
                            backgrounds[offset] = DiffVisualStyle.lineBackground(color, dark: dark)
                        }
                    }
                }
                pane.text.lineBackgrounds = backgrounds
                if let diff = lineDiffs[pane.id] {
                    for removedLine in diff.sourceChangedLines {
                        let targetLine = diff.sourceToTarget[removedLine]
                        let location = pane.gutter.starts[min(targetLine, pane.gutter.starts.count - 1)]
                        if !changes.contains(where: { NSLocationInRange(location, $0) || $0.location == location }) {
                            changes.append(NSRange(location: location, length: 0))
                        }
                    }
                }
                if model.characterDiff, let diff = lineDiffs[pane.id] {
                    for block in diff.blocks() {
                        for (a, b) in zip(block.sourceLines, block.targetLines) {
                            let chars = characterCache[pane.id]?[b] ?? CharacterDiff(source: lineText(baseline, a), target: lineText(pane, b))
                            for range in chars.target where range.length > 0 {
                                let characterRange = NSRange(location: pane.gutter.starts[b] + range.location, length: range.length)
                                var color = EditorPreferences.color(model.modificationColor, fallback: .systemOrange)
                                if (model.resolver == nil || pane.id != "worktree"), let addition = pane.gutter.lineSigns[b] {
                                    color = EditorPreferences.color(addition ? model.additionColor : model.deletionColor, fallback: addition ? .systemGreen : .systemRed)
                                }
                                if model.resolver != nil, pane.id == "worktree", conflictLines.contains(b) {
                                    color = conflictBlocks.flatMap { ConflictVisualStyle.sections($0, in: pane.text.string) }
                                        .first(where: { NSLocationInRange(characterRange.location, $0.0) })?.1 ?? .systemOrange
                                } else if conflictLines.contains(b) { color = conflictColor }
                                layout.addTemporaryAttribute(.backgroundColor, value: DiffVisualStyle.characterBackground(color, dark: dark), forCharacterRange: characterRange)
                            }
                            if let sourceLayout = baseline.text.layoutManager {
                                for range in chars.source where range.length > 0 {
                                    let sourceColor: NSColor
                                    if (model.resolver == nil || baseline.id != "worktree"), let addition = baseline.gutter.lineSigns[a] {
                                        sourceColor = EditorPreferences.color(addition ? model.additionColor : model.deletionColor, fallback: addition ? .systemGreen : .systemRed)
                                    } else { sourceColor = EditorPreferences.color(model.modificationColor, fallback: .systemOrange) }
                                    sourceLayout.addTemporaryAttribute(.backgroundColor, value: DiffVisualStyle.characterBackground(sourceColor, dark: dark), forCharacterRange: NSRange(location: baseline.gutter.starts[a] + range.location, length: range.length))
                                }
                            }
                        }
                    }
                }
                changedRanges[pane.id] = changes.sorted { $0.location < $1.location }
                pane.scroll.invalidateChangeBackgrounds()
            }
        }
        var focusedText: NSTextView? {
            guard let responder = split?.window?.firstResponder as? NSTextView, panes.contains(where: { $0.text === responder }) else { return nil }
            return responder
        }
        @objc private func windowFocusChanged(_ notification: Notification) { redrawCurrentLines() }
        private func redrawCurrentLines() {
            for pane in panes { pane.text.needsDisplay = true; pane.gutter.needsDisplay = true }
        }
        private func scrollAll(to y: CGFloat) {
            scrolling = true
            defer { scrolling = false }
            for pane in panes where !pane.scroll.isHidden {
                let clip = pane.scroll.contentView
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, y), max(0, pane.text.bounds.height - clip.bounds.height))))
                pane.scroll.reflectScrolledClipView(clip)
                pane.gutter.needsDisplay = true; pane.leftRail.refresh(); pane.rightRail.refresh()
            }
        }
        private func revealLine(_ pane: Pane, line: Int) {
            let line = min(line, pane.gutter.starts.count - 1)
            pane.text.setSelectedRange(NSRange(location: pane.gutter.starts[line], length: 0))
            scrollAll(to: max(0, pane.y(forLine: line) - 24))
            pane.text.window?.makeFirstResponder(pane.text); active = pane.text
            reportCursor(in: pane)
        }
        /// Baseline diffs for change navigation, from the same cache the
        /// alignment uses, so navigation never recomputes them.
        private func navigationDiffs(texts: [String], baseline: Int) -> [Int: TextLineDiff] {
            guard texts.count == panes.count, texts.indices.contains(baseline) else { return [:] }
            return Dictionary(uniqueKeysWithValues: texts.indices.filter { $0 != baseline }.map {
                ($0, difference(sourceIndex: baseline, targetIndex: $0, texts: texts))
            })
        }
        private func refreshOverviews() {
            guard !panes.isEmpty else { return }
            let texts = paneTexts()
            let baseline = model.resolver != nil ? panes.firstIndex(where: { $0.id == "worktree" }) ?? 0 : 0
            if !FileText.matches(texts, navigationTexts) || baseline != navigationBaseline {
                navigationTexts = texts; navigationBaseline = baseline
                navigationBands = ComparisonChangeNavigation(texts: texts, baseline: baseline, conflicts: model.resolver != nil ? conflictBlocks(in: texts[baseline]) : [], cachedAlignment: currentAlignment(texts, baseline: baseline), diffs: navigationDiffs(texts: texts, baseline: baseline), rules: model.comparisonRules, endings: model.columns.map(\.lineEnding)).bands
                changeBandIndex = nil
            }
            scheduleChangeNavigationState()
            let height = Double(max(1, panes.map { $0.text.bounds.height }.max() ?? 1))
            let markers = model.overviewMarkers ?? navigationBands.enumerated().map { index, band in
                let top = panes.indices.map { band[$0].lowerBound >= panes[$0].gutter.starts.count ? panes[$0].text.bounds.height : panes[$0].y(forLine: band[$0].lowerBound) }.min() ?? 0
                let bottom = panes.indices.map { band[$0].upperBound >= panes[$0].gutter.starts.count ? panes[$0].text.bounds.height : panes[$0].y(forLine: band[$0].upperBound) }.max() ?? top
                let kind: ComparisonOverviewMarker.Kind = band[baseline].isEmpty ? .addition : band.enumerated().contains(where: { $0.offset != baseline && $0.element.isEmpty }) ? .deletion : .modification
                return ComparisonOverviewMarker(lower: min(1, Double(top) / height), upper: min(1, Double(max(top + 1, bottom)) / height), kind: kind, index: index)
            }
            for (paneIndex, pane) in panes.enumerated() {
                pane.scroll.overview.usesLocalViewport = model.overviewMarkers == nil
                pane.scroll.overview.markers = markers
                pane.scroll.overview.onNavigate = { [weak self, weak pane] fraction in
                    guard let self, let pane else { return }
                    if let action = self.model.onOverviewNavigate { action(fraction); return }
                    let y = CGFloat(fraction) * CGFloat(height)
                    for target in self.panes {
                        let line = fraction == 1 ? target.gutter.starts.count - 1 : target.line(atY: y)
                        target.text.setSelectedRange(NSRange(location: target.gutter.starts[max(0, line)], length: 0))
                    }
                    self.scrollAll(to: y - pane.scroll.contentView.bounds.height / 2)
                    self.active = pane.text
                    self.reportCursor(in: pane)
                }
                pane.scroll.overview.onSelect = { [weak self] index in
                    guard let self else { return }
                    if let action = self.model.onOverviewJump { action(index) }
                    else { self.selectChangeBand(index, focus: paneIndex) }
                }
            }
        }
        private var changeStateScheduled = false
        private func changeTargets(focus: Int) -> ComparisonChangeTargets {
            guard !analyzingEdit, panes.indices.contains(focus) else { return .empty }
            let line = panes[focus].line(atUTF16: panes[focus].text.selectedRange().location)
            return ComparisonChangeTargets(ranges: navigationBands.map { $0[focus] }, position: line, selected: changeBandIndex)
        }
        private func scheduleChangeNavigationState() {
            guard !changeStateScheduled else { return }
            changeStateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.changeStateScheduled = false
                guard self.model.publishesChangeNavigation else { return }
                let baseline = self.model.resolver != nil ? self.panes.firstIndex(where: { $0.id == "worktree" }) ?? 0 : 0
                let focus = self.panes.firstIndex(where: { $0.text === self.focusedText || $0.text === self.active }) ?? baseline
                self.model.editingCommands?.updateChangeTargets(self.changeTargets(focus: focus))
            }
        }
        func navigateChange(forward: Bool) {
            guard !panes.isEmpty else { return }
            let texts = paneTexts()
            let baseline = model.resolver != nil ? panes.firstIndex(where: { $0.id == "worktree" }) ?? 0 : 0
            if !FileText.matches(texts, navigationTexts) || baseline != navigationBaseline {
                navigationBaseline = baseline
                navigationTexts = texts
                navigationBands = ComparisonChangeNavigation(texts: texts, baseline: baseline, conflicts: model.resolver != nil ? conflictBlocks(in: texts[baseline]) : [], cachedAlignment: currentAlignment(texts, baseline: baseline), diffs: navigationDiffs(texts: texts, baseline: baseline), rules: model.comparisonRules, endings: model.columns.map(\.lineEnding)).bands
                changeBandIndex = nil
            }
            let focus = panes.firstIndex(where: { $0.text === focusedText || $0.text === active }) ?? baseline
            let targets = changeTargets(focus: focus)
            guard let index = targets.target(forward: forward) else { scheduleChangeNavigationState(); return }
            selectChangeBand(index, focus: focus)
        }
        private func selectChangeBand(_ index: Int, focus: Int) {
            guard navigationBands.indices.contains(index) else { return }
            navigatingChange = true
            defer { navigatingChange = false }
            let band = navigationBands[index]
            let top = panes.indices.compactMap { i -> CGFloat? in band[i].isEmpty ? nil : panes[i].y(forLine: band[i].lowerBound) }.min() ?? 0
            let bottom = panes.indices.map { i in band[i].upperBound >= panes[i].gutter.starts.count ? panes[i].text.bounds.height : panes[i].y(forLine: band[i].upperBound) }.max() ?? top
            for i in panes.indices {
                let highlight = NSRect(x: 0, y: top, width: panes[i].text.bounds.width, height: max(18, bottom - top))
                panes[i].text.navigationHighlightRect = highlight
                panes[i].gutter.navigationHighlightRect = highlight
                let pane = panes[i], start = band[i].lowerBound < panes[i].gutter.starts.count ? pane.gutter.starts[band[i].lowerBound] : pane.text.string.utf16.count
                let end = band[i].upperBound < pane.gutter.starts.count ? pane.gutter.starts[band[i].upperBound] : pane.text.string.utf16.count
                pane.text.setSelectedRange(NSRange(location: start, length: max(0, end - start)))
            }
            changeBandIndex = index
            scrollAll(to: top - 24)
            panes[focus].text.window?.makeFirstResponder(panes[focus].text); active = panes[focus].text
            reportCursor(in: panes[focus])
            scheduleChangeNavigationState()
        }
        private func requestSearch() {
            searchTask?.cancel()
            let generation = UUID(); searchGeneration = generation
            let texts = paneTexts(), ids = panes.map(\.id), starts = panes.map { $0.gutter.starts }
            let options = model.effectiveSearch
            searching = false
            searchTexts = texts; completedSearch = nil; searchIndices = [:]; searchTotals = [:]; searchMatches = [:]
            panes.forEach { $0.text.searchMatches = []; $0.gutter.searchLines = []; $0.gutter.needsDisplay = true }
            scheduleSearchStatus()
            guard !options.query.isEmpty else { completedSearch = options; return }
            searchBuildCount += 1; searching = true
            let worker = Task.detached(priority: .userInitiated) { () -> Result<[([NSRange], Set<Int>)], Error> in
                Result {
                    let expression = try ComparisonSearch.expression(for: options)
                    return try zip(texts, starts).map { text, lineStarts in
                        let matches = try ComparisonSearch.matches(in: text, range: NSRange(location: 0, length: text.utf16.count), expression: expression)
                        return (matches, ComparisonSearch.matchingLines(matches: matches, starts: lineStarts, length: text.utf16.count))
                    }
                }
            }
            searchTask = Task { @MainActor [weak self] in
                let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
                self.searching = false
                self.completedSearch = options
                if case .success(let results) = result {
                    for (index, pane) in self.panes.enumerated() where ids.indices.contains(index) && ids[index] == pane.id {
                        self.searchMatches[pane.id] = results[index].0
                        self.searchTotals[pane.id] = results[index].0.count
                        pane.text.searchMatches = results[index].0
                        pane.gutter.searchLines = results[index].1; pane.gutter.needsDisplay = true
                    }
                }
                self.scheduleSearchStatus()
                if let forward = self.pendingSearchNavigation {
                    self.pendingSearchNavigation = nil; self.navigate(forward: forward)
                }
            }
        }
        func navigate(forward: Bool) {
            guard completedSearch == model.effectiveSearch, FileText.matches(searchTexts, paneTexts()) else {
                pendingSearchNavigation = forward; return
            }
            guard let text = historyTarget()?.text ?? focusedText ?? active ?? panes.first?.text,
                  let pane = panes.first(where: { $0.text === text }),
                  let matches = searchMatches[pane.id], !matches.isEmpty else { return }
            let current = searchIndices[pane.id]
            let index = current.map { ($0 + (forward ? 1 : matches.count - 1)) % matches.count } ?? (forward ? 0 : matches.count - 1)
            searchIndices[pane.id] = index
            scheduleSearchStatus()
            text.setSelectedRange(matches[index])
            scrollAll(to: pane.y(forLine: pane.line(atUTF16: matches[index].location)) - 24)
            active = text
            reportCursor(in: pane)
        }
    }
}

final class ComparisonSplitView: NSSplitView {
    var onAttach: (() -> Void)?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { onAttach?() } }
    private var distributeEqually = true
    private var distributionGeneration = 0
    private var lastDistributedWidth: CGFloat = -1
    func resetDistribution() {
        distributionGeneration += 1
        let generation = distributionGeneration
        distributeEqually = true
        needsLayout = true
        // Give every arranged pane usable geometry before AppKit solves its
        // internal constraints, including when changing split orientation.
        resizeSubviews(withOldSize: bounds.size)
        layoutSubtreeIfNeeded()
        equalizeDividers()
        // A reused pane retains its former frame until AppKit's arranged-subview layout completes.
        // Repeat once after that pass, only for this rebuild, without affecting later user drags.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.distributionGeneration == generation else { return }
            self.layoutSubtreeIfNeeded()
            self.equalizeDividers()
        }
    }
    private func equalizeDividers() {
        guard bounds.width > 0, !subviews.isEmpty else { return }
        distributeEqually = false
        lastDistributedWidth = isVertical ? bounds.width : bounds.height
        let extent = isVertical ? bounds.width : bounds.height
        let width = max(1, (extent - CGFloat(subviews.count - 1) * dividerThickness) / CGFloat(subviews.count))
        for index in (0..<max(0, subviews.count - 1)).reversed() {
            setPosition(CGFloat(index + 1) * width + CGFloat(index) * dividerThickness, ofDividerAt: index)
        }
        subviews.forEach { $0.needsLayout = true }
    }
    override func layout() {
        super.layout()
        // AppKit's divider constraints can overwrite frames assigned by
        // resizeSubviews. Update the actual divider positions after that layout
        // pass when the split width changes; manual drags at the same width remain.
        if distributeEqually || (isVertical ? bounds.width : bounds.height) != lastDistributedWidth { equalizeDividers() }
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard !subviews.isEmpty else { return }
        if (isVertical ? oldSize.width != bounds.width : oldSize.height != bounds.height) { distributeEqually = true }
        let available = max(1, (isVertical ? bounds.width : bounds.height) - CGFloat(subviews.count - 1) * dividerThickness)
        var x: CGFloat = 0
        for view in subviews {
            let width = available / CGFloat(subviews.count)
            view.frame = isVertical ? NSRect(x: x, y: 0, width: width, height: bounds.height) : NSRect(x: 0, y: x, width: bounds.width, height: width)
            x += width + dividerThickness
        }
    }
}

/// Paints behind text using TextKit geometry, including wrapped and empty lines.
private enum ConflictVisualStyle {
    static func fill(_ color: NSColor, emphasis: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            color.withAlphaComponent(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? emphasis + 0.08 : emphasis)
        }
    }
    static func rect(_ range: NSRange, in text: NSTextView, layout: NSLayoutManager) -> NSRect? {
        guard range.length > 0, range.location < text.string.utf16.count, layout.numberOfGlyphs > 0 else { return nil }
        let first = layout.glyphIndexForCharacter(at: range.location)
        let last = layout.glyphIndexForCharacter(at: min(NSMaxRange(range) - 1, text.string.utf16.count - 1))
        let top = layout.lineFragmentUsedRect(forGlyphAt: first, effectiveRange: nil).minY
        let bottom = layout.lineFragmentUsedRect(forGlyphAt: last, effectiveRange: nil).maxY
        return NSRect(x: 0, y: top + text.textContainerInset.height, width: text.bounds.width, height: bottom - top)
    }
    static func sections(_ block: ConflictDraft.Block, in string: String) -> [(NSRange, NSColor)] {
        let source = string as NSString
        let opening = source.lineRange(for: NSRange(location: block.range.location, length: 0))
        let oursStart = NSMaxRange(opening)
        var dividerStart = oursStart + block.ours.utf16.count
        if let base = block.base {
            let baseMarker = source.lineRange(for: NSRange(location: dividerStart, length: 0))
            dividerStart = NSMaxRange(baseMarker) + base.utf16.count
        }
        guard dividerStart < source.length else { return [] }
        let divider = source.lineRange(for: NSRange(location: dividerStart, length: 0))
        return [(NSRange(location: oursStart, length: block.ours.utf16.count), .systemBlue),
                (NSRange(location: NSMaxRange(divider), length: block.theirs.utf16.count), .systemPurple)]
    }
}

final class ComparisonTextView: UndoableComparisonTextView {
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); setAccessibilityHelp(NativeFocusNavigation.editorHelp) }
    override func keyDown(with event: NSEvent) {
        if NativeFocusNavigation.leaveEditor(event, from: self) { return }
        super.keyDown(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ComparisonCaret.draw(in: self, dirtyRect: dirtyRect)
    }
    override var shouldDrawInsertionPoint: Bool {
        isEditable ? super.shouldDrawInsertionPoint : ComparisonCaret.shouldDraw(in: self)
    }
    var navigationHighlightRect: NSRect? { didSet { needsDisplay = true } }
    var highlightCurrentLine = true
    var focusChanged: (() -> Void)?
    var currentLineFocused: Bool { window?.isKeyWindow == true && window?.firstResponder === self }
    override func becomeFirstResponder() -> Bool { let accepted = super.becomeFirstResponder(); updateInsertionPointStateAndRestartTimer(true); needsDisplay = true; focusChanged?(); return accepted }
    override func resignFirstResponder() -> Bool { let accepted = super.resignFirstResponder(); needsDisplay = true; DispatchQueue.main.async { [weak self] in self?.focusChanged?() }; return accepted }
    var conflictBlocks: [ConflictDraft.Block] = []
    var selectedConflict = 0
    var missingLineAnchors: [Int: NSColor] = [:]
    var searchMatches: [NSRange] = [] { didSet { needsDisplay = true } }
    var lineBackgrounds: [Int: NSColor] = [:] { didSet { needsDisplay = true } }
    func missingChangeY(at line: Int) -> CGFloat {
        guard line > 0, let layout = layoutManager, let container = textContainer else { return ComparisonEditorMetrics.textInset.height }
        let source = string as NSString
        var offset = 0
        for _ in 0..<(line - 1) where offset < source.length { offset = NSMaxRange(source.lineRange(for: NSRange(location: offset, length: 0))) }
        guard offset < source.length else { return layout.usedRect(for: container).maxY + textContainerInset.height }
        let range = source.lineRange(for: NSRange(location: offset, length: 0))
        var end = NSMaxRange(range) - 1
        while end > offset, source.character(at: end) == 10 || source.character(at: end) == 13 { end -= 1 }
        let glyph = layout.glyphIndexForCharacter(at: end)
        return layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).maxY + textContainerInset.height
    }
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawChangeBackgrounds(in: rect, width: bounds.width)
        ComparisonSearchHighlight.draw(searchMatches, in: self, dirtyRect: rect)
        drawInteractionBackgrounds(in: rect)
    }
    func drawChangeBackgrounds(in rect: NSRect, width: CGFloat) {
        if let layoutManager, let textContainer, !lineBackgrounds.isEmpty {
            let content = string as NSString
            let glyphs = layoutManager.glyphRange(forBoundingRect: rect.offsetBy(dx: -textContainerInset.width, dy: -textContainerInset.height), in: textContainer)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, used, _, range, _ in
                let start = content.lineRange(for: NSRange(location: layoutManager.characterIndexForGlyph(at: range.location), length: 0)).location
                guard let color = self.lineBackgrounds[start] else { return }
                color.setFill()
                NSRect(x: 0, y: fragment.minY + self.textContainerInset.height, width: width, height: used.height).intersection(rect).fill()
            }
        }
        for (line, color) in missingLineAnchors {
            color.setFill()
            NSRect(x: 0, y: missingChangeY(at: line), width: width, height: 1).intersection(rect).fill()
        }
        if let layoutManager {
            for (index, block) in conflictBlocks.enumerated() {
                guard var blockRect = ConflictVisualStyle.rect(block.range, in: self, layout: layoutManager), blockRect.intersects(rect) else { continue }
                blockRect.size.width = width
                let selected = index == selectedConflict
                ConflictVisualStyle.fill(.systemOrange, emphasis: selected ? 0.20 : 0.11).setFill()
                blockRect.intersection(rect).fill()
                // The marker and content offsets are real UTF-16 positions; drawing never changes the draft.
                for section in ConflictVisualStyle.sections(block, in: string) {
                    guard var sectionRect = ConflictVisualStyle.rect(section.0, in: self, layout: layoutManager) else { continue }
                    sectionRect.size.width = width
                    ConflictVisualStyle.fill(section.1, emphasis: selected ? 0.22 : 0.15).setFill()
                    sectionRect.intersection(rect).fill()
                }
            }
        }
    }
    private func drawInteractionBackgrounds(in rect: NSRect) {
        if let layoutManager {
            for (index, block) in conflictBlocks.enumerated() {
                guard let blockRect = ConflictVisualStyle.rect(block.range, in: self, layout: layoutManager), blockRect.intersects(rect) else { continue }
                let selected = index == selectedConflict
                NSColor.systemOrange.withAlphaComponent(selected ? 0.95 : 0.50).setFill()
                NSRect(x: visibleRect.minX, y: blockRect.minY, width: selected ? 4 : 2, height: blockRect.height).intersection(rect).fill()
                if selected {
                    NSColor.systemOrange.withAlphaComponent(0.80).setStroke()
                    let border = NSBezierPath(rect: blockRect.insetBy(dx: 0.5, dy: 0.5))
                    border.lineWidth = 1
                    border.stroke()
                }
            }
        }
        if var highlight = navigationHighlightRect {
            highlight.size.width = bounds.width
            NSColor.systemOrange.withAlphaComponent(0.22).setFill(); highlight.intersection(rect).fill()
            NSColor.systemOrange.withAlphaComponent(0.85).setStroke()
            NSBezierPath(rect: highlight.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        guard highlightCurrentLine, let layoutManager else { return }
        let source = string as NSString
        let character = min(selectedRange().location, source.length)
        var line: NSRect
        if layoutManager.numberOfGlyphs == 0 || (character == source.length && source.length > 0 && source.character(at: source.length - 1) == 10) {
            line = layoutManager.extraLineFragmentRect
            if line.height == 0 { line.size.height = layoutManager.defaultLineHeight(for: font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)) }
        } else {
            let paragraph = source.lineRange(for: NSRange(location: min(character, max(0, source.length - 1)), length: min(selectedRange().length, max(0, source.length - character))))
            let first = layoutManager.glyphIndexForCharacter(at: paragraph.location)
            let last = layoutManager.glyphIndexForCharacter(at: max(paragraph.location, NSMaxRange(paragraph) - 1))
            let top = layoutManager.lineFragmentUsedRect(forGlyphAt: first, effectiveRange: nil)
            let bottom = layoutManager.lineFragmentUsedRect(forGlyphAt: last, effectiveRange: nil)
            line = NSRect(x: 0, y: top.minY, width: bounds.width, height: bottom.maxY - top.minY)
        }
        line.origin.y += textContainerInset.height
        line.origin.x = 0; line.size.width = bounds.width
        NSColor.selectedTextBackgroundColor.withAlphaComponent(currentLineFocused ? 0.24 : 0.12).setFill()
        line.intersection(rect).fill()
    }
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !isEditable { updateInsertionPointStateAndRestartTimer(true) }
        needsDisplay = true
    }
    var blockMenu: ((Int) -> [(String, () -> Void)])?
    private var actions: [() -> Void] = []
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard let layoutManager, let textContainer else { return menu }
        let point = convert(event.locationInWindow, from: nil)
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: point.x - textContainerInset.width, y: point.y - textContainerInset.height), in: textContainer)
        let character = layoutManager.numberOfGlyphs == 0 ? 0 : layoutManager.characterIndexForGlyph(at: min(glyph, layoutManager.numberOfGlyphs - 1))
        let line = string.utf16.prefix(character).filter { $0 == 10 }.count
        if selectedRange().length == 0 { setSelectedRange(NSRange(location: character, length: 0)) }
        let choices = blockMenu?(line) ?? []
        actions = choices.map { $0.1 }
        if !choices.isEmpty { menu.addItem(.separator()) }
        for (index, choice) in choices.enumerated() {
            let item = NSMenuItem(title: choice.0, action: #selector(acceptBlock(_:)), keyEquivalent: "")
            item.target = self; item.tag = index; menu.addItem(item)
        }
        return menu
    }
    @objc private func acceptBlock(_ sender: NSMenuItem) { if actions.indices.contains(sender.tag) { actions[sender.tag]() } }
}

private final class Pane: NSView {
    let id: String
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let message = NSTextField(wrappingLabelWithString: "")
    let scroll = ComparisonOverviewScrollView()
    let text = ComparisonTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 300), textContainer: nil)
    let gutter = LineGutter()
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

private final class LineGutter: NSView {
    var navigationHighlightRect: NSRect? { didSet { needsDisplay = true } }
    weak var text: NSTextView?
    weak var scroll: NSScrollView?
    private var content = ""
    fileprivate var starts = [0]
    fileprivate var contentLength = 0
    var lineBackgrounds: [Int: NSColor] = [:]
    var searchLines = Set<Int>()
    var changedLines = Set<Int>()
    var firstLine = 1
    var showsLineNumbers = true
    var conflictBlocks: [ConflictDraft.Block] = []
    var selectedConflict = 0
    var lineSigns: [Int: Bool] = [:]
    var additionColor: NSColor = .systemGreen
    var deletionColor: NSColor = .systemRed
    private var codeFont: NSFont { text?.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular) }
    var signWidth: CGFloat { ComparisonEditorMetrics.signWidth(codeFont: codeFont) }
    var preferredWidth: CGFloat {
        ComparisonEditorMetrics.gutterWidth(firstLine: firstLine, lineCount: starts.count, codeFont: codeFont, showsNumbers: showsLineNumbers)
    }
    func setContent(_ value: String) {
        guard !FileText.matches(content, value) else { return }
        content = value
        starts = [0]
        contentLength = 0
        for (index, unit) in value.utf16.enumerated() {
            contentLength = index + 1
            if unit == 10 { starts.append(index + 1) }
        }
    }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: bounds).addClip()
        NSColor.controlBackgroundColor.blended(withFraction: 0.45, of: .windowBackgroundColor)?.setFill()
        bounds.intersection(dirtyRect).fill()
        guard let text, let scroll, let layout = text.layoutManager, let container = text.textContainer else { return }
        let visible = scroll.contentView.bounds
        for (index, block) in conflictBlocks.enumerated() {
            guard block.range.location < text.string.utf16.count else { continue }
            if let blockRect = ConflictVisualStyle.rect(block.range, in: text, layout: layout) {
                let gutterRect = NSRect(x: 0, y: blockRect.minY - visible.minY, width: bounds.width, height: blockRect.height)
                ConflictVisualStyle.fill(.systemOrange, emphasis: index == selectedConflict ? 0.20 : 0.11).setFill()
                gutterRect.intersection(bounds).fill()
                for section in ConflictVisualStyle.sections(block, in: text.string) {
                    guard let sectionRect = ConflictVisualStyle.rect(section.0, in: text, layout: layout) else { continue }
                    ConflictVisualStyle.fill(section.1, emphasis: index == selectedConflict ? 0.22 : 0.15).setFill()
                    NSRect(x: 0, y: sectionRect.minY - visible.minY, width: bounds.width, height: sectionRect.height).intersection(bounds).fill()
                }
                NSColor.systemOrange.withAlphaComponent(index == selectedConflict ? 0.95 : 0.5).setFill()
                NSRect(x: bounds.width - 3, y: gutterRect.minY, width: 3, height: gutterRect.height).intersection(bounds).fill()
            }

        }

        if let highlight = navigationHighlightRect {
            let area = NSRect(x: 0, y: highlight.minY - visible.minY, width: bounds.width, height: highlight.height)
            NSColor.systemOrange.withAlphaComponent(0.22).setFill(); area.intersection(bounds).fill()
            NSColor.systemOrange.withAlphaComponent(0.85).setStroke(); NSBezierPath(rect: area.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        let inset = text.textContainerInset
        let glyphs = layout.glyphRange(forBoundingRect: NSRect(x: 0, y: visible.minY - inset.height, width: visible.width, height: visible.height), in: container)
        let content = text.string as NSString
        let codeFont = text.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let numberFont = DiffVisualStyle.lineNumberFont(codeSize: codeFont.pointSize)
        let baselineOffset = codeFont.ascender - numberFont.ascender
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: DiffVisualStyle.lineNumberColor]
        let signWidth = ComparisonEditorMetrics.signWidth(codeFont: codeFont)
        guard layout.numberOfGlyphs > 0 else {
            let y = inset.height - visible.minY
            var numberAttributes = attrs
            if let native = text as? ComparisonTextView, native.highlightCurrentLine {
                let focused = native.currentLineFocused
                NSColor.selectedTextBackgroundColor.withAlphaComponent(focused ? 0.24 : 0.12).setFill()
                NSRect(x: 0, y: y, width: bounds.width, height: layout.defaultLineHeight(for: codeFont)).intersection(bounds).fill()
                numberAttributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: numberFont.pointSize, weight: focused ? .semibold : .medium)
                numberAttributes[.foregroundColor] = focused ? NSColor.labelColor : DiffVisualStyle.lineNumberColor
            }
            if showsLineNumbers {
                let label = "\(firstLine)" as NSString
                label.draw(at: NSPoint(x: bounds.width - label.size(withAttributes: numberAttributes).width - signWidth - 3, y: y + baselineOffset), withAttributes: numberAttributes)
            }
            return
        }
        // Selection lines are fixed for the whole draw; resolving them per
        // visible fragment would rescan every line start each time.
        func lineIndex(atUTF16 location: Int) -> Int {
            var lower = 0
            var upper = starts.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if starts[middle] <= location { lower = middle + 1 } else { upper = middle }
            }
            return max(lower - 1, 0)
        }
        let selectedLine = lineIndex(atUTF16: text.selectedRange().location)
        let selectionEnd = text.selectedRange().length > 0 ? NSMaxRange(text.selectedRange()) - 1 : text.selectedRange().location
        let lastSelectedLine = lineIndex(atUTF16: selectionEnd)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { rect, used, _, glyphRange, _ in
            let character = layout.characterIndexForGlyph(at: glyphRange.location)
            var lower = 0
            var upper = self.starts.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if self.starts[middle] <= character { lower = middle + 1 } else { upper = middle }
            }
            let line = max(lower, 1) - 1
            let y = rect.minY + inset.height - visible.minY
            if let color = self.lineBackgrounds[line] {
                color.setFill()
                NSRect(x: 0, y: y, width: self.bounds.width, height: used.height).intersection(self.bounds).fill()
            }
            if self.searchLines.contains(line) {
                NSColor.systemYellow.withAlphaComponent(0.45).setFill()
                NSRect(x: 0, y: y, width: self.bounds.width, height: used.height).intersection(self.bounds).fill()
            }
            let current = (selectedLine...lastSelectedLine).contains(line) && (text as? ComparisonTextView)?.highlightCurrentLine == true
            let focused = (text as? ComparisonTextView)?.currentLineFocused == true
            if current {
                NSColor.selectedTextBackgroundColor.withAlphaComponent(focused ? 0.24 : 0.12).setFill()
                NSRect(x: 0, y: y, width: self.bounds.width, height: used.height).intersection(self.bounds).fill()
            }
            if character == 0 || (character <= content.length && content.character(at: character - 1) == 10) {
                if self.showsLineNumbers {
                    let label = "\(self.firstLine + line)" as NSString
                    var numberAttributes = attrs
                    if current {
                        numberAttributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: numberFont.pointSize, weight: focused ? .semibold : .medium)
                        numberAttributes[.foregroundColor] = focused ? NSColor.labelColor : DiffVisualStyle.lineNumberColor
                    }
                    label.draw(at: NSPoint(x: self.bounds.width - label.size(withAttributes: numberAttributes).width - signWidth - 3, y: y + baselineOffset), withAttributes: numberAttributes)
                }
                if let addition = self.lineSigns[line] {
                    (addition ? self.additionColor : self.deletionColor).setStroke()
                    ComparisonEditorMetrics.signPath(addition: addition,
                        center: NSPoint(x: self.bounds.width - signWidth / 2, y: y + codeFont.ascender * 0.55),
                        codeSize: codeFont.pointSize).stroke()
                }
            }
        }
        if content.length == 0 || content.character(at: content.length - 1) == 10 {
            let rect = layout.extraLineFragmentRect
            let y = rect.minY + inset.height - visible.minY
            if y >= -20 && y <= bounds.height {
                var numberAttributes = attrs
                if text.selectedRange().location == content.length, let native = text as? ComparisonTextView, native.highlightCurrentLine {
                    let focused = native.currentLineFocused
                    NSColor.selectedTextBackgroundColor.withAlphaComponent(focused ? 0.24 : 0.12).setFill()
                    NSRect(x: 0, y: y, width: bounds.width, height: rect.height).intersection(bounds).fill()
                    numberAttributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: numberFont.pointSize, weight: focused ? .semibold : .medium)
                    numberAttributes[.foregroundColor] = focused ? NSColor.labelColor : DiffVisualStyle.lineNumberColor
                }
                if showsLineNumbers {
                    let label = "\(firstLine + starts.count - 1)" as NSString
                    label.draw(at: NSPoint(x: bounds.width - label.size(withAttributes: numberAttributes).width - signWidth - 3, y: y + baselineOffset), withAttributes: numberAttributes)
                }
            }
        }
    }
}
