import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

@main
struct AuvGitApp: App {
    let brandMigration: Void = AppBrandMigration.migrate()
    let systemProxy: Void = SystemProxyReader.install()
    @NSApplicationDelegateAdaptor(AuvGitApplicationDelegate.self) private var appDelegate
    @StateObject private var projects = WorkspaceProjects()
    var store: RepositoryStore { projects.active }
    @SettingsValue(SettingsKeys.languagePreference) private var languageCode
    @StateObject private var shortcuts = KeyboardShortcuts.shared
    var workspaceActive: Bool {
        guard let window = NSApp.keyWindow, !window.hasActiveSheet else { return false }
        return window.contentView.map { containsWorkspaceRegion($0) } ?? false
    }
    func containsWorkspaceRegion(_ view: NSView) -> Bool {
        if view is WorkspaceKeyboardRegion.RegionView, !view.isHiddenOrHasHiddenAncestor { return true }
        return view.subviews.contains { containsWorkspaceRegion($0) }
    }
    func sendWorkspaceShortcut(_ command: ShortcutCommand) {
        guard workspaceActive, let window = NSApp.keyWindow else { return }
        NotificationCenter.default.post(name: .auvGitWorkspaceShortcut, object: command.rawValue, userInfo: ["window": window])
    }
    var body: some Scene {
        WindowGroup {
            WorkspaceProjectsView(projects: projects)
                .nativeFocusRoot()
                .environment(\.locale, L10n.locale)
                .frame(minWidth: 1000)
                .task {
                    let owner = projects.sessions[0]
                    appDelegate.store = owner
                    owner.setApplicationActive(NSApp.isActive)
                    AuvGitPreferences.applyAppearance()
                    await owner.restore()
                }
                .onReceive(NotificationCenter.default.publisher(for: SettingsStore.didChangeNotification)) { _ in AuvGitPreferences.applyAppearance() }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1392, height: 836)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L10n.text("Open Repository…")) { store.chooseRepository() }.configuredShortcut(.open, using: shortcuts)
            }
            CommandGroup(after: .newItem) {
                Button(logText("Log")) { LogPresenter.showForCurrentWindow(fallback: store.repository) }.configuredShortcut(.viewLog, using: shortcuts)
                    .disabled(store.repository == nil && !LogPresenter.hasWindows)
                Button(L10n.text("Refresh Repository")) { if !LogPresenter.refreshCurrentWindow() { sendWorkspaceShortcut(.refresh) } }.configuredShortcut(.refresh, using: shortcuts)
                    .disabled(!LogPresenter.isLogWindowActive && (!workspaceActive || store.repository == nil || store.isBusy))
                Button(L10n.text("Refresh Repository")) { if !LogPresenter.refreshCurrentWindow() { sendWorkspaceShortcut(.refresh) } }.configuredShortcut(.refreshAlternate, using: shortcuts)
                    .disabled(!LogPresenter.isLogWindowActive && (!workspaceActive || store.repository == nil || store.isBusy))
                Button(L10n.text("stage", table: "Main")) { sendWorkspaceShortcut(.stage) }.configuredShortcut(.stage, using: shortcuts)
                    .disabled(!workspaceActive || !store.canStageSelection)
                Button(L10n.text("unstage", table: "Main")) { sendWorkspaceShortcut(.unstage) }
                    .configuredShortcut(.unstage, using: shortcuts)
                    .disabled(!workspaceActive || !store.canUnstageSelection)
                Button(compareText("Commit")) { sendWorkspaceShortcut(.commit) }.configuredShortcut(.commit, using: shortcuts)
                    .disabled(!workspaceActive || store.repository == nil || store.isBusy)
            }
        }
        Settings {
            PreferencesWindow(store: store)
                .background(WindowFrameStyle())
                .nativeFocusRoot()
                .environment(\.locale, L10n.locale)
        }
        .defaultSize(width: 860, height: 660)
        .windowResizability(.contentMinSize)
    }
}

@MainActor
final class RepositoryStore: ObservableObject {
    let sessionIdentity = UUID()
    let sidebarState: RepositorySidebarState
    let conflictEdits = WorkspaceConflictEdits()
    weak var workspaceProjects: WorkspaceProjects?
    var persistsWorkspaceSession: Bool { persistsSession }
    func makeWorkspaceProjectStore() -> RepositoryStore {
        let store = RepositoryStore(persistsSession: false, followsCurrentBranch: true, presentationCache: .shared, sidebarState: sidebarState)
        let owner = workspaceProjects?.sessions.first ?? self
        store.session = owner.session
        store.historyMemoryCache = owner.historyMemoryCache
        store.openRepositories = openRepositories
        return store
    }
    lazy var creationOperation = RepositoryCreationOperation(store: self)
    /// Phase 4: per-repository runtime (generation/snapshot, coalesced
    /// reads, serial write queue). One per store session, rebound when the
    /// shown repository changes.
    let runtime = RepositoryRuntime()
    /// State clusters split out of the store into @Observable objects
    /// (Features/Operation, History, Selection, Workspace, Branches,
    /// Network/Remote, Stash, Diff). The store keeps facade accessors
    /// with the original names for fields with external consumers, so
    /// view call sites are unchanged; SwiftUI tracks the state objects
    /// directly through the facades, and views may observe a cluster
    /// alone. No published properties remain on the store itself.
    let operationState = OperationState()
    let historyState = HistoryState()
    let selectionState = SelectionState()
    let workspaceState = WorkspaceState()
    let branchState = BranchState()
    let remoteState = RemoteState()
    let stashState = StashState()
    let diffState = DiffState()
    /// Bridges @Observable cluster changes that session persistence cares
    /// about into the existing Combine debounce (see sessionChanges).
    let stateClusterChanges = PassthroughSubject<Void, Never>()

    let persistsSession: Bool
    let commitHistory: CommitMessageHistory
    var accessedURL: URL?
    var branchSwitchPreparation: Task<Void, Never>?
    let fileRefresh = RepositoryFileRefresh()
    var automaticRefreshTask: Task<Void, Never>?
    var automaticRefreshWorktreeOnly = false
    var automaticRefreshVersion = UUID()
    var applicationActive = true
    var activationTask: Task<Void, Never>?
    var activationVersion = UUID()
    var session = RepositorySession()
    var sessionPersistence = RepositorySessionPersistence()
    var sessionObserver: AnyCancellable?
    var commandObserver: AnyCancellable?
    var failureObserver: AnyCancellable?
    let sessionSaveRequests = PassthroughSubject<Void, Never>()
    var sessionEncodingCount: Int { sessionPersistence.encodingCount }
    var isRestoringViewState = false
    let followsCurrentBranch: Bool
    let usesCheckedHistoryScope: Bool
    let presentationCache: RepositoryPresentationCache?
    var lastMainHistoryHead: String?
    init(persistsSession: Bool = true, followsCurrentBranch: Bool? = nil, usesCheckedHistoryScope: Bool = false,
         commitHistoryDefaults: UserDefaults = .standard, presentationCache: RepositoryPresentationCache? = nil,
         sidebarState: RepositorySidebarState? = nil) {
        self.persistsSession = persistsSession
        self.presentationCache = presentationCache ?? (persistsSession ? .shared : nil)
        self.commitHistory = CommitMessageHistory(defaults: commitHistoryDefaults)
        self.sidebarState = sidebarState ?? RepositorySidebarState(persistsRecents: persistsSession)
        self.followsCurrentBranch = followsCurrentBranch ?? persistsSession
        self.usesCheckedHistoryScope = usesCheckedHistoryScope
        runtime.onUserWriteEnqueued = { [weak self] in await self?.cancelBackgroundRepositorySync() }
        // Formerly selectedCommit's didSet in the store; SelectionState owns
        // the value now and reports changes back for task cancellation.
        selectionState.onSelectedCommitChanged = { [weak self] in
            guard let self else { return }
            if let selectedCommit, selectedHistoryIDs.contains(selectedCommit) { return }
            selectedHistoryIDs = []; historyComparisonRange = nil
            historySelectionTask?.cancel(); historySelectionVersion = UUID()
            detailTask?.cancel(); detailVersion = UUID()
            if !self.followsCurrentBranch { diffTask?.cancel(); diffVersion = UUID() }
        }
        // Formerly repository's didSet in the store; WorkspaceState owns
        // the value now and reports changes back for runtime rebinding
        // and per-repository state clearing.
        workspaceState.onRepositoryChanged = { [weak self] oldValue, repository in
            guard let self else { return }
            runtime.bind(to: repository?.url)
            if oldValue !== repository {
                repositoryOperation = nil; rebaseEditStop = false; recreatableConflicts = []
                historySelectionTask?.cancel(); historySelectionVersion = UUID()
                selectedHistoryIDs = []; historyComparisonRange = nil; displaysHistorySelection = false; graphHeadCommitID = nil
                detailTask?.cancel(); diffTask?.cancel()
                detailVersion = UUID(); diffVersion = UUID(); historyFileDetails = nil
                loadedHistoryPageSource = nil
            }
        }
        // Forward every cluster mutation to objectWillChange synchronously,
        // matching the old published-property invalidation timing exactly. A
        // coalescing throttle was tried and reverted: leading-only
        // suppression dropped the invalidation that renders freshly
        // loaded history rows, and a trailing send produced a spurious
        // delayed invalidation (routine command records appeared to
        // invalidate the workspace). SwiftUI already coalesces rendering
        // per runloop turn, so per-mutation sends cost no extra layout.
        // Session persistence is a separate channel: only persisted
        // fields report, synchronously and uncoalesced, so live churn
        // (commits/isBusy) never requests session encoding and every
        // persisted-field change publishes immediately.
        let forwardClusterChange: @MainActor () -> Void = { [weak self] in
            self?.objectWillChange.send()
        }
        operationState.onChange = forwardClusterChange
        historyState.onChange = forwardClusterChange
        selectionState.onChange = forwardClusterChange
        workspaceState.onChange = forwardClusterChange
        branchState.onChange = forwardClusterChange
        remoteState.onChange = forwardClusterChange
        stashState.onChange = forwardClusterChange
        diffState.onChange = forwardClusterChange
        let forwardSessionChange: @MainActor () -> Void = { [weak self] in
            self?.stateClusterChanges.send()
        }
        historyState.onSessionChange = forwardSessionChange
        selectionState.onSessionChange = forwardSessionChange
        workspaceState.onSessionChange = forwardSessionChange
        diffState.onSessionChange = forwardSessionChange
        Self.stores.add(self)
        if !persistsSession, let main = Self.stores.allObjects.first(where: { $0.persistsSession }) {
            applicationActive = main.applicationActive
        }
        if persistsSession { showMergedCommits = SettingsStore.shared.value(for: SettingsKeys.historyWorkspaceShowMergedCommits) }
        failureObserver = NotificationCenter.default.publisher(for: OperationFailure.notification)
            .receive(on: RunLoop.main).sink { [weak self] notification in
                guard let self, let event = notification.object as? OperationFailure.Event else { return }
                // Record against the originating repository even if the user
                // switched repositories before delivery; only the banner is
                // limited to failures for the currently shown repository.
                let isCurrent = event.repository.map { $0 == self.repositoryURL } ?? self.persistsSession
                if isCurrent { self.report(GitError(event.message)) }
                if event.recordInLog {
                    self.commandRecords.recordApplicationFailure(directory: event.repository ?? self.repositoryURL, message: event.message)
                }
            }
        commandObserver = NotificationCenter.default.publisher(for: GitCommandLog.notification)
            .receive(on: RunLoop.main).sink { [weak self] notification in
                guard let self, let record = notification.object as? GitCommandRecord else { return }
                // Route by the identity captured when the command ran, not
                // by delivery-time state: children of current or recently
                // finished user operations always land in their operation,
                // routine reads only for the shown/opening repository, and
                // a nil repository no longer collects foreign commands.
                let belongsToOperation = record.userInitiated && record.operationID.map {
                    $0 == self.currentUserOperationID || self.recentOperationIDs.contains($0)
                } ?? false
                let belongsToRepository = self.repositoryURL?.path == record.directory
                    || self.openingRepositoryPath == record.directory
                guard belongsToOperation || belongsToRepository else { return }
                self.commandRecords.record(record)
            }
        guard persistsSession else { return }
        session = sessionPersistence.restore()
        openRepositories = AuvGitPreferences.restoreRepositories ? session.openRepositories : []
        sessionObserver = Publishers.Merge(sessionChanges, sessionSaveRequests.eraseToAnyPublisher())
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main).sink { [weak self] _ in self?.flushSession() }
    }
    var recentPaths: [String] { sidebarState.recentPaths }
    var isHistoryDiff: Bool { !followsCurrentBranch && (mode == "history" || displaysHistorySelection) }
    var historyUsesLocalEndpoints: Bool {
        selectedHistoryIDs.contains(HistoryEndpoint.index.id) || selectedHistoryIDs.contains(HistoryEndpoint.workingTree.id)
    }
    var graphRepositoryIdentity: UUID { repoVersion }
    var historyVirtualRows: [HistoryVirtualRow] { followsCurrentBranch || usesCheckedHistoryScope || repository == nil || historyPath != nil || historyStashHash != nil ? [] : [.workingTree, .index] }
    var visibleHistoryRemoteBranchNames: Set<String> {
        HistoryBranchScope.remoteBranchNames(in: followsCurrentBranch ? [] : checkedHistoryRefs ?? [], branches: branches)
    }
    var showsWorkspaceTree = false
    var restored = false
    var repoVersion = UUID()
    var diffVersion = UUID()
    var diffTask: Task<Void, Never>?
    var historyTask: Task<Bool, Never>?
    var detailTask: Task<Void, Never>?
    var historyVersion = UUID()
    var historyMemoryCache = HistoryMemoryCache()
    var openingFallback: (repository: GitRepository?, url: URL?, snapshot: HistoryMemorySnapshot)?
    var publishedOpeningVersion: UUID?
    var openingRepositoryPath: String?
    var highlightedRepositoryPath: String? { pendingRepositoryPath ?? repositoryURL?.path }
    var openingVersion = UUID()
    var openingTask: Task<Void, Never>?
    var canOpenRepository: Bool { workspaceProjects != nil || !isBusy || openingRepositoryPath != nil }
    var recentSyncTask: Task<Void, Never>?
    var recentSyncDate = Date.distantPast
    var immediateRemoteSyncPaths: [String] = []
    var nextRemoteSync: [String: Date] = [:]
    static let stores = NSHashTable<RepositoryStore>.weakObjects()
    var refreshGate = RepositoryRefreshGate()
    var lastObservedState: RepositoryChangeState?
    var lastPoll = Date.distantPast
    var projectPreparationTask: Task<Void, Never>?
    var projectPreparationVersion = UUID()
    var displayedDiffIdentity: String?
    var detailVersion = UUID()
    var searchTask: Task<Void, Never>?
    var selectedFile: GitFile? { files.first { $0.path == selectedPaths.sorted().first } }
    func usesStagedDiff(for file: GitFile) -> Bool {
        file.isStaged && (!file.isUnstaged || stagedDiff)
    }
    var effectiveStagedDiff: Bool { selectedFile.map { usesStagedDiff(for: $0) } ?? stagedDiff }
    var filteredFiles: [GitFile] { files.filter { fileFilter.isEmpty || AuvGitPreferences.matches($0.path, query: fileFilter) } }
    var stagedCount: Int { files.filter { $0.isStaged && !$0.isConflict }.count }

}
