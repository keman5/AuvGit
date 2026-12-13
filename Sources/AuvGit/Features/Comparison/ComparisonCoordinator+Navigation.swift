import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension ComparisonEditor.Coordinator {
    func scrollAll(to y: CGFloat) {
        scrolling = true
        defer { scrolling = false }
        for pane in panes where !pane.scroll.isHidden {
            let clip = pane.scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, y), max(0, pane.text.bounds.height - clip.bounds.height))))
            pane.scroll.reflectScrolledClipView(clip)
            pane.gutter.needsDisplay = true; pane.leftRail.refresh(); pane.rightRail.refresh()
        }
    }
    func revealLine(_ pane: ComparisonPane, line: Int) {
        let line = min(max(0, line), pane.gutter.starts.count - 1)
        pane.text.setSelectedRange(NSRange(location: pane.gutter.starts[line], length: 0))
        scrollAll(to: max(0, pane.y(forLine: line) - 24))
        pane.text.window?.makeFirstResponder(pane.text); active = pane.text
        reportCursor(in: pane)
    }
    /// Baseline diffs for change navigation, from the same cache the
    /// alignment uses, so navigation never recomputes them.
    func navigationDiffs(texts: [String], baseline: Int) -> [Int: TextLineDiff] {
        guard texts.count == panes.count, texts.indices.contains(baseline) else { return [:] }
        return Dictionary(uniqueKeysWithValues: texts.indices.filter { $0 != baseline }.map {
            ($0, difference(sourceIndex: baseline, targetIndex: $0, texts: texts))
        })
    }
    func refreshOverviews() {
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
    func changeTargets(focus: Int) -> ComparisonChangeTargets {
        guard !analyzingEdit, panes.indices.contains(focus) else { return .empty }
        let line = panes[focus].line(atUTF16: panes[focus].text.selectedRange().location)
        return ComparisonChangeTargets(ranges: navigationBands.map { $0[focus] }, position: line, selected: changeBandIndex)
    }
    func scheduleChangeNavigationState() {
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
    func selectChangeBand(_ index: Int, focus: Int) {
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
    func requestSearch() {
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
