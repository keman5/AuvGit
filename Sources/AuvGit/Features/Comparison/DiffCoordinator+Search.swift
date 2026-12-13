import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension DiffTextSurface.Coordinator {
    func startSearch(_ options: ComparisonSearchOptions, completion: @escaping (Int, String?) -> Void) {
        searchTask?.cancel(); searchOptions = options
        let generation = UUID(); searchGeneration = generation
        matches = []; matchIndex = -1
        for scroll in scrolls { (scroll.documentView as? ReadOnlyDiffTextView)?.searchMatches = [] }
        guard !options.query.isEmpty else {
            searching = false; DispatchQueue.main.async { completion(0, nil) }; return
        }
        if searchDocuments == nil {
            searchDocuments = scrolls.map { scroll in
                guard !scroll.isHidden, let view = scroll.documentView as? NSTextView, let storage = view.textStorage else { return SearchDocument(text: "", segments: []) }
                var segments: [NSRange] = []
                storage.enumerateAttribute(.auvGitDiffDecoration, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    if value as? Bool != true { segments.append(range) }
                }
                return SearchDocument(text: view.string, segments: segments)
            }
        }
        let documents = searchDocuments ?? []
        searching = true
        let worker = Task.detached(priority: .userInitiated) { () -> Result<[[NSRange]], Error> in
            Result {
                let expression = try ComparisonSearch.expression(for: options)
                return try documents.map { document in
                    let source = document.text as NSString
                    return try document.segments.flatMap { segment -> [NSRange] in
                        try Task.checkCancellation()
                        return try ComparisonSearch.matches(in: source.substring(with: segment),
                            range: NSRange(location: 0, length: segment.length), expression: expression)
                            .map { NSRange(location: segment.location + $0.location, length: $0.length) }
                    }
                }
            }
        }
        searchTask = Task { @MainActor [weak self] in
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
            self.searching = false
            switch result {
            case .success(let columns):
                self.matches = columns.enumerated().flatMap { column, ranges in ranges.map { (column, $0) } }
                for (column, scroll) in self.scrolls.enumerated() {
                    (scroll.documentView as? ReadOnlyDiffTextView)?.searchMatches = columns[column]
                }
                completion(self.matches.count, nil)
            case .failure: completion(0, comparisonSearchText("Invalid regular expression"))
            }
            if let (direction, report) = self.pendingSearchNavigation {
                self.pendingSearchNavigation = nil; self.navigateSearch(direction: direction, completion: report)
            }
        }
    }
    func navigateSearch(direction: Int, completion: @escaping (Int) -> Void) {
        if searching { pendingSearchNavigation = (direction, completion); return }
        guard !matches.isEmpty else { return }
        matchIndex = matchIndex < 0 ? (direction > 0 ? 0 : matches.count - 1) : (matchIndex + direction + matches.count) % matches.count
        let (column, range) = matches[matchIndex]
        navigate(column: column, range: range)
        let current = matchIndex + 1
        DispatchQueue.main.async { completion(current) }
    }
}
