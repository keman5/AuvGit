import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension ComparisonEditor.Coordinator {
    func historyTarget() -> ComparisonPane? {
        let editable = panes.filter { $0.preservesUndo && $0.text.isEditable && !$0.scroll.isHidden }
        return editable.first(where: { $0.text === split?.window?.firstResponder })
            ?? editable.first(where: { $0.text === active })
            ?? editable.first(where: { $0.id == "worktree" }) ?? editable.first
    }
    func performHistory(redo: Bool) {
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
    func reportCursor(in pane: ComparisonPane) {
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
        func characterRange(_ lines: Range<Int>, in pane: ComparisonPane) -> NSRange {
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
    func selectionActions(for target: ComparisonPane, line: Int) -> [(String, () -> Void)] {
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
    func acceptActions(for target: ComparisonPane, line: Int) -> [(String, () -> Void)] {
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
}
