import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

struct ComparisonEditor: NSViewRepresentable {
    @Environment(\.colorScheme) var colorScheme
    @SettingsValue(SettingsKeys.editorAdditionColor) var additionColor
    @SettingsValue(SettingsKeys.editorDeletionColor) var deletionColor
    @SettingsValue(SettingsKeys.editorModificationColor) var modificationColor
    @SettingsValue(SettingsKeys.editorFontName) var fontName
    @SettingsValue(SettingsKeys.editorFontSize) var fontSize
    @SettingsValue(SettingsKeys.editorTabWidth) var tabWidth
    @SettingsValue(SettingsKeys.editorSyntaxHighlight) var syntaxHighlight
    @SettingsValue(SettingsKeys.editorCharacterDiff) var characterDiff
    @SettingsValue(SettingsKeys.editorShowWhitespace) var showWhitespace
    @SettingsValue(SettingsKeys.editorHighlightCurrentLine) var highlightCurrentLine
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

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var model: ComparisonEditor
        weak var split: NSSplitView?
        var retainedSplit: NSSplitView?
        var cachedScrollPositions: [NSPoint]?
        var cachedConflictSelection: Int?
        static var readOnlyDocuments: [Coordinator] = []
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
        var panes: [ComparisonPane] = []
        var paneCache: [String: ComparisonPane] = [:]
        var alignedTexts: [String] = []
        var naturalLayouts: [String: (text: String, geometry: String, heights: [Double])] = [:]
        var appliedPadding: [String: (text: String, geometry: String, before: Double, after: [Double])] = [:]
        var naturalLayoutBuildCount = 0
        var cachedAlignmentTexts: [String] = []
        var cachedAlignmentBaseline = -1
        var cachedConflictMode = false
        var cachedAlignment: ComparisonAlignment?
        var cachedConflictText: String?
        var cachedConflictBlocks: [ConflictDraft.Block] = []
        var diffTexts: [String] = []
        var cachedDiffs: [String: TextLineDiff] = [:]
        let editWorker = ComparisonEditWorker()
        var editTask: Task<Void, Never>?
        var editGeneration = UUID()
        var editRequest: ComparisonEditRequest?
        var characterCache: [String: [Int: CharacterDiff]] = [:]
        var analyzingEdit = false
        var searchTask: Task<Void, Never>?
        var searchGeneration = UUID()
        var searchTexts: [String] = []
        var completedSearch: ComparisonSearchOptions?
        var searchMatches: [String: [NSRange]] = [:]
        var pendingSearchNavigation: Bool?
        var decorationBuildCount = 0
        var searchBuildCount = 0
        var searching = false
        var syntaxCache: [String: (String, String, [SyntaxToken])] = [:]
        var alignmentBuildCount = 0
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
        var consumedRevealRequest: UUID?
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

        var commandStateScheduled = false
        var changeStateScheduled = false
    }
}
