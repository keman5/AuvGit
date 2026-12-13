import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension ComparisonEditor.Coordinator {
    func cancelEditAnalysis() {
        editTask?.cancel(); editTask = nil; editGeneration = UUID()
        editRequest = nil; analyzingEdit = false
    }
    func scheduleEditAnalysis() {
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
    func unpaddedParagraphStyle(for pane: ComparisonPane) -> NSMutableParagraphStyle {
        let paragraph = (pane.text.defaultParagraphStyle?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 0; paragraph.paragraphSpacingBefore = 0
        return paragraph
    }
    /// Re-applying an identical paragraph style over the whole document
    /// still invalidates TextKit layout, forcing a full re-layout of a
    /// large file. Skip the attribute write when storage already carries
    /// exactly the desired style in every run (the cold-open case, where
    /// no alignment padding has ever been applied).
    func storageHasParagraphStyle(_ desired: NSParagraphStyle, in storage: NSTextStorage) -> Bool {
        guard storage.length > 0 else { return true }
        var matches = true
        storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length), options: []) { value, _, stop in
            if (value as? NSParagraphStyle) != desired { matches = false; stop.pointee = true }
        }
        return matches
    }
    func conflictBlocks(in text: String) -> [ConflictDraft.Block] {
        var text = text
        text.makeContiguousUTF8()
        if !FileText.matches(cachedConflictText, text) {
            cachedConflictText = text
            cachedConflictBlocks = ConflictDraft.blocks(in: text)
        }
        return cachedConflictBlocks
    }
    func restoreCachedViewport() {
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
    func currentAlignment(_ texts: [String], baseline: Int) -> ComparisonAlignment {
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
    func paneLineCount(_ index: Int) -> Int {
        panes.indices.contains(index) ? panes[index].gutter.starts.count : 1
    }
    func comparisonText(_ pane: ComparisonPane) -> String {
        model.comparisonRules.textKey(pane.text.string, ending: model.columns.first(where: { $0.id == pane.id })?.lineEnding ?? .lf)
    }
    func paneTexts() -> [String] {
        panes.map {
            var text = $0.text.string
            // Avoid canonical Unicode comparison through NSTextStorage's mutable NSString bridge.
            text.makeContiguousUTF8()
            return text
        }
    }
    func difference(_ source: ComparisonPane, _ target: ComparisonPane) -> TextLineDiff {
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
    func difference(sourceIndex: Int, targetIndex: Int, texts: [String]) -> TextLineDiff {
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
}
