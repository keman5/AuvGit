import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension ComparisonEditor.Coordinator {
    func decorate() {
        guard let baseline = panes.first else { return }
        decorationBuildCount += 1
        panes.forEach { $0.text.missingLineAnchors = [:] }
        lineDiffs = [:]
        var lineChanges: [String: Set<Int>] = [:]
        var lineColors: [String: [Int: NSColor]] = [:]
        func recordColors(_ diff: TextLineDiff, source: ComparisonPane, target: ComparisonPane) {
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
        func lineText(_ pane: ComparisonPane, _ line: Int) -> String {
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
    @objc func windowFocusChanged(_ notification: Notification) { redrawCurrentLines() }
    func redrawCurrentLines() {
        for pane in panes { pane.text.needsDisplay = true; pane.gutter.needsDisplay = true }
    }
}
