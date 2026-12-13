import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension ComparisonEditor.Coordinator {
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
                let pane = paneCache[column.id] ?? ComparisonPane(column: column)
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
    func scheduleReveal(_ request: ComparisonRevealRequest) {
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
    func scheduleSearchStatus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let pane = self.historyTarget() ?? self.panes.first(where: { $0.id == "worktree" }) ?? self.panes.first else { return }
            let total = self.searchTotals[pane.id] ?? 0
            let current = self.searchIndices[pane.id].map { min($0 + 1, total) } ?? 0
            self.model.editingCommands?.updateSearch(current: current, total: total)
        }
    }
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
}
