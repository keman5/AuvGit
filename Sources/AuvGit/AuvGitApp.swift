import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

@main
struct AuvGitApp: App {
    private let brandMigration: Void = AppBrandMigration.migrate()
    @NSApplicationDelegateAdaptor(AuvGitApplicationDelegate.self) private var appDelegate
    @StateObject private var projects = WorkspaceProjects()
    private var store: RepositoryStore { projects.active }
    @AppStorage(L10n.preferenceKey) private var languageCode = AppLanguage.system.rawValue
    @StateObject private var shortcuts = KeyboardShortcuts.shared
    private var workspaceActive: Bool {
        guard let window = NSApp.keyWindow, !window.hasActiveSheet else { return false }
        return window.contentView.map { containsWorkspaceRegion($0) } ?? false
    }
    private func containsWorkspaceRegion(_ view: NSView) -> Bool {
        if view is WorkspaceKeyboardRegion.RegionView, !view.isHiddenOrHasHiddenAncestor { return true }
        return view.subviews.contains { containsWorkspaceRegion($0) }
    }
    private func sendWorkspaceShortcut(_ command: ShortcutCommand) {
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
                .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in AuvGitPreferences.applyAppearance() }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1080, height: 820)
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

    @Published var repository: GitRepository? {
        didSet {
            if oldValue !== repository {
                repositoryOperation = nil; rebaseEditStop = false; recreatableConflicts = []
                historySelectionTask?.cancel(); historySelectionVersion = UUID()
                selectedHistoryIDs = []; historyComparisonRange = nil; displaysHistorySelection = false; graphHeadCommitID = nil
                detailTask?.cancel(); diffTask?.cancel()
                detailVersion = UUID(); diffVersion = UUID(); historyFileDetails = nil
                loadedHistoryPageSource = nil
            }
        }
    }
    @Published var recreatableConflicts: Set<String> = []
    @Published var repositoryOperation: RepositoryOperationState?
    @Published var rebaseEditStop = false
    @Published var repositoryURL: URL?
    @Published var openRepositories: [String] = []
    private let persistsSession: Bool
    let commitHistory: CommitMessageHistory
    private var accessedURL: URL?
    var branchSwitchPreparation: Task<Void, Never>?
    private let fileRefresh = RepositoryFileRefresh()
    private var automaticRefreshTask: Task<Void, Never>?
    private var automaticRefreshWorktreeOnly = false
    private var automaticRefreshVersion = UUID()
    private(set) var applicationActive = true
    private var activationTask: Task<Void, Never>?
    private var activationVersion = UUID()
    private var session = RepositorySession()
    private var sessionPersistence = RepositorySessionPersistence()
    private var sessionObserver: AnyCancellable?
    private var commandObserver: AnyCancellable?
    private var failureObserver: AnyCancellable?
    private let sessionSaveRequests = PassthroughSubject<Void, Never>()
    var sessionEncodingCount: Int { sessionPersistence.encodingCount }
    var isRestoringViewState = false
    let followsCurrentBranch: Bool
    private let usesCheckedHistoryScope: Bool
    private let presentationCache: RepositoryPresentationCache?
    private var lastMainHistoryHead: String?
    init(persistsSession: Bool = true, followsCurrentBranch: Bool? = nil, usesCheckedHistoryScope: Bool = false,
         commitHistoryDefaults: UserDefaults = .standard, presentationCache: RepositoryPresentationCache? = nil,
         sidebarState: RepositorySidebarState? = nil) {
        self.persistsSession = persistsSession
        self.presentationCache = presentationCache ?? (persistsSession ? .shared : nil)
        self.commitHistory = CommitMessageHistory(defaults: commitHistoryDefaults)
        self.sidebarState = sidebarState ?? RepositorySidebarState(persistsRecents: persistsSession)
        self.followsCurrentBranch = followsCurrentBranch ?? persistsSession
        self.usesCheckedHistoryScope = usesCheckedHistoryScope
        Self.stores.add(self)
        if !persistsSession, let main = Self.stores.allObjects.first(where: { $0.persistsSession }) {
            applicationActive = main.applicationActive
        }
        if persistsSession { showMergedCommits = UserDefaults.standard.bool(forKey: "history.workspaceShowMergedCommits") }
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
    /// A Log window owns this transient store, not the main workspace session.
    func closeTransientSession() {
        guard !persistsSession else { return }
        cancelBranchSwitchPreparation()
        cancelAutomaticRefresh()
        projectPreparationTask?.cancel(); projectPreparationTask = nil
        recentSyncTask?.cancel(); recentSyncTask = nil
        activationTask?.cancel(); activationTask = nil
        openingTask?.cancel(); openingTask = nil; openingVersion = UUID()
        fileRefresh.stop()
        searchTask?.cancel(); searchTask = nil
        historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
        diffTask?.cancel(); diffTask = nil
        repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
        accessedURL?.stopAccessingSecurityScopedResource(); accessedURL = nil
        repository = nil; repositoryURL = nil; localUnpushedCommitHashes = nil; recentCommitMessages = []
    }
    private func captureViewState() -> RepositoryViewState {
        var value = RepositoryViewState()
        value.commitMessage = commitMessage; value.amend = amend; value.historySearch = historySearch; value.historyAuthor = historyAuthor
        value.historyPath = historyPath; value.historyRef = historyRef; value.selectedPaths = selectedPaths
        value.displaysHistorySelection = displaysHistorySelection
        value.selectedHistoryIDs = selectedHistoryIDs; value.historyComparisonRange = historyComparisonRange; value.auxiliaryHistoryBranch = auxiliaryHistoryBranch
        value.selectedCommit = selectedCommit; value.selectedCommitPath = selectedCommitPath; value.mode = mode; value.fileFilter = fileFilter
        value.stagedDiff = stagedDiff; value.ignoreWhitespace = ignoreWhitespace
        return value
    }
    var sessionChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            $repositoryURL.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $openRepositories.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $commitMessage.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $amend.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $historySearch.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $historyAuthor.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $historyPath.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $historyRef.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $selectedPaths.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $selectedCommit.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $selectedHistoryIDs.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $historyComparisonRange.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $displaysHistorySelection.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $auxiliaryHistoryBranch.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $selectedCommitPath.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $mode.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $fileFilter.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $stagedDiff.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $ignoreWhitespace.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ]).eraseToAnyPublisher()
    }
    func requestSessionSave() { sessionSaveRequests.send() }
    func flushSession(force: Bool = false) {
        if !persistsSession, let owner = workspaceProjects?.sessions.first, owner !== self {
            owner.flushSession(force: force)
            return
        }
        // Closing the last repository must persist the empty session even
        // when restoration is off, or re-enabling it revives the old one.
        guard persistsSession, !isRestoringViewState,
              force || repositoryURL != nil || AuvGitPreferences.restoreRepositories else { return }
        if let path = repositoryURL?.path { session.repositories[path] = captureViewState() }
        if let workspaceProjects {
            for store in workspaceProjects.sessions where !store.isRestoringViewState {
                if let path = store.repositoryURL?.path { session.repositories[path] = store.captureViewState() }
            }
            session.openRepositories = Array(Set(workspaceProjects.sessions.flatMap(\.openRepositories))).sorted()
            session.activeRepository = workspaceProjects.active.repositoryURL?.path
        } else {
            session.openRepositories = openRepositories
            session.activeRepository = repositoryURL?.path ?? (openRepositories.isEmpty ? nil : session.activeRepository)
        }
        sessionPersistence.save(session)
    }
    private func applyViewState(_ value: RepositoryViewState) {
        commitMessage = value.commitMessage; amend = value.amend; historySearch = value.historySearch; historyAuthor = value.historyAuthor
        historyPath = followsCurrentBranch ? nil : value.historyPath; historyRef = followsCurrentBranch ? nil : value.historyRef; selectedPaths = value.selectedPaths
        displaysHistorySelection = followsCurrentBranch ? false : value.displaysHistorySelection ?? false
        selectedHistoryIDs = value.selectedHistoryIDs ?? Set(value.selectedCommit.map { [$0] } ?? []); historyComparisonRange = value.historyComparisonRange; auxiliaryHistoryBranch = value.auxiliaryHistoryBranch
        selectedCommit = value.selectedCommit; selectedCommitPath = value.selectedCommitPath; mode = persistsSession ? "workspace" : value.mode; fileFilter = value.fileFilter
        stagedDiff = value.stagedDiff; ignoreWhitespace = value.ignoreWhitespace
        if followsCurrentBranch { normalizeJournalSelection() }
        else if usesCheckedHistoryScope { normalizeLogSelection() }
    }
    func closeRepositoryTab(_ path: String) {
        guard !isBusy else { return }
        if repositoryURL?.path == path { session.repositories[path] = captureViewState() }
        historyMemoryCache.removeValue(forKey: path)
        openRepositories.removeAll { $0 == path }
        guard repositoryURL?.path == path else { flushSession(force: true); return }
        cancelAutomaticRefresh()
        refreshGate.invalidate()
        repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
        historyTask?.cancel(); detailTask?.cancel(); diffTask?.cancel()
        fileRefresh.stop(); repository = nil; repositoryURL = nil
        files = []; commits = []; localUnpushedCommitHashes = nil; branches = []; remoteNames = []; stashes = []; selectedPaths = []
        selectedCommit = nil
        clearHistoryFileSelection()
        commitMessage = ""; amend = false; recentCommitMessages = []; accessedURL?.stopAccessingSecurityScopedResource(); accessedURL = nil
        let candidates = Array(openRepositories.reversed()); session.activeRepository = candidates.first; flushSession(force: true)
        guard workspaceProjects == nil || workspaceProjects?.active === self else { return }
        Task {
            for candidate in candidates {
                let url = URL(fileURLWithPath: candidate)
                let missing = await Task.detached(priority: .userInitiated) { Self.repositoryRootIsMissing(url) }.value
                guard repository == nil, !isBusy, pendingRepositoryPath == nil,
                      workspaceProjects == nil || workspaceProjects?.active === self else { return }
                if missing { continue }
                await open(url, promptsIfUnavailable: false)
                if (workspaceProjects?.active ?? self).repository != nil { return }
            }
        }
    }
    private var recentPaths: [String] { sidebarState.recentPaths }
    let commandRecords = RepositoryCommandRecords()
    @Published private var userOperationLog: [GitCommandRecord] = []
    /// Recently begun/finished user operations, so command records delivered
    /// after the operation finished (or a new one began) still route home.
    private var recentOperationIDs: [UUID] = []
    private var operationLogCache: (key: String, value: [GitCommandRecord])?
    private var userOperationLogVersion = 0
    /// Summaries and standalone commands merged in global time order.
    /// Child commands of a listed summary are not repeated as rows; they
    /// appear when the summary is expanded. Cached against record versions
    /// so rendering the log does not re-sort on every access.
    var operationLog: [GitCommandRecord] {
        let creation = creationOperation.operationStore
        let key = "\(userOperationLogVersion)/\(commandRecords.version)"
            + "/\(creation?.userOperationLogVersion ?? -1)/\(creation?.commandRecords.version ?? -1)"
        if let operationLogCache, operationLogCache.key == key { return operationLogCache.value }
        let actions = userOperationLog + (creation?.userOperationLog ?? [])
        let summaryIDs = Set(actions.compactMap(\.operationID))
        let details = commandRecords.details(including: creation?.commandRecords).filter {
            !($0.userInitiated && !$0.command.isEmpty && $0.operationID.map(summaryIDs.contains) == true)
        }
        var seen = Set<UUID>()
        let value = (actions + details)
            .filter { seen.insert($0.id).inserted }
            .sorted {
                if $0.inProgress != $1.inProgress { return $0.inProgress }
                return $0.date > $1.date
            }
        operationLogCache = (key, value)
        return value
    }
    func detailsEvicted(for operation: GitCommandRecord) -> Bool {
        commandRecords.detailsEvicted(for: operation)
            || (creationOperation.operationStore?.commandRecords.detailsEvicted(for: operation) ?? false)
    }
    func clearOperationLog() {
        userOperationLog = []
        commandRecords.clear()
        operationLogCache = nil
        creationOperation.operationStore?.clearOperationLog()
    }
    @Published private var latestOperationKey: String?
    @Published private var latestOperationName = ""
    var hasLatestOperation: Bool { latestOperationKey != nil }
    private var operationStarted = Date()
    private(set) var currentUserOperationID = UUID()
    private var userOperationCancel: (() -> Void)?
    private var userOperationTaskID: UUID?
    private var networkPreflightID: UUID?
    @Published private(set) var canCancelUserOperation = false
    /// Cancel the in-flight user operation (network operations included);
    /// GitProcess terminates the whole Git process group.
    func cancelUserOperation() {
        guard canCancelUserOperation else { return }
        userOperationCancel?()
    }
    func registerUserOperationTask(_ task: Task<Void, Never>, operationID: UUID) {
        registerUserOperationCancellation(operationID: operationID) { task.cancel() }
    }
    func registerUserOperationCancellation(operationID: UUID, cancel: @escaping () -> Void) {
        userOperationCancel = cancel
        userOperationTaskID = operationID
        canCancelUserOperation = true
    }
    func clearUserOperationTask(operationID: UUID) {
        guard userOperationTaskID == operationID else { return }
        userOperationCancel = nil
        userOperationTaskID = nil
        canCancelUserOperation = false
    }
    @Published private(set) var liveProgress: NetworkProgress?
    private var progressOperationID: UUID?
    private var progressRepository: URL?
    var visibleProgress: NetworkProgress? {
        if !isBusy, creationOperation.busy { return creationOperation.operationStore?.visibleProgress }
        return progressRepository == repositoryURL ? liveProgress : nil
    }
    var footerStatus: String {
        if !isBusy, creationOperation.busy, let runner = creationOperation.operationStore { return runner.footerStatus }
        if let liveProgress, progressRepository == repositoryURL {
            let detail = Self.progressDetail(liveProgress.message)
            return detail.isEmpty ? status : detail
        }
        if !hasLatestOperation, error == nil, statusKey == "Refreshed · %@ changes · %@ staged" {
            return L10n.text("Refreshed", table: "OperationLog")
        }
        return displayStatus
    }
    static func progressDetail(_ message: String) -> String {
        if message.hasPrefix("remote: ") { return L10n.text("remote", table: "OperationLog") + ": " + progressDetail(String(message.dropFirst(8))) }
        if let colon = message.firstIndex(of: ":"),
           let label = L10n.translation(String(message[..<colon]), table: "OperationLog", language: L10n.language) {
            return label + message[colon...]
        }
        return OperationFailure.display(message)
    }
    var displayStatus: String {
        if let error { return hasLatestOperation ? status + ": " + error : error }
        return status
    }
    func commands(for operation: GitCommandRecord) -> [GitCommandRecord] {
        commandRecords.commands(for: operation, including: creationOperation.operationStore?.commandRecords)
    }
    func adoptCreationResult(from runner: RepositoryStore, previousOperationID: UUID) {
        guard !isBusy, currentUserOperationID == previousOperationID else { return }
        latestOperationName = runner.latestOperationName; latestOperationKey = runner.latestOperationKey
        errorMessage = runner.errorMessage
    }
    func beginUserOperation(_ name: String) {
        liveProgress = nil; progressOperationID = nil; progressRepository = nil
        currentUserOperationID = UUID(); operationStarted = Date(); latestOperationName = name; latestOperationKey = "%@…"; errorMessage = nil
        rememberOperationID(currentUserOperationID)
        // In-progress placeholder so the log shows what is running; finish
        // replaces it with the final summary under the same operation id.
        let placeholder = GitCommandLog.userOperation(directory: repositoryURL,
            name: name, started: operationStarted, operationID: currentUserOperationID, inProgress: true)
        prependSummary(placeholder)
    }
    private func rememberOperationID(_ id: UUID) {
        if !recentOperationIDs.contains(id) {
            recentOperationIDs.append(id)
            if recentOperationIDs.count > 32 { recentOperationIDs.removeFirst(recentOperationIDs.count - 32) }
        }
    }
    private func prependSummary(_ record: GitCommandRecord) {
        let evicted = RepositoryCommandRecords.prepend(record, to: &userOperationLog,
            limit: RepositoryCommandRecords.userLimit, byteLimit: 16 * 1024 * 1024)
        userOperationLogVersion += 1
        // Children of evicted summaries are pruned, not left as orphans.
        commandRecords.pruneChildren(ofOperationIDs: Set(evicted.compactMap(\.operationID)))
    }
    func progressHandler(for repository: GitRepository, operationID: UUID) -> @Sendable (NetworkProgress) -> Void {
        progressOperationID = operationID; progressRepository = repository.url
        return { [weak self] event in
            Task { @MainActor in self?.receiveProgress(event, repository: repository, operationID: operationID) }
        }
    }
    func receiveProgress(_ event: NetworkProgress, repository: GitRepository, operationID: UUID) {
        guard progressOperationID == operationID, currentUserOperationID == operationID,
              self.repository === repository, isBusy else { return }
        liveProgress = event
    }
    /// `divertedNote` finishes an operation that neither succeeded, failed
    /// nor was cancelled by the user (e.g. push diverted into a force-push
    /// confirmation); the note is shown in the summary instead of a
    /// misleading Cancelled/Completed outcome.
    func finishUserOperation(_ name: String, repository: GitRepository, failure: Error? = nil, reportInCurrentWindow: Bool = false, divertedNote: String? = nil) {
        liveProgress = nil; progressOperationID = nil; progressRepository = nil
        let cancelled = failure is CancellationError
            || (failure as? PullRecoveryFailure)?.cancelled == true
        let message = cancelled ? nil : failure.map { GitCommandLog.redact($0.localizedDescription) }
        let record = GitCommandLog.userOperation(directory: repository.url, name: name, started: operationStarted, error: message,
            cancelled: cancelled, operationID: currentUserOperationID, output: divertedNote ?? "")
        rememberOperationID(currentUserOperationID)
        if let index = userOperationLog.firstIndex(where: { $0.inProgress && $0.operationID == currentUserOperationID }) {
            userOperationLog[index] = record
            userOperationLogVersion += 1
        } else {
            prependSummary(record)
        }
        // The summary is the single record of this failure; drop any
        // application-failure row the same error produced on its way here.
        if let message {
            commandRecords.removeApplicationFailures(message: message, directory: repository.url.path, since: operationStarted)
        }
        guard reportInCurrentWindow || self.repository === repository else { return }
        latestOperationName = name
        latestOperationKey = cancelled ? "%@ cancelled" : (failure == nil ? "%@ completed" : "%@ failed")
        if let failure, !cancelled { report(failure) }
    }
    @Published var files: [GitFile] = []
    @Published var filesGeneration = UUID()
    @Published var branches: [GitBranch] = []
    @Published var remoteNames: [String] = []
    @Published var stashes: [GitStash] = []
    @Published var branch = ""
    @Published var commits: [GitCommit] = []
    @Published var localUnpushedCommitHashes: Set<String>?
    @Published private(set) var commitFiles: [GitCommitFile] = []
    @Published var selectedPaths: Set<String> = []
    @Published private(set) var automaticallySelectedPath: String?
    @Published private(set) var initialWorkspaceSelectionReady = false
    @Published var historyNavigationGeneration = UUID()
    @Published var historyStashRef: String?
    @Published var historyStashHash: String?
    private var historyFileDetails: (source: HistoryFileSource, untracked: Set<String>)?
    @Published var staticPreview: FileComparisonSnapshot?
    @Published var displaysHistorySelection = false
    var isHistoryDiff: Bool { !followsCurrentBranch && (mode == "history" || displaysHistorySelection) }
    private var historyUsesLocalEndpoints: Bool {
        selectedHistoryIDs.contains(HistoryEndpoint.index.id) || selectedHistoryIDs.contains(HistoryEndpoint.workingTree.id)
    }
    @Published var selectedHistoryIDs: Set<String> = []
    @Published var historyComparisonRange: HistoryComparisonRange?
    @Published var auxiliaryHistoryBranch: String?
    private var historySelectionTask: Task<Void, Never>?
    private var historySelectionVersion = UUID()
    @Published private(set) var graphHeadCommitID: String?
    var graphRepositoryIdentity: UUID { repoVersion }
    var historyVirtualRows: [HistoryVirtualRow] { followsCurrentBranch || usesCheckedHistoryScope || repository == nil || historyPath != nil || historyStashHash != nil ? [] : [.workingTree, .index] }
    @Published var selectedCommit: String? {
        didSet {
            if let selectedCommit, !selectedHistoryIDs.contains(selectedCommit) {
                selectedHistoryIDs = []; historyComparisonRange = nil
                historySelectionTask?.cancel(); historySelectionVersion = UUID()
                detailTask?.cancel(); detailVersion = UUID()
                if !followsCurrentBranch { diffTask?.cancel(); diffVersion = UUID() }
            } else if selectedCommit == nil {
                selectedHistoryIDs = []; historyComparisonRange = nil
                historySelectionTask?.cancel(); historySelectionVersion = UUID()
                detailTask?.cancel(); detailVersion = UUID()
                if !followsCurrentBranch { diffTask?.cancel(); diffVersion = UUID() }
            }
        }
    }
    @Published var selectedCommitPath: String?
    @Published var mode = "workspace"
    var showsWorkspaceTree = false
    @Published var stagedDiff = false
    @Published var ignoreWhitespace = false
    @Published private var diffRevisionFilename: String?
    @Published private var diffLeftRevision: String?
    @Published private var diffRightRevision: String?
    var diffLeftRevisionTitle: String? { formattedRevisionTitle(diffLeftRevision) }
    var diffRightRevisionTitle: String? { formattedRevisionTitle(diffRightRevision) }
    private func formattedRevisionTitle(_ revision: String?) -> String? {
        guard let revision, let name = diffRevisionFilename else { return nil }
        let title: String
        switch revision {
        case "$index": title = L10n.text("index", table: "Files")
        case "$worktree": title = L10n.text("workspace", table: "Files")
        case "$empty": title = historyRefinementText("Empty tree")
        default: title = revision
        }
        return name + " - " + title
    }
    @Published var diffText = ""
    @Published var conflictPreview: FileComparisonSnapshot?
    @Published private var diffTitleKey = "Select a file to view changes"
    @Published private var diffTitleArguments: [String] = []
    var diffTitle: String { L10n.text(diffTitleKey, arguments: diffTitleArguments.map { $0 as CVarArg }) }
    @Published var fileFilter = ""
    @Published var historySearch = ""
    @Published var historyAuthor = ""
    @Published var showMergedCommits = false
    @Published var historyPath: String?
    @Published var historyRef: String?
    @Published var checkedHistoryRefs: Set<String>?
    var visibleHistoryRemoteBranchNames: Set<String> {
        HistoryBranchScope.remoteBranchNames(in: followsCurrentBranch ? [] : checkedHistoryRefs ?? [], branches: branches)
    }
    @Published var historyPinnedCommit: String?
    @Published var commitMessage = ""
    @Published var recentCommitMessages: [String] = []
    @Published var workspaceCommitRequest: WorkspaceCommitRequest?
    @Published var amend = false
    @Published var isBusy = false
    @Published var loadingDiff = false
    @Published var loadingHistory = false
    @Published var hasMore = false
    @Published private var statusKey = "Open a Git repository to begin"
    @Published private var statusArguments: [String] = []
    var status: String { latestOperationKey.map { L10n.text($0, arguments: [operationName(latestOperationName)]) } ?? L10n.text(statusKey, arguments: statusArguments.map { operationName($0) as CVarArg }) }
    @Published private var errorMessage: String?
    @Published private(set) var workspaceStatusFailure: String?
    var error: String? {
        get { errorMessage.map(OperationFailure.display) }
        set { errorMessage = newValue }
    }
    @Published private var activityRecords: [(date: Date?, operation: String?, error: String?)] = []
    private func recordActivity(date: Date?, operation: String?, error: String?) {
        activityRecords.insert((date, operation, error), at: 0)
        if activityRecords.count > 200 { activityRecords.removeLast(activityRecords.count - 200) }
    }
    var activity: [String] {
        activityRecords.map { record in
            if let operation = record.operation, let date = record.date {
                return "\(date.formatted(Date.FormatStyle(date: .omitted, time: .standard).locale(L10n.locale)))  " + L10n.text("%@ completed", arguments: [operationName(operation)])
            }
            return OperationFailure.display(record.error ?? "")
        }
    }
    private func setStatus(_ key: String, arguments: [String] = []) { if statusKey != key { statusKey = key }; if statusArguments != arguments { statusArguments = arguments } }
    private func setDiffTitle(_ key: String, arguments: [String] = []) { if diffTitleKey != key { diffTitleKey = key }; if diffTitleArguments != arguments { diffTitleArguments = arguments } }
    private func operationName(_ name: String) -> String { L10n.text(name) }
    private var restored = false
    private var repoVersion = UUID()
    private var diffVersion = UUID()
    private var diffTask: Task<Void, Never>?
    private var historyTask: Task<Bool, Never>?
    private var detailTask: Task<Void, Never>?
    private var incomingHistory: [GitCommit] = []
    private var incomingHistoryHasMore = true
    private var historyVersion = UUID()
    private var selectFirstHistoryCommit = false
    private var historyMemoryCache = HistoryMemoryCache()
    private var loadedHistoryPageSource: HistoryPageSource?
    var currentHistoryScope: HistoryQuery {
        let cacheKey = [historySearch, historyAuthor, String(describing: historyPath), String(describing: historyRef),
                        String(describing: historyPinnedCommit), String(describing: historyStashHash),
                        String(showMergedCommits), auxiliaryHistoryBranch ?? ""] + (checkedHistoryRefs?.sorted() ?? [])
        let usesNormalScope = historyPinnedCommit == nil && historyStashHash == nil && historyRef?.hasPrefix("refs/tags/") != true
        let refs: [String]?
        let stashHashes: [String]
        if followsCurrentBranch {
            refs = HistoryAuxiliaryBranch.validated(auxiliaryHistoryBranch, branches: branches).map { ["HEAD", $0] }
            stashHashes = stashes.map(\.hash)
        } else if usesNormalScope {
            refs = checkedHistoryRefs.map { HistoryBranchScope.revisionRefs($0, branches: branches, stashes: stashes) }
            stashHashes = HistoryBranchScope.selectedStashHashes(checkedHistoryRefs ?? [HistoryBranchScope.allStashes], stashes: stashes)
        } else {
            refs = nil
            stashHashes = []
        }
        let ref = followsCurrentBranch ? (HistoryAuxiliaryBranch.validated(auxiliaryHistoryBranch, branches: branches) == nil ? "HEAD" : nil) : (usesNormalScope && checkedHistoryRefs != nil ? nil : (historyPinnedCommit ?? historyRef))
        let incoming = usesNormalScope && historyPath == nil ? visibleHistoryRemoteBranchNames.map { "refs/remotes/" + $0 }.sorted() : nil
        return HistoryQuery(cacheKey: cacheKey, search: historySearch, author: historyAuthor,
                            path: followsCurrentBranch ? nil : historyPath, ref: ref, refs: refs,
                            firstParent: followsCurrentBranch && !showMergedCommits, stashHashes: stashHashes,
                            includeRecyclable: !followsCurrentBranch && usesNormalScope && checkedHistoryRefs?.contains(HistoryBranchScope.recyclable) == true,
                            incomingRefs: incoming,
                            retainsSelectedCommit: !followsCurrentBranch)
    }
    private var historyRestoreDepth: Int?
    private var openingFallback: (repository: GitRepository?, url: URL?, snapshot: HistoryMemorySnapshot)?
    private var publishedOpeningVersion: UUID?
    private var openingRepositoryPath: String?
    @Published private(set) var pendingRepositoryPath: String?
    struct UnavailableRepository: Identifiable, Equatable {
        let path: String
        var directoryToInitialize: URL? = nil
        var id: String { path }
    }
    @Published var unavailableRepository: UnavailableRepository?
    var highlightedRepositoryPath: String? { pendingRepositoryPath ?? repositoryURL?.path }
    private var openingVersion = UUID()
    private var openingTask: Task<Void, Never>?
    var canOpenRepository: Bool { workspaceProjects != nil || !isBusy || openingRepositoryPath != nil }
    private var recentSyncTask: Task<Void, Never>?
    private var recentSyncDate = Date.distantPast
    private var immediateRemoteSyncPaths: [String] = []
    var nextRemoteSync: [String: Date] = [:]
    private static let stores = NSHashTable<RepositoryStore>.weakObjects()
    private var refreshGate = RepositoryRefreshGate()
    private var displayedDiffIdentity: String?
    private var detailVersion = UUID()
    private var searchTask: Task<Void, Never>?
    private var historyLoadedCount = 0
    var selectedFile: GitFile? { files.first { $0.path == selectedPaths.sorted().first } }
    func usesStagedDiff(for file: GitFile) -> Bool {
        file.isStaged && (!file.isUnstaged || stagedDiff)
    }
    var effectiveStagedDiff: Bool { selectedFile.map { usesStagedDiff(for: $0) } ?? stagedDiff }
    var filteredFiles: [GitFile] { files.filter { fileFilter.isEmpty || AuvGitPreferences.matches($0.path, query: fileFilter) } }
    var stagedCount: Int { files.filter { $0.isStaged && !$0.isConflict }.count }

    func restore() async {
        guard !restored else { return }; restored = true
        defer { refreshRecentRepositoryStates() }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--repo"), args.indices.contains(i + 1) {
            await open(URL(fileURLWithPath: args[i + 1]), promptsIfUnavailable: false)
        } else if AuvGitPreferences.restoreRepositories {
            let candidates = session.restorationCandidates().isEmpty ? recentPaths : session.restorationCandidates()
            var failures: [String] = []
            for path in candidates where !sidebarState.isOrdinaryProject(path) {
                await open(URL(fileURLWithPath: path), promptsIfUnavailable: false)
                if repository != nil { break }
                failures.append(path)
            }
            if !failures.isEmpty { errorMessage = sessionText("Unavailable repositories") + "\n" + failures.joined(separator: "\n") }
        }
    }
    private func defaultViewState() -> RepositoryViewState {
        var value = RepositoryViewState(); value.mode = persistsSession || followsCurrentBranch ? "workspace" : "history"; return value
    }
    func clearRecentRepositories() { sidebarState.clearRecents() }
    private func registerRepositoryPaths(_ paths: [String]) {
        for path in paths {
            let url = URL(fileURLWithPath: path)
            if !openRepositories.contains(where: { RepositoryLocation.matches(URL(fileURLWithPath: $0), url) }) { openRepositories.append(path) }
        }
        let added = sidebarState.registerRecentPaths(paths)
        if !added.isEmpty {
            let owner = workspaceProjects?.sessions.first(where: { $0.persistsSession }) ?? self
            owner.refreshRecentRepositoryStates(addedPaths: added)
        }
    }
    func clearSessionDrafts() {
        session.repositories = [:]; commitMessage = ""; amend = false
        sessionPersistence.clear()
        flushSession()
    }
    func chooseRepository() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = L10n.text("Open Repository"); panel.message = L10n.text("Choose a project folder")
        if panel.runModal() == .OK, let url = panel.url { Task { await open(url) } }
    }
    @discardableResult
    func requestOpen(_ url: URL, promptsIfUnavailable: Bool = true) -> Task<Void, Never>? {
        if let workspaceProjects {
            return workspaceProjects.open(url, from: self, promptsIfUnavailable: promptsIfUnavailable)
        }
        return requestOpenInSession(url, promptsIfUnavailable: promptsIfUnavailable)
    }
    @discardableResult
    func requestOpenInSession(_ url: URL, promptsIfUnavailable: Bool = true) -> Task<Void, Never>? {
        pauseProjectPreparation()
        guard canOpenRepository else { return nil }
        cancelBranchSwitchPreparation()
        openingTask?.cancel()
        let version = UUID(); openingVersion = version
        let path = url.standardizedFileURL.path
        let task: Task<Void, Never>
        if !isBusy, let current = repositoryURL, current.standardizedFileURL.path != path, historyMemoryCache[path] == nil {
            task = Task {
                let same = await Task.detached(priority: .userInitiated) { RepositoryLocation.matches(url, current) }.value
                guard !Task.isCancelled, openingVersion == version, canOpenRepository else {
                    if openingVersion == version { openingTask = nil }
                    return
                }
                // Decode before changing observed state so a disk hit paints the target only once.
                if !same, let saved = await loadSavedPresentation(url) {
                    guard !Task.isCancelled, openingVersion == version, canOpenRepository else { return }
                    if historyMemoryCache[path] == nil {
                        storeHistorySnapshot(saved.snapshot, for: path, treeIfMissing: saved.tree, persist: false)
                    }
                }
                guard !Task.isCancelled, openingVersion == version, canOpenRepository else { return }
                beginOpeningPresentation(url, version: version, isCurrentLocation: same)
                await performOpen(url, version: version, promptsIfUnavailable: promptsIfUnavailable)
            }
        } else {
            beginOpeningPresentation(url, version: version, isCurrentLocation: repositoryURL?.standardizedFileURL.path == path)
            task = Task { await performOpen(url, version: version, promptsIfUnavailable: promptsIfUnavailable) }
        }
        openingTask = task
        return task
    }
    private func beginOpeningPresentation(_ url: URL, version: UUID, isCurrentLocation: Bool) {
        unavailableRepository = nil
        pendingRepositoryPath = url.path
        let path = url.standardizedFileURL.path
        if isBusy || !isCurrentLocation {
            cancelAutomaticRefresh()
            if openingFallback == nil { openingFallback = (repository, repositoryURL, currentHistorySnapshot()) }
            if let current = repositoryURL?.path, !isBusy {
                session.repositories[current] = captureViewState()
                cacheCurrentHistory(for: current)
            }
            flushSession()
            refreshGate.invalidate()
            repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
            historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
            diffTask?.cancel(); diffTask = nil
            fileRefresh.stop(); searchTask?.cancel()
            openingRepositoryPath = url.path; isRestoringViewState = true; isBusy = true
            errorMessage = nil; latestOperationKey = nil; setStatus("Opening repository…")
            if let snapshot = historyMemoryCache[path] {
                repository = GitRepository(url: URL(fileURLWithPath: path)); repositoryURL = repository?.url
                restoreHistorySnapshot(snapshot)
                publishedOpeningVersion = version
            }
        }
    }
    func open(_ url: URL, promptsIfUnavailable: Bool = true) async {
        guard let task = requestOpen(url, promptsIfUnavailable: promptsIfUnavailable) else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    @discardableResult
    func initializeProject(_ request: UnavailableRepository) -> Task<Void, Never>? {
        guard request == unavailableRepository, let directory = request.directoryToInitialize, !isBusy else { return nil }
        unavailableRepository = nil
        isBusy = true
        return Task { await finishProjectInitialization(directory) }
    }

    private func finishProjectInitialization(_ directory: URL) async {
        let accessed = directory.startAccessingSecurityScopedResource()
        defer { if accessed { directory.stopAccessingSecurityScopedResource() } }
        do {
            do {
                let existing = try await GitRepository.open(directory)
                guard RepositoryLocation.matches(existing.url, directory) else {
                    throw GitError("The selected folder now belongs to another Git repository.")
                }
            } catch let error as GitError where error.isOutsideRepository && Self.repositoryRootIsMissing(directory) {
                _ = try await GitRepository.initialize(at: directory, createDirectory: false)
            }
            isBusy = false
            if let task = requestOpenInSession(directory, promptsIfUnavailable: false) { await task.value }
        } catch {
            isBusy = false
            report(error)
        }
    }

    private func performOpen(_ url: URL, version: UUID, promptsIfUnavailable: Bool) async {
        guard openingVersion == version else { return }
        var selectedURL = url
        if let data = UserDefaults.standard.data(forKey: "bookmark:" + url.path) {
            var stale = false
            if let restored = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale) { selectedURL = restored }
        }
        let accessed = selectedURL.startAccessingSecurityScopedResource()
        var completed = false
        defer { if !completed, accessed { selectedURL.stopAccessingSecurityScopedResource() } }
        let ordinary = sidebarState.isOrdinaryProject(url.path)
        let registered = recentPaths.contains(url.path) || openRepositories.contains(url.path) || repositoryURL?.path == url.path
        var missing = false
        if registered {
            let root = selectedURL
            missing = await Task.detached(priority: .userInitiated) {
                ordinary ? !Self.isProjectDirectory(root) : Self.repositoryRootIsMissing(root)
            }.value
        }
        guard openingVersion == version, !Task.isCancelled else {
            if openingVersion == version { restoreInterruptedOpening(); pendingRepositoryPath = nil; openingTask = nil }
            return
        }
        if registered, missing {
            restoreInterruptedOpening()
            pendingRepositoryPath = nil; openingTask = nil
            report(GitError("fatal: not a git repository (or any of the parent directories): .git"))
            if promptsIfUnavailable { unavailableRepository = UnavailableRepository(path: url.path) }
            return
        }
        if !isBusy, !isRestoringViewState, let repository,
           RepositoryLocation.matches(url, repository.url) {
            defer { if openingVersion == version { pendingRepositoryPath = nil; openingTask = nil } }
            await refreshFileStatus()
            await registerLinkedWorktrees(in: repository, opening: version)
            return
        }
        if openingFallback == nil { openingFallback = (repository, repositoryURL, currentHistorySnapshot()) }
        let fallback = openingFallback!
        if let path = repositoryURL?.path, !isBusy {
            session.repositories[path] = captureViewState()
            cacheCurrentHistory(for: path)
        }
        if openingRepositoryPath != url.path {
            cancelAutomaticRefresh()
            flushSession()
            refreshGate.invalidate()
            repoVersion = UUID(); historyVersion = UUID(); detailVersion = UUID(); diffVersion = UUID()
            historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
            diffTask?.cancel(); diffTask = nil
            fileRefresh.stop(); searchTask?.cancel()
            openingRepositoryPath = url.path
            isRestoringViewState = true
            isBusy = true; errorMessage = nil; latestOperationKey = nil; setStatus("Opening repository…")
        }
        var needsWorkspaceComparison = false
        defer {
            if openingVersion == version {
                if !completed {
                    repository = fallback.repository; repositoryURL = fallback.url
                    restoreHistorySnapshot(fallback.snapshot)
                    if let root = fallback.url { observeRepository(root) }
                    if errorMessage == nil { setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)]) }
                }
                openingRepositoryPath = nil; pendingRepositoryPath = nil; isBusy = false
                isRestoringViewState = false; openingTask = nil; openingFallback = nil; flushSession()
                publishedOpeningVersion = nil
            }
        }
        do {
            guard !Task.isCancelled else { return }
            if historyMemoryCache[selectedURL.path] == nil, let saved = await loadSavedPresentation(selectedURL) {
                guard !Task.isCancelled, openingVersion == version else { return }
                if historyMemoryCache[selectedURL.path] == nil {
                    storeHistorySnapshot(saved.snapshot, for: selectedURL.path, treeIfMissing: saved.tree, persist: false)
                }
            }
            var cachedPath: String? = historyMemoryCache[selectedURL.standardizedFileURL.path] != nil ? selectedURL.standardizedFileURL.path : nil
            if cachedPath == nil {
                let paths = historyMemoryCache.paths, root = selectedURL
                cachedPath = await Task.detached(priority: .userInitiated) {
                    paths.first { RepositoryLocation.matches(URL(fileURLWithPath: $0), root) }
                }.value
                guard !Task.isCancelled, openingVersion == version else { return }
            }
            let repo: GitRepository
            if let cachedPath, let snapshot = historyMemoryCache[cachedPath] {
                // Publish the known root before validation; cached content stays read-only until fresh reads finish.
                if publishedOpeningVersion == version, let published = repository, published.url.path == cachedPath {
                    repo = published
                } else {
                    repo = GitRepository(url: URL(fileURLWithPath: cachedPath))
                    repository = repo; repositoryURL = repo.url
                    restoreHistorySnapshot(snapshot)
                    automaticallySelectedPath = nil; initialWorkspaceSelectionReady = true
                }
                let validated = try await GitRepository.open(selectedURL)
                guard !Task.isCancelled, openingVersion == version else { return }
                guard RepositoryLocation.matches(validated.url, repo.url) else {
                    throw GitError("fatal: not a git repository (or any of the parent directories): .git")
                }
                needsWorkspaceComparison = await refreshOpeningRepository(repo, version: version)
                guard !Task.isCancelled, openingVersion == version else { return }
                guard repository != nil else { throw GitError(errorMessage ?? "Could not open repository") }
                if needsWorkspaceComparison { loadingDiff = true }
            } else {
                repo = try await GitRepository.open(selectedURL)
                guard !Task.isCancelled, openingVersion == version else { return }
                if registered, !RepositoryLocation.matches(repo.url, selectedURL) {
                    throw GitError("fatal: not a git repository (or any of the parent directories): .git")
                }
                let prepared = try await prepareRepositoryView(repo, viewState: session.repositories[repo.url.path] ?? session.repositories[url.path] ?? defaultViewState(),
                    loadsWorkspaceComparison: !followsCurrentBranch, includesTree: showsWorkspaceTree,
                    onFileStatus: { [weak self] prepared in
                        // An empty main panel can show status immediately. Keep an existing
                        // project's complete presentation intact during an uncached switch.
                        guard let self, self.followsCurrentBranch, fallback.repository == nil,
                              !Task.isCancelled, self.openingVersion == version else { return }
                        self.repository = repo; self.repositoryURL = repo.url
                        self.restoreHistorySnapshot(prepared.currentHistorySnapshot())
                        self.initialWorkspaceSelectionReady = prepared.initialWorkspaceSelectionReady
                    })
                defer { prepared.closeTransientSession() }
                guard !Task.isCancelled, openingVersion == version else { return }
                repository = repo; repositoryURL = repo.url
                restoreHistorySnapshot(prepared.currentHistorySnapshot())
                needsWorkspaceComparison = followsCurrentBranch && mode == "workspace" && selectedFile != nil
                loadingDiff = needsWorkspaceComparison
                automaticallySelectedPath = prepared.automaticallySelectedPath
                initialWorkspaceSelectionReady = prepared.initialWorkspaceSelectionReady
            }
            guard !Task.isCancelled, openingVersion == version else { return }
            accessedURL?.stopAccessingSecurityScopedResource(); accessedURL = accessed ? selectedURL : nil
            completed = true; openingFallback = nil
            recentCommitMessages = commitHistory.messages(for: repo.url)
            registerRepositoryPaths([repo.url.path])
            sidebarState.markInitialized(url.path)
            if persistsSession, let data = try? selectedURL.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) { UserDefaults.standard.set(data, forKey: "bookmark:" + repo.url.path) }
            setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)])
            openingRepositoryPath = nil; pendingRepositoryPath = nil; isBusy = false; isRestoringViewState = false
            cacheCurrentHistory(for: repo.url.path)
            observeRepository(repo.url)
            let owner = workspaceProjects?.sessions.first ?? self
            owner.refreshRecentRepositoryStates()
            if persistsSession { prepareRecentProjects() }
            if needsWorkspaceComparison {
                await loadDiff()
                guard !Task.isCancelled, openingVersion == version else { return }
                cacheCurrentHistory(for: repo.url.path)
            }
            await registerLinkedWorktrees(in: repo, opening: version)
        } catch {
            if openingVersion == version, !Task.isCancelled, !(error is CancellationError) {
                if promptsIfUnavailable, (!registered || ordinary), (error as? GitError)?.isOutsideRepository == true,
                   Self.isProjectDirectory(selectedURL), Self.repositoryRootIsMissing(selectedURL) {
                    let path = url.standardizedFileURL.path
                    sidebarState.markOrdinaryProject(path)
                    registerRepositoryPaths([path])
                    unavailableRepository = UnavailableRepository(path: path, directoryToInitialize: selectedURL)
                    return
                }
                report(error)
                if registered, promptsIfUnavailable {
                    let missing = await Task.detached(priority: .userInitiated) { Self.repositoryRootIsMissing(selectedURL) }.value
                    if missing, openingVersion == version, !Task.isCancelled { unavailableRepository = UnavailableRepository(path: url.path) }
                }
            }
        }
    }
    nonisolated private static func isProjectDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
    private func registerLinkedWorktrees(in repository: GitRepository, opening version: UUID) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && openingVersion == version && self.repository === repository
        }
        guard isCurrent(), let worktrees = try? await repository.worktrees() else { return }
        var linkedPaths: [String] = []
        for worktree in worktrees {
            guard isCurrent() else { return }
            if let linked = await repository.openWorktreeIfAvailable(worktree), linked !== repository {
                linkedPaths.append(linked.url.path)
            }
        }
        if isCurrent() { registerRepositoryPaths(linkedPaths) }
    }

    private func loadSavedPresentation(_ url: URL) async -> (snapshot: HistoryMemorySnapshot, tree: [WorkspaceFileNode]?)? {
        guard followsCurrentBranch, let presentationCache, let saved = await presentationCache.load(repository: url),
              !Task.isCancelled else { return nil }
        var viewState = session.repositories[url.path] ?? defaultViewState()
        let request = WorkspaceFilePreparation(repository: url.path, files: saved.files, ignoredPaths: [], filter: viewState.fileFilter,
            filterCase: UserDefaults.standard.string(forKey: "preferences.filterCase") ?? "insensitive", category: .all,
            showHidden: UserDefaults.standard.object(forKey: "workspace.showHiddenFiles") as? Bool ?? true,
            showIgnored: false, sort: [.init(column: .path, ascending: true)])
        let prepared: WorkspaceFilePreparation.Result?
        if showsWorkspaceTree, saved.tree != nil, request.showHidden, request.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // An unfiltered tree already has its rows; the files pane prepares counts and table rows independently.
            prepared = WorkspaceFilePreparationCache.shared.cached(request)
        } else if let hit = WorkspaceFilePreparationCache.shared.cached(request) {
            prepared = hit
        } else {
            // Publish the snapshot first so history/branches/commit layout
            // overlaps file preparation instead of serializing after it.
            // The files pane shows no rows (never the previous repository's)
            // until preparation lands in the cache and its own task picks
            // it up; the duplicate prepare runs on another core.
            Task.detached(priority: .userInitiated) { _ = try? WorkspaceFilePreparationCache.shared.prepare(request) }
            prepared = nil
        }
        guard !Task.isCancelled else { return nil }
        if session.repositories[url.path] == nil {
            viewState.selectedCommit = saved.commits.first?.hash
            if let file = prepared?.rows.first?.file ?? saved.files.first(where: { $0.path == saved.diffFilename }) ?? saved.files.first {
                viewState.selectedPaths = [file.path]
                viewState.stagedDiff = file.isStaged && !file.isUnstaged
            }
        }
        let snapshot = HistoryMemorySnapshot(files: saved.files, filesGeneration: UUID(), branches: saved.branches, remoteNames: saved.remoteNames ?? [], branch: saved.branch,
            stashes: saved.stashes, observedState: saved.observedState, historyState: saved.historyState, mainHistoryHead: saved.mainHistoryHead,
            historyScope: saved.historyScope, commits: saved.commits, loadedCount: saved.loadedCount, hasMore: saved.hasMore,
            localUnpushedCommitHashes: saved.localUnpushedCommitHashes, viewState: viewState, commitFiles: saved.commitFiles,
            diffText: saved.diffText, staticPreview: nil, conflictPreview: nil,
            diffIdentity: saved.diffText.isEmpty ? nil : saved.diffIdentity, diffFilename: saved.diffFilename, diffLeft: saved.diffLeft,
            diffRight: saved.diffRight, diffTitle: saved.diffTitle, diffArguments: saved.diffArguments, retainedBytes: saved.diffText.utf8.count,
            workspaceStatusFailure: saved.workspaceStatusFailure, graphHeadCommitID: saved.graphHeadCommitID)
        return (snapshot, saved.tree)
    }
    private func prepareRepositoryView(_ repo: GitRepository, viewState: RepositoryViewState, loadsWorkspaceComparison: Bool, includesTree: Bool,
                                       onFileStatus: ((RepositoryStore) -> Void)? = nil) async throws -> RepositoryStore {
        let prepared = RepositoryStore(persistsSession: false, followsCurrentBranch: followsCurrentBranch, usesCheckedHistoryScope: usesCheckedHistoryScope)
        var completed = false
        defer { if !completed { prepared.closeTransientSession() } }
        prepared.repository = repo; prepared.repositoryURL = repo.url
        prepared.isRestoringViewState = true; prepared.isBusy = true
        prepared.showMergedCommits = showMergedCommits
        prepared.applyViewState(viewState)
        prepared.selectFirstHistoryCommit = followsCurrentBranch
        await prepared.refresh(opening: true, loadsWorkspaceComparison: loadsWorkspaceComparison, onFileStatus: onFileStatus)
        if !followsCurrentBranch, let hash = prepared.selectedCommit,
           (try? await repo.workflowRevision(hash)) != nil {
            let path = prepared.selectedCommitPath
            await prepared.loadCommitFiles()
            if let path, prepared.commitFiles.contains(where: { $0.path == path }) {
                prepared.selectedCommitPath = path; await prepared.loadDiff()
            }
        }
        try Task.checkCancellation()
        guard prepared.repository != nil else { throw GitError(prepared.errorMessage ?? "Could not open repository") }
        let request = WorkspaceFilePreparation(repository: repo.url.path, files: prepared.files, ignoredPaths: [], filter: prepared.fileFilter,
            filterCase: UserDefaults.standard.string(forKey: "preferences.filterCase") ?? "insensitive", category: .all,
            showHidden: UserDefaults.standard.object(forKey: "workspace.showHiddenFiles") as? Bool ?? true,
            showIgnored: false, sort: [.init(column: .path, ascending: true)])
        let rows = Task.detached(priority: .userInitiated) { try WorkspaceFilePreparationCache.shared.prepare(request) }
        _ = await withTaskCancellationHandler { try? await rows.value } onCancel: { rows.cancel() }
        try Task.checkCancellation()
        if includesTree, prepared.workspaceStatusFailure == nil {
            let nodes = try await repo.workspaceTree()
            try Task.checkCancellation()
            WorkspaceTreeCache.shared.store(nodes, for: repo.url.path)
        }
        completed = true
        return prepared
    }
    private var projectPreparationTask: Task<Void, Never>?
    private var projectPreparationVersion = UUID()
    @discardableResult
    func prepareRecentProjects() -> Task<Void, Never>? {
        guard followsCurrentBranch, applicationActive else { return nil }
        if let task = projectPreparationTask { return task }
        var seen = Set<String>()
        let paths = Array((Array(openRepositories.reversed()) + recentPaths)
            .filter { $0 != repositoryURL?.path && seen.insert($0).inserted }.prefix(3))
        let preparationVersion = UUID(); projectPreparationVersion = preparationVersion
        projectPreparationTask = Task(priority: .utility) { [self] in
            defer { if projectPreparationVersion == preparationVersion { projectPreparationTask = nil } }
            // Let foreground presentation settle; optional work has a small idle budget.
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            let deadline = ContinuousClock.now + .seconds(3)
            let budgetTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(until: deadline) } catch { return }
                guard let self, projectPreparationVersion == preparationVersion else { return }
                projectPreparationTask?.cancel()
            }
            defer { budgetTask.cancel() }
            @MainActor func mayPrepare() -> Bool {
                let foreground = workspaceProjects?.active ?? self
                return !Task.isCancelled && projectPreparationVersion == preparationVersion && applicationActive
                    && !foreground.isBusy && foreground.pendingRepositoryPath == nil && ContinuousClock.now < deadline
            }
            @MainActor func mayPrepare(_ path: String) -> Bool {
                mayPrepare() && path != repositoryURL?.path && (recentPaths.contains(path) || openRepositories.contains(path))
            }
            // Load every saved presentation before a slow Git read or comparison can delay another project.
            for path in paths where path != repositoryURL?.path && historyMemoryCache[path] == nil {
                guard mayPrepare() else { return }
                guard mayPrepare(path) else { continue }
                if let saved = await loadSavedPresentation(URL(fileURLWithPath: path)),
                   mayPrepare(path), historyMemoryCache[path] == nil {
                    storeHistorySnapshot(saved.snapshot, for: path, treeIfMissing: saved.tree, persist: false)
                }
            }
            for path in paths {
                guard mayPrepare() else { return }
                guard mayPrepare(path), historyMemoryCache[path] == nil else { continue }
                let url = URL(fileURLWithPath: path)
                let missing = await Task.detached(priority: .utility) { Self.repositoryRootIsMissing(url) }.value
                guard !missing, mayPrepare(path) else { continue }
                do {
                    try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                        let repo = try await GitRepository.open(url)
                        guard mayPrepare(path), RepositoryLocation.matches(repo.url, url) else { return }
                        let prepared = try await prepareRepositoryView(repo, viewState: session.repositories[path] ?? defaultViewState(), loadsWorkspaceComparison: false, includesTree: false)
                        defer { prepared.closeTransientSession() }
                        guard mayPrepare(path), historyMemoryCache[path] == nil else { return }
                        storeHistorySnapshot(prepared.currentHistorySnapshot(), for: path)
                    }
                } catch { /* Inactive project reads never interrupt the current project. */ }
                await Task.yield()
            }
            // Fill optional previews only after all primary lists can already switch.
            for path in paths.prefix(1) {
                guard mayPrepare(path), let snapshot = historyMemoryCache[path],
                      snapshot.workspaceStatusFailure == nil else { continue }
                do {
                    try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                        let repo = GitRepository(url: URL(fileURLWithPath: path))
                        let prepared = RepositoryStore(persistsSession: false, followsCurrentBranch: followsCurrentBranch, usesCheckedHistoryScope: usesCheckedHistoryScope)
                        defer { prepared.closeTransientSession() }
                        prepared.repository = repo; prepared.repositoryURL = repo.url
                        prepared.restoreHistorySnapshot(snapshot)
                        if prepared.displayedDiffIdentity == nil { await prepared.loadDiff() }
                        guard mayPrepare(path) else { return }
                        let tree: [WorkspaceFileNode]?
                        if WorkspaceTreeCache.shared.nodes(for: path) == nil {
                            tree = try await repo.workspaceTree()
                        } else {
                            tree = nil
                        }
                        guard mayPrepare(path) else { return }
                        storeHistorySnapshot(prepared.currentHistorySnapshot(), for: path, treeIfMissing: tree)
                    }
                } catch { /* Optional previews do not prevent list presentation. */ }
            }
        }
        return projectPreparationTask
    }
    private func pauseProjectPreparation() {
        for store in Self.stores.allObjects where store.projectPreparationTask != nil {
            store.projectPreparationVersion = UUID()
            store.projectPreparationTask?.cancel(); store.projectPreparationTask = nil
        }
    }
    private func restoreInterruptedOpening() {
        guard let fallback = openingFallback else { return }
        repository = fallback.repository; repositoryURL = fallback.url
        restoreHistorySnapshot(fallback.snapshot)
        if let root = fallback.url { observeRepository(root) }
        openingFallback = nil; openingRepositoryPath = nil; isBusy = false; isRestoringViewState = false
    }
    private func observeRepository(_ root: URL) {
        fileRefresh.observe(root, isEnabled: { [weak self] in
            AuvGitPreferences.backgroundRefresh && self?.applicationActive == true && self?.repositoryURL == root
        }, canRefresh: { [weak self] in self?.isBusy == false },
           watchesReflog: { [weak self] in self?.currentHistoryScope.includeRecyclable == true }) { [weak self] scope in
            guard let self else { return }
            if scope.full {
                await self.refreshIfChanged()
            } else if !scope.worktree.isEmpty, let repository = self.repository {
                let relevant = (try? await GitCommandLog.$suppressRoutineReads.withValue(true) {
                    try await repository.relevantWorktreeEvents(scope.worktree)
                }) ?? true
                if relevant, !Task.isCancelled { await self.refreshIfChanged(worktreeOnly: true) }
            }
        }
    }
    private func refreshOpeningRepository(_ repository: GitRepository, version: UUID) async -> Bool {
        func isCurrent() -> Bool {
            !Task.isCancelled && openingVersion == version && self.repository === repository
        }
        do {
            let freshFiles = try await repository.status()
            guard isCurrent() else { return false }
            applyFileStatus(freshFiles)
            let state = try await repository.changeState(files: freshFiles)
            guard isCurrent() else { return false }
            let needsComparison = followsCurrentBranch && mode == "workspace" &&
                (state != lastObservedState || displayedDiffIdentity != requestedDiffIdentity)
            if state.history == lastHistoryState { historyRestoreDepth = nil }
            await refresh(knownFiles: freshFiles, knownState: state, opening: true,
                          reuseMetadata: state.history == lastObservedState?.history, loadsWorkspaceComparison: !followsCurrentBranch)
            return isCurrent() && needsComparison
        } catch {
            await handleRepositoryReadFailure(error, repository: repository, opening: true, isCurrent: isCurrent)
            return false
        }
    }
    static func setApplicationActiveForAllStores(_ active: Bool) {
        stores.allObjects.forEach { $0.setApplicationActive(active) }
    }
    static func checkRecentRepositoryRemotes() {
        for store in stores.allObjects where store.persistsSession { store.refreshRecentRepositoryStates() }
    }
    static func pollAllRepositories() async {
        await withTaskGroup(of: Void.self) { group in
            var pending = stores.allObjects.makeIterator()
            for _ in 0..<3 {
                guard let store = pending.next() else { break }
                group.addTask { guard !Task.isCancelled else { return }; await store.pollForChanges() }
            }
            while await group.next() != nil {
                if !Task.isCancelled, let store = pending.next() {
                    group.addTask { guard !Task.isCancelled else { return }; await store.pollForChanges() }
                }
            }
        }
    }
    func setApplicationActive(_ active: Bool) {
        guard applicationActive != active else { return }
        applicationActive = active
        let version = UUID(); activationVersion = version
        activationTask?.cancel(); activationTask = nil
        if !active {
            cancelAutomaticRefresh()
            projectPreparationTask?.cancel()
            fileRefresh.pause()
            return
        }
        // Hidden project sessions catch up when selected or polled. Activating
        // the app must not start a full scan of every previously visited project.
        if let workspaceProjects, workspaceProjects.active !== self { return }
        activationTask = Task {
            defer { if activationVersion == version { activationTask = nil } }
            guard !Task.isCancelled, applicationActive, AuvGitPreferences.backgroundRefresh else { return }
            lastPoll = Date(); fileRefresh.markRefreshed()
            await refreshIfChanged()
            guard !Task.isCancelled, applicationActive else { return }
            if persistsSession { prepareRecentProjects() }
        }
    }
    private var lastPoll = Date.distantPast
    func pollForChanges() async {
        if persistsSession { refreshRecentRepositoryStates() }
        guard applicationActive else { return }
        guard AuvGitPreferences.backgroundRefresh, Date().timeIntervalSince(lastPoll) >= max(30, AuvGitPreferences.pollInterval) else { return }
        lastPoll = Date(); await refreshIfChanged()
    }
    private var lastObservedState: RepositoryChangeState?
    private var lastHistoryState: String?
    private func cancelAutomaticRefresh() {
        guard let task = automaticRefreshTask else { return }
        automaticRefreshVersion = UUID()
        automaticRefreshTask = nil
        task.cancel()
        refreshGate.invalidateAutomaticRead()
    }
    func refreshIfChanged(worktreeOnly: Bool = false) async {
        guard applicationActive, !isBusy, !Task.isCancelled else { return }
        if let task = automaticRefreshTask {
            let requestedRepository = repository?.url
            let needsFullCheck = !worktreeOnly && automaticRefreshWorktreeOnly
            await task.value
            // A HEAD/index event arriving during a content-only read must not
            // disappear merely because that lighter read was already in flight.
            if needsFullCheck, !Task.isCancelled, repository?.url == requestedRepository { await refreshIfChanged() }
            return
        }
        guard let repository, !refreshGate.hasRead(for: repository.url) else { return }
        let generation = UUID(); automaticRefreshVersion = generation
        automaticRefreshWorktreeOnly = worktreeOnly
        // Keep the read cancellable after its filesystem debounce task has finished.
        let task = Task {
            defer { if automaticRefreshVersion == generation { automaticRefreshTask = nil } }
            await performAutomaticRefresh(worktreeOnly: worktreeOnly)
        }
        automaticRefreshTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    private func performAutomaticRefresh(worktreeOnly: Bool) async {
        guard applicationActive, let repository, !isBusy, !Task.isCancelled, !refreshGate.hasRead(for: repository.url) else { return }
        let version = repoVersion, readVersion = refreshGate.generation
        do {
            let (newFiles, state) = try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                let newFiles = try await RepositoryReadCoordinator.shared.status(repository: repository)
                guard applicationActive, !Task.isCancelled, version == repoVersion, readVersion == refreshGate.generation, !isBusy else { throw CancellationError() }
                applyFileStatus(newFiles)
                let state: RepositoryChangeState
                if worktreeOnly, let previous = lastObservedState {
                    state = await repository.worktreeChangeState(files: newFiles, previous: previous)
                } else { state = try await RepositoryReadCoordinator.shared.changeState(repository: repository, files: newFiles) }
                return (newFiles, state)
            }
            let checkRecyclableHistory = !worktreeOnly && currentHistoryScope.includeRecyclable
            guard applicationActive, !Task.isCancelled, version == repoVersion, readVersion == refreshGate.generation,
                  !isBusy, repositoryURL == repository.url,
                  state != lastObservedState || state.history != lastHistoryState || checkRecyclableHistory else { return }
            await refresh(knownFiles: newFiles, knownState: state, reuseMetadata: state.history == lastObservedState?.history,
                          reuseStashes: worktreeOnly && lastObservedState != nil, origin: .automatic,
                          checkRecyclableHistory: checkRecyclableHistory)
        } catch { /* A canceled background read never becomes an operation error. */ }
    }
    func refreshAfterRepositoryChange(at url: URL) async {
        guard let repositoryURL, RepositoryLocation.matches(repositoryURL, url), !isBusy else { return }
        // A refresh already reading the old refs must not swallow the write notification.
        cancelAutomaticRefresh()
        refreshGate.invalidate()
        await refresh()
    }
    func refresh(knownFiles: [GitFile]? = nil, knownState: RepositoryChangeState? = nil, opening: Bool = false, reuseMetadata: Bool = false, reuseStashes: Bool = false,
                 loadsWorkspaceComparison: Bool = true, origin: RepositoryRefreshGate.Origin = .explicit,
                 checkRecyclableHistory: Bool = true,
                 onFileStatus: ((RepositoryStore) -> Void)? = nil) async {
        await performRefresh(knownFiles: knownFiles, knownState: knownState, opening: opening,
                             reuseMetadata: reuseMetadata, reuseStashes: reuseStashes,
                             loadsWorkspaceComparison: loadsWorkspaceComparison, origin: origin,
                             checkRecyclableHistory: checkRecyclableHistory, onFileStatus: onFileStatus)
        // Replay an explicit refresh that arrived during this read.
        while let repository, !isBusy, !Task.isCancelled,
              refreshGate.consumePendingExplicitRefresh(for: repository.url) {
            await performRefresh()
        }
    }
    private func performRefresh(knownFiles: [GitFile]? = nil, knownState: RepositoryChangeState? = nil, opening: Bool = false, reuseMetadata: Bool = false, reuseStashes: Bool = false,
                 loadsWorkspaceComparison: Bool = true, origin: RepositoryRefreshGate.Origin = .explicit,
                 checkRecyclableHistory: Bool = true,
                 onFileStatus: ((RepositoryStore) -> Void)? = nil) async {
        guard let repository, (!isBusy || opening), let refreshVersion = refreshGate.begin(for: repository.url, origin: origin) else { return }
        let version = repoVersion
        defer { refreshGate.finish(refreshVersion) }
        func isCurrent() -> Bool {
            !Task.isCancelled && version == repoVersion && refreshGate.generation == refreshVersion && self.repository === repository
        }
        do {
            async let newFiles: [GitFile] = { if let knownFiles { return knownFiles }; return try await repository.status() }()
            let cachedBranches = branches, cachedBranch = branch, cachedRemotes = remoteNames
            async let newBranches = reuseMetadata ? cachedBranches : try await repository.branches()
            async let newRemotes = reuseMetadata ? cachedRemotes : try await repository.workflowRead(["remote"]).split(separator: "\n").map(String.init)
            async let newBranch = reuseMetadata ? cachedBranch : try await repository.currentBranch()
            let cachedStashes = stashes
            async let newStashes = reuseStashes ? cachedStashes : try await repository.stashes()
            async let syncRead = RepositoryReadCoordinator.shared.upstreamDivergence(repository: repository)
            let fileStatus = try await newFiles
            guard isCurrent() else { return }
            applyFileStatus(fileStatus)
            onFileStatus?(self)
            async let stateRead: RepositoryChangeState = { if let knownState { return knownState }; return try await repository.changeState(files: fileStatus) }()
            let cachedDiffIsCurrent = opening && knownState == lastObservedState && displayedDiffIdentity == requestedDiffIdentity
            let shouldLoadWorkspaceDiff = loadsWorkspaceComparison && mode == "workspace" && !cachedDiffIsCurrent
            async let workspaceDiff: Void = shouldLoadWorkspaceDiff ? loadDiff() : ()
            guard isCurrent() else { return }
            sidebarState.updateChangeCount(fileStatus.count, path: repository.url.path)
            let result = try await (fileStatus, newBranches, newBranch, newStashes, newRemotes)
            guard isCurrent() else { return }
            if branches != result.1 { branches = result.1 }
            if !reuseMetadata, auxiliaryHistoryBranch != nil,
               HistoryAuxiliaryBranch.validated(auxiliaryHistoryBranch, branches: result.1) == nil {
                auxiliaryHistoryBranch = nil
                lastHistoryState = nil
            }
            if remoteNames != result.4 { remoteNames = result.4 }
            if branch != result.2 { branch = result.2 }
            if stashes != result.3 {
                lastHistoryState = nil
                if followsCurrentBranch { resetMainHistorySelection() }
                else if let selectedCommit, stashes.contains(where: { $0.hash == selectedCommit }), !result.3.contains(where: { $0.hash == selectedCommit }) {
                    self.selectedCommit = nil
                    clearHistoryFileSelection()
                    historyStashHash = nil; historyStashRef = nil; selectFirstHistoryCommit = true
                }
                stashes = result.3; checkedHistoryRefs = nil
            }
            setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)])
            let observedState = try await stateRead
            guard isCurrent() else { return }
            repositoryOperation = observedState.operation
            rebaseEditStop = observedState.rebaseEditStop == true
            recreatableConflicts = observedState.recreatableConflicts ?? []
            if followsCurrentBranch, !reuseMetadata {
                let head = result.2 + "|" + ((try? await repository.workflowRevision("HEAD")) ?? "")
                guard isCurrent() else { return }
                if lastMainHistoryHead != head {
                    lastMainHistoryHead = head; resetMainHistorySelection()
                }
            }
            if usesCheckedHistoryScope { configureCheckedHistoryRefs() }
            var reloadHistory = lastHistoryState != observedState.history
            let query = currentHistoryScope
            if !reloadHistory, checkRecyclableHistory, query.includeRecyclable {
                let references = try await repository.historyReferenceState(includeRecyclable: true)
                guard isCurrent() else { return }
                reloadHistory = query == currentHistoryScope && loadedHistoryPageSource != HistoryPageSource(query: query, references: references)
            }
            if reloadHistory {
                if await loadHistory(reset: true), isCurrent() { lastHistoryState = observedState.history }
            }
            guard isCurrent() else { return }
            if opening, reuseMetadata, followsCurrentBranch, lastHistoryState == observedState.history { await loadCommitFiles() }
            if isHistoryDiff, opening || observedState != lastObservedState {
                if historyUsesLocalEndpoints { await loadCommitFiles() }
                else { await loadDiff() }
            }
            if isCurrent() { lastObservedState = observedState }
            let divergence = await syncRead
            guard isCurrent() else { return }
            let syncState = RepositorySyncState(ahead: divergence?.ahead, behind: divergence?.behind, conflicts: result.0.filter(\.isConflict).count)
            sidebarState.updateSyncState(syncState, path: repository.url.path)
            await workspaceDiff
            guard isCurrent() else { return }
            workspaceStatusFailure = nil
        } catch {
            await handleRepositoryReadFailure(error, repository: repository, opening: opening, isCurrent: isCurrent)
        }
    }
    private func handleRepositoryReadFailure(_ error: Error, repository: GitRepository, opening: Bool = false,
                                             isCurrent: () -> Bool) async {
        guard !(error is CancellationError), isCurrent() else { return }
        if GitFailureSummary.key(for: error.localizedDescription) == "Git index is corrupt; workspace changes are unavailable.",
           await retainRepositoryWithUnreadableIndex(error, repository: repository, isCurrent: isCurrent) {
            return
        }
        guard isCurrent() else { return }
        if opening { self.repository = nil }
        report(error)
    }
    private func retainRepositoryWithUnreadableIndex(_ error: Error, repository: GitRepository,
                                                     isCurrent: () -> Bool) async -> Bool {
        async let refs = repository.branches()
        async let head = repository.currentBranch()
        async let stashList = repository.stashes()
        async let remotes = repository.workflowRead(["remote"]).split(separator: "\n").map(String.init)
        guard let metadata = try? await (refs, head, stashList, remotes), isCurrent() else { return false }
        branches = metadata.0; branch = metadata.1; stashes = metadata.2; remoteNames = metadata.3
        applyFileStatus([]); selectedPaths = []; clearDiff()
        workspaceStatusFailure = error.localizedDescription
        await loadHistory(reset: true)
        guard isCurrent() else { return false }
        report(error)
        return true
    }
    nonisolated static func repositoryRootIsMissing(_ url: URL) -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if attributes[.type] as? FileAttributeType != .typeDirectory && attributes[.type] as? FileAttributeType != .typeSymbolicLink { return true }
            _ = try FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(".git").path)
            return false
        } catch {
            let error = error as NSError
            return error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
                || error.domain == NSPOSIXErrorDomain && [Int(ENOENT), Int(ENOTDIR)].contains(error.code)
        }
    }
    func removeRecentRepository(_ path: String) {
        guard !isBusy, workspaceProjects?.isBusy(path: path) != true else { return }
        let stores = workspaceProjects?.sessions ?? [self]
        // Every session participates in persistence; stale tabs must not resurrect a removed project.
        sidebarState.removeRecentPath(path)
        for store in stores {
            store.openRepositories.removeAll { $0 == path }
            if store.unavailableRepository?.path == path { store.unavailableRepository = nil }
        }
        unavailableRepository = nil
        for store in stores { store.closeRepositoryTab(path) }
        flushSession()
        presentationCache?.remove(repository: URL(fileURLWithPath: path))
    }
    private func applyFileStatus(_ newFiles: [GitFile]) {
        if files != newFiles { files = newFiles; filesGeneration = UUID() }
        let surviving = selectedPaths.intersection(Set(newFiles.map(\.path)))
        if surviving != selectedPaths { selectedPaths = surviving }
        if isRestoringViewState, selectedPaths.isEmpty {
            let showHidden = UserDefaults.standard.object(forKey: "workspace.showHiddenFiles") as? Bool ?? true
            if let first = filteredFiles.filter({ showHidden || !WorkspaceStatusFilter.isHiddenPath($0.path) })
                .min(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
                selectedPaths = [first.path]
                automaticallySelectedPath = first.path
                stagedDiff = first.isStaged && !first.isUnstaged
            }
        }
        if isRestoringViewState { initialWorkspaceSelectionReady = true }
    }
    /// Re-selecting the current repository updates its files without reopening its history.
    func refreshFileStatus(paths: [String]? = nil) async {
        await performRefreshFileStatus(paths: paths)
        // Replay an explicit refresh that arrived while this read held the
        // gate; refresh() alone cannot, because its replay check runs
        // before this read finishes.
        while let repository, !isBusy, !Task.isCancelled,
              refreshGate.consumePendingExplicitRefresh(for: repository.url) {
            await performRefresh()
        }
    }
    private func performRefreshFileStatus(paths: [String]? = nil) async {
        guard let repository, !isBusy, let refreshVersion = refreshGate.begin(for: repository.url) else { return }
        let version = repoVersion
        defer { refreshGate.finish(refreshVersion) }
        func isCurrent() -> Bool {
            !Task.isCancelled && version == repoVersion && refreshGate.generation == refreshVersion && self.repository === repository
        }
        do {
            let updated = try await repository.status(paths: paths)
            let newFiles: [GitFile]
            if let paths {
                let scope = Set(paths + updated.map(\.path) + updated.compactMap(\.originalPath))
                func includes(_ path: String) -> Bool {
                    var prefix = path[...]
                    while true {
                        if scope.contains(String(prefix)) { return true }
                        guard let slash = prefix.lastIndex(of: "/") else { return false }
                        prefix = prefix[..<slash]
                    }
                }
                // A local index write changes only these paths. Keep other rows
                // stable; filesystem events/polling still validate the full tree.
                newFiles = (files.filter { !includes($0.path) && !($0.originalPath.map(includes) ?? false) } + updated)
                    .sorted { $0.path < $1.path }
            } else { newFiles = updated }
            guard isCurrent() else { return }
            applyFileStatus(newFiles)
            let state = try await repository.changeState(files: newFiles)
            guard isCurrent() else { return }
            repositoryOperation = state.operation
            rebaseEditStop = state.rebaseEditStop == true
            recreatableConflicts = state.recreatableConflicts ?? []
            if workspaceStatusFailure != nil { workspaceStatusFailure = nil; errorMessage = nil }
            sidebarState.updateChangeCount(newFiles.count, path: repository.url.path)
            let previous = sidebarState.syncStates[repository.url.path]
            let sync = RepositorySyncState(ahead: previous?.ahead, behind: previous?.behind, conflicts: newFiles.filter(\.isConflict).count)
            sidebarState.updateSyncState(sync, path: repository.url.path)
            setStatus("Refreshed · %@ changes · %@ staged", arguments: [String(files.count), String(stagedCount)])
            if state != lastObservedState {
                if isHistoryDiff && historyUsesLocalEndpoints { await loadCommitFiles() }
                else { await loadDiff() }
            }
            if isCurrent(), state.history == lastHistoryState { lastObservedState = state }
        } catch {
            await handleRepositoryReadFailure(error, repository: repository, isCurrent: isCurrent)
        }
    }
    func stopBackgroundRepositorySync() {
        Self.stores.allObjects.forEach { $0.recentSyncTask?.cancel(); $0.projectPreparationTask?.cancel() }
    }
    func cancelBackgroundRepositorySync() async {
        let tasks = Self.stores.allObjects.flatMap { [$0.recentSyncTask, $0.projectPreparationTask].compactMap { $0 } }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }
    func refreshRecentRepositoryStates(now: Date = Date(), addedPaths: [String] = []) {
        for path in addedPaths where !immediateRemoteSyncPaths.contains(path) { immediateRemoteSyncPaths.append(path) }
        let immediate = !immediateRemoteSyncPaths.isEmpty
        let scheduled = persistsSession && AuvGitPreferences.backgroundRefresh
        guard immediate || scheduled, recentSyncTask == nil,
              !Self.stores.allObjects.contains(where: { $0.isBusy && $0.repositoryURL == nil }),
              immediate || now.timeIntervalSince(recentSyncDate) >= 30 else { return }
        var seen = Set<String>()
        let paths = ([workspaceProjects?.active.repositoryURL?.path, repositoryURL?.path].compactMap { $0 } + openRepositories + recentPaths)
            .filter { seen.insert($0).inserted && !sidebarState.isOrdinaryProject($0) }
        nextRemoteSync = nextRemoteSync.filter { paths.contains($0.key) }
        guard !paths.isEmpty || immediate else { return }
        recentSyncDate = now
        recentSyncTask = Task(priority: .utility) {
            defer {
                if Task.isCancelled { recentSyncDate = .distantPast }
                recentSyncTask = nil
            }
            // Populate every sidebar row from known refs before waiting on any
            // network request. A slow remote must not hide another project's updates.
            await withTaskGroup(of: Void.self) { group in
                var pending = paths.makeIterator()
                for _ in 0..<3 {
                    if let path = pending.next() {
                        group.addTask { await self.refreshRecentRepositoryLocalState(path: path) }
                    }
                }
                while await group.next() != nil {
                    if !Task.isCancelled, let path = pending.next() {
                        group.addTask { await self.refreshRecentRepositoryLocalState(path: path) }
                    }
                }
            }
            var remaining = scheduled ? paths : []
            var postponed = Set<String>()
            while !Task.isCancelled {
                let queued = immediateRemoteSyncPaths.first { !postponed.contains($0) }
                guard let path = queued ?? remaining.first else { break }
                let isImmediate = queued != nil
                guard isImmediate || AuvGitPreferences.backgroundRefresh else { break }
                remaining.removeAll { $0 == path }
                guard containsRecentRepository(path) else {
                    immediateRemoteSyncPaths.removeAll { $0 == path }
                    continue
                }
                if Self.stores.allObjects.contains(where: { $0.isBusy && ($0.repositoryURL == nil || $0.repositoryURL?.path == path) }) {
                    postponed.insert(path)
                    continue
                }
                if isImmediate || now >= (nextRemoteSync[path] ?? .distantPast) {
                    await checkRecentRepositoryRemote(path: path)
                }
                if !Task.isCancelled { immediateRemoteSyncPaths.removeAll { $0 == path } }
            }
        }
    }
    private func containsRecentRepository(_ path: String) -> Bool {
        !sidebarState.isOrdinaryProject(path) &&
            (recentPaths.contains(path) || openRepositories.contains(path) ||
             repositoryURL?.path == path || workspaceProjects?.active.repositoryURL?.path == path)
    }
    private func checkRecentRepositoryRemote(path: String) async {
        let url = URL(fileURLWithPath: path)
        let missing = await Task.detached(priority: .utility) { Self.repositoryRootIsMissing(url) }.value
        guard !missing, !Task.isCancelled, containsRecentRepository(path) else { return }
        let repo = GitRepository(url: url)
        guard let output = try? await repo.workflowRead(["remote"]), !Task.isCancelled else { return }
        let remotes = output.split(separator: "\n").map(String.init)
        guard containsRecentRepository(path) else { return }
        guard !remotes.isEmpty else {
            nextRemoteSync[path] = Date().addingTimeInterval(120)
            return
        }

        sidebarState.checkingRemotePath = path
        defer { sidebarState.checkingRemotePath = nil }
        let authentication = RemoteAuthenticationCoordinator()
        var credentials: [String: NetworkCredential] = [:]
        for remote in remotes {
            guard !Task.isCancelled else { return }
            credentials[remote] = await authentication.credential(for: repo, operation: .fetch, remoteName: remote)
        }
        let succeeded: Bool
        do {
            try await repo.backgroundFetch(credentialsByRemote: credentials)
            succeeded = true
        } catch {
            succeeded = false
        }
        guard !Task.isCancelled, containsRecentRepository(path) else { return }
        let checkedAt = Date()
        nextRemoteSync[path] = checkedAt.addingTimeInterval(succeeded ? Double.random(in: 90...150) : 300)
        // A check can fetch from one remote even when another fails.
        for store in Self.stores.allObjects where store.repositoryURL == repo.url {
            await store.refreshIfChanged()
        }
        await refreshRecentRepositoryLocalState(path: path, afterRemoteCheck: true)
        if !Task.isCancelled, containsRecentRepository(path) {
            sidebarState.recordRemoteCheck(path: path, date: checkedAt, succeeded: succeeded)
        }
    }
    private func refreshRecentRepositoryLocalState(path: String, afterRemoteCheck: Bool = false) async {
        func mayPublish() -> Bool {
            (applicationActive || afterRemoteCheck) && !Task.isCancelled && containsRecentRepository(path) &&
            !Self.stores.allObjects.contains(where: { $0.isBusy && ($0.repositoryURL == nil || $0.repositoryURL?.path == path) })
        }
        guard mayPublish() else { return }
        let repo = GitRepository(url: URL(fileURLWithPath: path))
        let files = applicationActive ? (try? await RepositoryReadCoordinator.shared.status(repository: repo)) : nil
        guard files != nil || afterRemoteCheck, mayPublish() else { return }
        let divergence = await RepositoryReadCoordinator.shared.upstreamDivergence(repository: repo)
        guard mayPublish() else { return }
        if applicationActive, let files { sidebarState.updateChangeCount(files.count, path: path) }
        let conflicts = applicationActive ? files?.filter(\.isConflict).count : nil
        sidebarState.updateSyncState(RepositorySyncState(ahead: divergence?.ahead,
            behind: divergence?.behind, conflicts: conflicts ?? sidebarState.syncStates[path]?.conflicts ?? 0), path: path)
    }
    private func resetMainHistorySelection() {
        historyRef = nil; historyPath = nil
        if selectedHistoryIDs.isEmpty {
            selectedCommit = nil
            clearHistoryFileSelection()
            selectFirstHistoryCommit = true
        } else { selectFirstHistoryCommit = false }
        historyNavigationGeneration = UUID()
    }
    private func cacheCurrentHistory(for path: String) {
        guard lastObservedState != nil || workspaceStatusFailure != nil, !isBusy else { return }
        storeHistorySnapshot(currentHistorySnapshot(), for: path)
    }
    private func storeHistorySnapshot(_ snapshot: HistoryMemorySnapshot, for path: String,
                                      treeIfMissing: [WorkspaceFileNode]? = nil, persist: Bool = true) {
        if let treeIfMissing, WorkspaceTreeCache.shared.nodes(for: path) == nil {
            WorkspaceTreeCache.shared.store(treeIfMissing, for: path)
        }
        historyMemoryCache.insert(snapshot, for: path, openPaths: openRepositories, activePath: repositoryURL?.path)
        if persist, followsCurrentBranch, let presentationCache {
            let saved = snapshot.presentation(tree: WorkspaceTreeCache.shared.nodes(for: path))
            presentationCache.save(saved, for: URL(fileURLWithPath: path))
        }
    }
    private func currentHistorySnapshot() -> HistoryMemorySnapshot {
        let revisions = [staticPreview, conflictPreview].compactMap { $0 }.flatMap { [$0.head, $0.index, $0.worktree, $0.base, $0.ours, $0.theirs].compactMap { $0 } }
        return HistoryMemorySnapshot(
            files: files, filesGeneration: filesGeneration, branches: branches, remoteNames: remoteNames, branch: branch, stashes: stashes,
            observedState: lastObservedState, historyState: lastHistoryState, mainHistoryHead: lastMainHistoryHead,
            historyScope: loadedHistoryPageSource?.query.cacheKey, commits: commits, incomingCommits: incomingHistory, hasMoreIncoming: incomingHistoryHasMore,
            loadedCount: historyLoadedCount,
            hasMore: hasMore,
            localUnpushedCommitHashes: localUnpushedCommitHashes,
            viewState: captureViewState(), commitFiles: commitFiles,
            diffText: diffText, staticPreview: staticPreview, conflictPreview: conflictPreview,
            diffIdentity: displayedDiffIdentity, diffFilename: diffRevisionFilename,
            diffLeft: diffLeftRevision, diffRight: diffRightRevision,
            diffTitle: diffTitleKey, diffArguments: diffTitleArguments,
            retainedBytes: diffText.utf8.count + revisions.reduce(0, { $0 + ($1.data?.count ?? 0) + ($1.text?.utf8.count ?? 0) }),
            workspaceStatusFailure: workspaceStatusFailure, historyFileDetails: historyFileDetails,
            historyPageSource: loadedHistoryPageSource, graphHeadCommitID: graphHeadCommitID
        )
    }
    private func restoreHistorySnapshot(_ snapshot: HistoryMemorySnapshot) {
        workspaceStatusFailure = snapshot.workspaceStatusFailure
        if let failure = workspaceStatusFailure { report(GitError(failure)) }
        applyViewState(snapshot.viewState)
        automaticallySelectedPath = nil; initialWorkspaceSelectionReady = true
        checkedHistoryRefs = nil; historyPinnedCommit = nil; historyStashHash = nil; historyStashRef = nil
        commitFiles = snapshot.commitFiles
        historyFileDetails = snapshot.historyFileDetails
        loadingDiff = false; loadingHistory = false; selectFirstHistoryCommit = false
        files = snapshot.files; filesGeneration = snapshot.filesGeneration
        branches = snapshot.branches; remoteNames = snapshot.remoteNames; branch = snapshot.branch; stashes = snapshot.stashes
        repositoryOperation = snapshot.observedState?.operation
        rebaseEditStop = snapshot.observedState?.rebaseEditStop == true
        recreatableConflicts = snapshot.observedState?.recreatableConflicts ?? []
        incomingHistory = snapshot.incomingCommits; incomingHistoryHasMore = snapshot.hasMoreIncoming
        lastObservedState = snapshot.observedState; lastHistoryState = snapshot.historyState; lastMainHistoryHead = snapshot.mainHistoryHead
        if usesCheckedHistoryScope { configureCheckedHistoryRefs() }
        graphHeadCommitID = snapshot.graphHeadCommitID
        commits = snapshot.commits
        historyLoadedCount = snapshot.loadedCount; hasMore = snapshot.hasMore
        localUnpushedCommitHashes = snapshot.localUnpushedCommitHashes
        let query = currentHistoryScope
        loadedHistoryPageSource = snapshot.historyPageSource?.query == query ? snapshot.historyPageSource : nil
        let needsGraphHead = snapshot.graphHeadCommitID == nil && snapshot.historyPageSource == nil && !snapshot.commits.isEmpty
        if needsGraphHead || (loadedHistoryPageSource == nil && (snapshot.historyPageSource != nil || snapshot.historyScope != query.cacheKey)) {
            lastHistoryState = nil
        }
        historyRestoreDepth = snapshot.loadedCount
        let virtualIDs: Set<String> = [HistoryEndpoint.workingTree.id, HistoryEndpoint.index.id]
        let restoredVirtualSelection = !(snapshot.viewState.selectedHistoryIDs ?? []).isDisjoint(with: virtualIDs)
            || snapshot.viewState.selectedCommit.map(virtualIDs.contains) == true
        if usesCheckedHistoryScope && restoredVirtualSelection {
            clearHistoryFileSelection()
        }
        if followsCurrentBranch { normalizeJournalSelection() }
        let obsoleteLogSelection = usesCheckedHistoryScope && restoredVirtualSelection
        let obsoleteJournalPreview = followsCurrentBranch && (snapshot.viewState.displaysHistorySelection == true ||
            snapshot.viewState.historyComparisonRange != nil || snapshot.diffTitle == "%@  /  %@")
        if !obsoleteLogSelection, !obsoleteJournalPreview, snapshot.diffIdentity == requestedDiffIdentity {
            diffText = snapshot.diffText
            staticPreview = snapshot.staticPreview; conflictPreview = snapshot.conflictPreview
            displayedDiffIdentity = snapshot.diffIdentity; diffRevisionFilename = snapshot.diffFilename
            diffLeftRevision = snapshot.diffLeft; diffRightRevision = snapshot.diffRight
            setDiffTitle(snapshot.diffTitle, arguments: snapshot.diffArguments)
        } else {
            clearDiff()
            setDiffTitle("Select a file to view changes")
        }
    }
    func setShowMergedCommits(_ value: Bool) {
        guard showMergedCommits != value else { return }
        showMergedCommits = value
        if persistsSession { UserDefaults.standard.set(value, forKey: "history.workspaceShowMergedCommits") }
        resetMainHistorySelection()
        Task { await loadHistory(reset: true) }
    }
    func configureCheckedHistoryRefs() {
        guard !followsCurrentBranch, let repositoryURL, checkedHistoryRefs == nil else { return }
        let available = Set(branches.map(HistoryBranchScope.branchRef)).union(stashes.map(HistoryBranchScope.stashRef)).union(["HEAD", HistoryBranchScope.recyclable, HistoryBranchScope.allStashes])
        checkedHistoryRefs = HistoryBranchScope.load(repository: repositoryURL).map { HistoryBranchScope.migrate($0, stashes: stashes).intersection(available) }
            ?? HistoryBranchScope.defaultRefs(branches: branches, branch: branch)
        if let checkedHistoryRefs { HistoryBranchScope.save(checkedHistoryRefs, repository: repositoryURL) }
    }
    func setHistoryBranchChecked(_ ref: String, checked: Bool) {
        configureCheckedHistoryRefs()
        let refs = HistoryBranchScope.setting(ref, checked: checked, in: checkedHistoryRefs ?? [], stashes: stashes)
        checkedHistoryRefs = refs
        if let repositoryURL { HistoryBranchScope.save(refs, repository: repositoryURL) }
        historyStashHash = nil; historyStashRef = nil; historyPath = nil; historyPinnedCommit = nil
        if historyRef?.hasPrefix("refs/tags/") == true { historyRef = ref }
        selectedCommit = nil
        clearHistoryFileSelection()
        // A scope checkbox reloads commits without navigating the reference sidebar.
        selectFirstHistoryCommit = true
        Task { await loadHistory(reset: true) }
    }
    @discardableResult
    func loadHistory(reset: Bool) async -> Bool {
        guard !Task.isCancelled, reset || !loadingHistory else { return false }
        historyTask?.cancel()
        let task = Task { await performLoadHistory(reset: reset) }
        historyTask = task
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    private func performLoadHistory(reset requestedReset: Bool) async -> Bool {
        guard !Task.isCancelled, let repository, requestedReset || !loadingHistory else { return false }
        let query = currentHistoryScope
        let version = UUID()
        historyVersion = version
        loadingHistory = true
        defer { if historyVersion == version { loadingHistory = false } }
        func isCurrent() -> Bool {
            !Task.isCancelled && historyVersion == version && self.repository === repository && currentHistoryScope == query
        }
        let requestedCount = requestedReset ? max(AuvGitPreferences.historyPageSize, historyRestoreDepth ?? 0) : AuvGitPreferences.historyPageSize
        do {
            for attempt in 0..<2 {
                let references = try await repository.historyReferenceState(includeRecyclable: query.includeRecyclable)
                guard isCurrent() else { return false }
                let source = HistoryPageSource(query: query, references: references)
                let reset = requestedReset || attempt > 0 || loadedHistoryPageSource != source
                let skip = reset ? 0 : historyLoadedCount
                let previousIncoming = reset ? [] : incomingHistory
                let readIncoming = reset || incomingHistoryHasMore
                async let localRows = query.localPage(in: repository, limit: requestedCount + 1, skip: skip, references: references)
                async let incomingPage = query.incomingPage(in: repository, limit: requestedCount + 1, skip: previousIncoming.count, hasMore: readIncoming)
                let (rows, incomingRows) = try await (localRows, incomingPage)
                guard isCurrent() else { return false }
                let page = Array(rows.prefix(requestedCount))
                let existingHashes = Set(commits.map(\.hash))
                let existing = reset ? page : commits + page.filter { !existingHashes.contains($0.hash) }
                let incoming = previousIncoming + Array(incomingRows.prefix(requestedCount))
                let hasMoreIncoming = incomingRows.count > requestedCount
                let incomingHashes = Set(incoming.map(\.hash))
                var updatedCommits = incoming + existing.filter { !incomingHashes.contains($0.hash) }
                if !query.search.isEmpty || !query.author.isEmpty || query.path != nil {
                    updatedCommits = try await repository.projectedHistory(updatedCommits)
                }
                let displayedPage = updatedCommits
                async let signatureRead = repository.historySignatureStatuses(displayedPage.map(\.hash))
                async let remoteOnlyRead = repository.remoteOnlyCommitHashes(references: references)
                async let unpushedRead = repository.graphUnpushedCommitHashes(in: displayedPage, references: references)
                let (signatures, remoteOnly, unpushed) = try await (signatureRead, remoteOnlyRead, unpushedRead)
                updatedCommits = displayedPage.map {
                    $0.historyPresentation(signatureStatus: signatures[$0.hash], isRemoteOnly: remoteOnly?.contains($0.hash))
                }
                guard isCurrent() else { return false }
                // Both streams must still describe the same repository history.
                guard try await repository.historyReferenceState(includeRecyclable: query.includeRecyclable) == references else { continue }
                guard isCurrent() else { return false }
                graphHeadCommitID = references.head
                incomingHistory = incoming; incomingHistoryHasMore = hasMoreIncoming
                if commits != updatedCommits { commits = updatedCommits }
                historyLoadedCount = skip + page.count
                hasMore = rows.count > requestedCount || hasMoreIncoming
                if reset { historyRestoreDepth = nil }
                localUnpushedCommitHashes = unpushed
                loadedHistoryPageSource = source
                if reset, selectFirstHistoryCommit {
                    selectFirstHistoryCommit = false; selectedCommit = updatedCommits.first?.hash
                    await loadCommitFiles()
                    guard isCurrent() else { return false }
                }
                if let selectedCommit, !historyVirtualRows.contains(where: { $0.id == selectedCommit }), !commits.contains(where: { $0.hash == selectedCommit }) {
                    let filtered = !query.search.isEmpty || !query.author.isEmpty || query.path != nil
                    if reset, filtered, !isRestoringViewState {
                        // The selection no longer matches the filter: select
                        // the first result instead of appending an out-of-query
                        // commit or leaving the detail pane empty.
                        self.selectedCommit = commits.first?.hash
                        await loadCommitFiles()
                        guard isCurrent() else { return false }
                    } else {
                        // Retain a deep selection across refreshes, but only
                        // while it still belongs to the checked scope.
                        var inScope = historyPinnedCommit == selectedCommit || historyStashHash == selectedCommit
                            || checkedHistoryRefs == nil
                        if !inScope, let checkedHistoryRefs {
                            let containing = (try? await repository.branchesContaining(commit: selectedCommit)) ?? []
                            let recyclable = checkedHistoryRefs.contains(HistoryBranchScope.recyclable)
                                ? (try? await repository.recyclableCommitHashes()) ?? [] : []
                            inScope = HistoryBranchScope.selectionIsInScope(
                                selected: selectedCommit, containingRefs: containing, checkedRefs: checkedHistoryRefs,
                                currentBranchRef: branches.first { $0.isCurrent && !$0.isRemote }.map(HistoryBranchScope.branchRef),
                                checkedStashHashes: HistoryBranchScope.selectedStashHashes(checkedHistoryRefs, stashes: stashes),
                                recyclableHashes: recyclable)
                        }
                        let selected = query.retainsSelectedCommit && !filtered && inScope ? try? await repository.log(limit: 1, ref: selectedCommit).first : nil
                        guard isCurrent() else { return false }
                        if self.selectedCommit == selectedCommit {
                            if let selected {
                                commits.append(selected.historyPresentation(isRemoteOnly: remoteOnly?.contains(selected.hash)))
                            }
                            else if !isRestoringViewState, !filtered { self.selectedCommit = nil; clearHistoryFileSelection() }
                        }
                    }
                }
                cacheCurrentHistory(for: repository.url.path)
                return true
            }
        } catch { if !(error is CancellationError), isCurrent() { report(error) } }
        return false
    }
    func showStashHistory(ref: String) {
        guard let repository else { return }
        Task {
            do {
                guard try await repository.stashes().contains(where: { $0.ref == ref }) else { throw GitError("Unknown stash reference") }
                let hash = try await repository.workflowRevision(ref)
                LogPresenter.show(repository: repository, ref: hash, selectedCommit: hash, stashCommit: hash, stashRef: ref, applyFilter: true)
            } catch { report(error) }
        }
    }
    func showHistory(path: String?, ref: String?) {
        historyPinnedCommit = nil
        historyStashHash = nil; historyStashRef = nil
        if persistsSession {
            guard let repository else { return }
            LogPresenter.show(repository: repository, path: path, ref: ref, applyFilter: true)
            return
        }
        selectFirstHistoryCommit = true
        historyPath = path; historyRef = HistoryReference.canonical(ref, branches: branches); historySearch = ""; historyAuthor = ""; selectedCommit = nil
        historyNavigationGeneration = UUID()
        clearHistoryFileSelection(); mode = "history"
        Task { await loadHistory(reset: true) }
    }
    func scheduleSearch() {
        // Keep the selection while typing; performLoadHistory keeps it when
        // it still matches and selects the first result when it does not.
        historyTask?.cancel()
        historyVersion = UUID(); loadingHistory = false
        searchTask?.cancel()
        searchTask = Task { try? await Task.sleep(nanoseconds: 250_000_000); guard !Task.isCancelled else { return }; await loadHistory(reset: true) }
    }
    func loadCommitFiles() async {
        guard !Task.isCancelled else { return }
        detailTask?.cancel()
        let task = Task { await performLoadCommitFiles() }
        detailTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func clearHistoryFileSelection() {
        historyFileDetails = nil
        if !commitFiles.isEmpty { commitFiles = [] }
        if selectedCommitPath != nil { selectedCommitPath = nil }
    }

    private func performLoadCommitFiles() async {
        guard !Task.isCancelled, isHistoryDiff else { return }
        let retainedPath = selectedCommitPath
        let version = UUID()
        detailVersion = version
        guard let repository, let source = historyFileSource else {
            clearHistoryFileSelection()
            await loadDiff()
            return
        }
        let refreshing = historyFileDetails?.source == source
        if !refreshing { clearHistoryFileSelection() }
        func isCurrent() -> Bool {
            !Task.isCancelled && detailVersion == version && self.repository === repository
                && isHistoryDiff && historyFileSource == source
        }
        do {
            let result = try await source.read(in: repository)
            guard isCurrent() else { return }
            let keepDeselection = refreshing && !commitFiles.isEmpty && selectedCommitPath == nil
            let preferredPath = selectedCommitPath ?? retainedPath
            if commitFiles != result.files { commitFiles = result.files }
            historyFileDetails = (source, result.untracked)
            let nextPath = preferredPath.flatMap { path in result.files.contains { $0.path == path } ? path : nil } ?? result.files.first?.path
            if selectedCommitPath != nextPath, !keepDeselection { selectedCommitPath = nextPath }
            await loadDiff()
        } catch { if !(error is CancellationError), isCurrent() { report(error) } }
    }
    private var historyFileSource: HistoryFileSource? {
        guard let hash = selectedCommit else { return nil }
        if let historyComparisonRange { return .range(historyComparisonRange) }
        if hash == HistoryEndpoint.index.id { return .index }
        if hash == HistoryEndpoint.workingTree.id { return .range(.init(from: .index, to: .workingTree)) }
        guard selectedHistoryIDs.count <= 1 else { return nil }
        if historyStashHash == hash || stashes.contains(where: { $0.hash == hash }) { return .stash(hash) }
        return .commit(hash)
    }
    func loadDiff() async {
        guard !Task.isCancelled else { return }
        if persistsSession || workspaceProjects?.active === self { pauseProjectPreparation() }
        diffTask?.cancel()
        let task = Task { await performLoadDiff() }
        diffTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    private var requestedDiffIdentity: String {
        (repositoryURL?.path ?? "") + "|" + mode + "|" + (isHistoryDiff ? (selectedCommit ?? "") + "|" + selectedHistoryIDs.sorted().joined(separator: ",") + "|" + String(describing: historyComparisonRange) + "|" + (selectedCommitPath ?? "") : (selectedFile?.path ?? "") + "|\(effectiveStagedDiff)") + "|\(ignoreWhitespace)"
    }
    var canMutateDisplayedDiff: Bool { !isHistoryDiff && workspaceStatusFailure == nil && pendingRepositoryPath == nil && !loadingDiff && displayedDiffIdentity == requestedDiffIdentity }
    private func clearDiff() {
        displayedDiffIdentity = nil
        diffText = ""; conflictPreview = nil; staticPreview = nil
        diffRevisionFilename = nil; diffLeftRevision = nil; diffRightRevision = nil
        loadingDiff = false
    }
    private func performLoadDiff() async {
        guard !Task.isCancelled else { return }
        let version = UUID(); diffVersion = version
        let identity = requestedDiffIdentity, requestedIgnoreWhitespace = ignoreWhitespace
        guard let repository else { clearDiff(); return }
        let target: DiffTarget, title: String, arguments: [String]
        let requestedHistorySource = isHistoryDiff ? historyFileSource : nil
        let conflictPath = !isHistoryDiff && mode == "workspace" && selectedFile?.isConflict == true ? selectedFile?.path : nil
        if isHistoryDiff {
            guard let hash = selectedCommit, let path = selectedCommitPath else {
                clearDiff(); setDiffTitle("Select a commit and file to view changes"); return
            }
            guard let selectedTarget = historyComparisonTarget(for: path) else { clearDiff(); return }
            target = selectedTarget
            title = "%@  /  %@"; arguments = [historyEndpointTitle(HistoryEndpoint(id: hash)), path]
        } else {
            guard let file = selectedFile else { clearDiff(); setDiffTitle("Select a file to view changes"); return }
            let staged = usesStagedDiff(for: file)
            target = staged ? .staged(path: file.path) : .worktree(path: file.path, untracked: file.isUntracked)
            title = conflictPath != nil ? "%@  ·  Conflict" : staged ? "%@  ·  HEAD → Index" : "%@  ·  Index → Working Tree"
            arguments = [file.path]
        }
        loadingDiff = true
        do {
            let revisions = try await diffRevisionTitles(target: target, repository: repository)
            let text: String, preview: FileComparisonSnapshot?, conflict: FileComparisonSnapshot?
            if let conflictPath {
                let snapshot = try await repository.fileComparison(path: conflictPath)
                text = ""; preview = snapshot.requiresStaticPreview ? snapshot : nil
                conflict = snapshot.requiresStaticPreview ? nil : snapshot
            } else if case let .stash(stashHash) = requestedHistorySource, case let .commit(revision, path) = target {
                let snapshot = try await repository.comparisonPreview(target: target)
                if snapshot.requiresStaticPreview { text = ""; preview = snapshot }
                else {
                    let raw = try await StashHistory.diff(repository: repository, hash: stashHash, path: path, untracked: revision != stashHash)
                    text = try await snapshot.displayPatch(fallingBackFrom: raw, ignoreWhitespace: requestedIgnoreWhitespace)
                    preview = nil
                }
                conflict = nil
            } else {
                let result = try await repository.displayDiff(target: target, ignoreWhitespace: requestedIgnoreWhitespace)
                text = result.text; preview = result.preview; conflict = nil
            }
            guard !Task.isCancelled, diffVersion == version, self.repository === repository, requestedDiffIdentity == identity,
                  requestedHistorySource == (isHistoryDiff ? historyFileSource : nil),
                  pendingRepositoryPath.map({ RepositoryLocation.matches(URL(fileURLWithPath: $0), repository.url) }) ?? true else { return }
            displayedDiffIdentity = identity
            if diffText != text { diffText = text }
            staticPreview = preview; conflictPreview = conflict
            diffRevisionFilename = revisions?.name; diffLeftRevision = revisions?.left; diffRightRevision = revisions?.right
            setDiffTitle(title, arguments: arguments)
        } catch { if !Task.isCancelled, diffVersion == version { report(error) } }
        if diffVersion == version { loadingDiff = false }
    }
    private func diffRevisionTitles(target: DiffTarget, repository: GitRepository) async throws -> (name: String, left: String, right: String)? {
        let path: String, left: String, right: String
        switch target {
        case let .staged(value):
            path = value; left = "HEAD"; right = "$index"
        case let .worktree(value, untracked):
            path = value; left = untracked ? "$empty" : "$index"; right = "$worktree"
        case let .between(from, to, value, _):
            path = value
            func title(_ endpoint: HistoryEndpoint) -> String {
                switch endpoint {
                case .index: return "$index"
                case .workingTree: return "$worktree"
                case let .commit(hash): return String(hash.prefix(8))
                }
            }
            left = title(from); right = title(to)
        case let .commit(hash, value):
            path = value
            let commit: GitCommit?
            if let existing = commits.first(where: { $0.hash == hash }) { commit = existing }
            else { commit = try await repository.log(limit: 1, ref: hash).first }
            guard let commit else { return nil }
            left = commit.parents.first.map { String($0.prefix(8)) } ?? "$empty"; right = commit.shortHash
        }
        return ((path as NSString).lastPathComponent, left, right)
    }
    /// Local refs are advisory. This never contacts a remote or authorizes force push.
    func checkNetworkPreflight(_ operation: NetworkOperation, completion: @escaping (LocalNetworkPreflight?) -> Void) {
        guard let repository, workspaceStatusFailure == nil, !isBusy, pendingRepositoryPath == nil else { return }
        isBusy = true
        let preflightID = UUID()
        networkPreflightID = preflightID
        stopBackgroundRepositorySync()
        Task {
            let hint = try? await GitCommandLog.$suppressRoutineReads.withValue(true) {
                try await repository.localNetworkPreflight(operation)
            }
            // Always release the busy state this preflight took, even if the
            // repository changed meanwhile; only the completion is dropped.
            if networkPreflightID == preflightID {
                networkPreflightID = nil
                isBusy = false
            }
            guard self.repository === repository else { return }
            completion(hint)
        }
    }
    @discardableResult
    func operation(_ name: String, refreshFilesOnly: Bool = false, fileStatusPaths: [String]? = nil,
                   waitForBackgroundSync: Bool = true, onFailure: ((Error) -> Void)? = nil,
                   onSuccess: (() -> Void)? = nil,
                   body: @escaping (GitRepository) async throws -> Void) -> Bool {
        guard let repository, workspaceStatusFailure == nil, !isBusy, pendingRepositoryPath == nil else { return false }
        cancelAutomaticRefresh()
        pauseProjectPreparation()
        RepositoryReadCoordinator.shared.invalidate(repository: repository.url)
        historyTask?.cancel(); historyTask = nil; detailTask?.cancel(); detailTask = nil
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        diffTask?.cancel(); diffTask = nil
        refreshGate.invalidate(); diffVersion = UUID(); historyVersion = UUID()
        isBusy = true; beginUserOperation(name)
        let operationID = currentUserOperationID
        let progress = progressHandler(for: repository, operationID: operationID)
        let task = Task {
            // Reset and index writes can proceed while background fetches cancel.
            if refreshFilesOnly || !waitForBackgroundSync { stopBackgroundRepositorySync() }
            else { await cancelBackgroundRepositorySync() }
            var failure: Error?
            do {
                try await GitCommandLog.$progress.withValue(progress) {
                    try await GitCommandLog.$operationID.withValue(operationID) {
                        try await GitCommandLog.$userInitiated.withValue(true) { try await body(repository) }
                    }
                }
                recordActivity(date: Date(), operation: name, error: nil)
                setStatus("%@ completed", arguments: [name])
            } catch { failure = error }
            finishUserOperation(name, repository: repository, failure: failure)
            isBusy = false
            clearUserOperationTask(operationID: operationID)
            if let failure { onFailure?(failure) }
            else { onSuccess?() }
            if refreshFilesOnly { await refreshFileStatus(paths: failure == nil ? fileStatusPaths : nil) }
            else { await refresh() }
            if failure == nil, !refreshFilesOnly || !persistsSession { notifyRepositoryChange(repository) }
        }
        registerUserOperationTask(task, operationID: operationID)
        return true
    }
    /// Runs against the captured sidebar target, even when another repository is active.
    func performRepositoryContextOperation(_ name: String, path: String, body: @escaping (GitRepository) async throws -> Void) async -> Bool {
        guard !isBusy else { return false }
        let target = GitRepository(url: URL(fileURLWithPath: path))
        pauseProjectPreparation()
        RepositoryReadCoordinator.shared.invalidate(repository: target.url)
        let label = name + " · " + target.url.lastPathComponent
        isBusy = true; beginUserOperation(label)
        await cancelBackgroundRepositorySync()
        let operationID = currentUserOperationID
        let progress = progressHandler(for: target, operationID: operationID)
        let task = Task { () -> Error? in
            do {
                try await GitCommandLog.$progress.withValue(progress) { try await GitCommandLog.$operationID.withValue(operationID) {
                    try await GitCommandLog.$userInitiated.withValue(true) { try await body(target) }
                } }
                return nil
            } catch { return error }
        }
        // Reuse the user-operation handle so the footer cancel reaches it.
        registerUserOperationCancellation(operationID: operationID) { task.cancel() }
        let failure = await task.value
        clearUserOperationTask(operationID: operationID)
        if failure == nil {
            recordActivity(date: Date(), operation: label, error: nil)
            NotificationCenter.default.post(name: .auvGitWorktreeChanged, object: target.url)
        }
        finishUserOperation(label, repository: target, failure: failure, reportInCurrentWindow: true)
        isBusy = false
        await refreshRepositoryContext(path: path)
        return failure == nil
    }
    func refreshRepositoryContext(path: String) async {
        if repositoryURL?.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path { await refresh(); return }
        let target = GitRepository(url: URL(fileURLWithPath: path))
        guard let files = try? await target.status() else { return }
        let divergence = try? await target.upstreamDivergence()
        sidebarState.updateChangeCount(files.count, path: path)
        sidebarState.updateSyncState(RepositorySyncState(ahead: divergence?.ahead, behind: divergence?.behind, conflicts: files.filter(\.isConflict).count), path: path)
    }
    var canStageSelection: Bool { repository != nil && !isBusy && !WorkspaceFileActionTargets.paths(for: .stage, files: files, selection: selectedPaths).isEmpty }
    var canUnstageSelection: Bool { repository != nil && !isBusy && !WorkspaceFileActionTargets.paths(for: .unstage, files: files, selection: selectedPaths).isEmpty }
    func stageSelection() {
        let targets = WorkspaceFileActionTargets.paths(for: .stage, files: files, selection: selectedPaths)
        let paths = files.filter { targets.contains($0.path) }.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        guard !paths.isEmpty else { return }; operation("暂存", refreshFilesOnly: true, fileStatusPaths: paths) { try await $0.stage(paths: paths) }
    }
    func unstageSelection() {
        let targets = WorkspaceFileActionTargets.paths(for: .unstage, files: files, selection: selectedPaths)
        let paths = files.filter { targets.contains($0.path) }.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        guard !paths.isEmpty else { return }; operation("取消暂存", refreshFilesOnly: true, fileStatusPaths: paths) { try await $0.unstage(paths: paths) }
    }
    func completeNetworkOperation(_ name: String, repository: GitRepository) {
        guard self.repository === repository else { return }
        errorMessage = nil
        finishUserOperation(name, repository: repository)
        recordActivity(date: Date(), operation: name, error: nil)
        setStatus("%@ completed", arguments: [name])
    }
    @discardableResult
    func saveWorkspaceConflictDraft(_ file: URL) async -> Bool {
        guard !isBusy else { return false }
        return await conflictEdits.save(file) { repository, saved in
            if self.repository === repository, pendingRepositoryPath == nil, !isHistoryDiff,
               displayedDiffIdentity == requestedDiffIdentity, conflictPreview?.path == saved.path {
                diffTask?.cancel()
                loadingDiff = false
                conflictPreview = saved
            }
            await refreshAfterRepositoryChange(at: repository.url)
            notifyRepositoryChange(repository)
        }
    }

    func notifyRepositoryChange(_ repository: GitRepository) {
        NotificationCenter.default.post(name: .auvGitWorktreeChanged, object: repository.url, userInfo: ["sourceStore": self])
    }
    func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let message = GitCommandLog.redact(error.localizedDescription)
        self.errorMessage = message
        setStatus("Operation failed"); recordActivity(date: nil, operation: nil, error: message)
    }
}

@MainActor
final class AuvGitApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var store: RepositoryStore?
    private var refreshTimer: Timer?
    private var pollingTask: Task<Void, Never>?
    func applicationDidFinishLaunching(_ notification: Notification) {
        startRepositoryPolling()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }
    // The borderless shell hides the bootstrap SwiftUI window. App lifecycle
    // and periodic work must not depend on that scene's subscriptions staying live.
    func startRepositoryPolling(interval: TimeInterval = 30) {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.pollingTask == nil else { return }
                self.pollingTask = Task { [weak self] in
                    await RepositoryStore.pollAllRepositories()
                    self?.pollingTask = nil
                }
            }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        RepositoryStore.setApplicationActiveForAllStores(true)
    }
    func applicationDidResignActive(_ notification: Notification) {
        RepositoryStore.setApplicationActiveForAllStores(false)
    }
    @objc private func didWake(_ notification: Notification) {
        RepositoryStore.setApplicationActiveForAllStores(false)
        RepositoryStore.setApplicationActiveForAllStores(NSApp.isActive)
        store?.refreshRecentRepositoryStates()
    }
    deinit { refreshTimer?.invalidate(); pollingTask?.cancel(); NSWorkspace.shared.notificationCenter.removeObserver(self) }
    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate(); pollingTask?.cancel()
        store?.stopBackgroundRepositorySync(); store?.flushSession()
    }
    private var workspaceSessions: [RepositoryStore] {
        guard let store else { return [] }
        return store.workspaceProjects?.sessions ?? [store]
    }

    var hasPendingWorkspaceEdits: Bool {
        workspaceSessions.contains { $0.conflictEdits.hasPendingChanges }
    }

    func prepareWorkspaceEditsToTerminate(
        confirm: (URL) -> NSApplication.ModalResponse,
        showError: (String) -> Void
    ) async -> Bool {
        let sessions = workspaceSessions.filter { $0.conflictEdits.hasPendingChanges }
        guard sessions.allSatisfy({ !$0.isBusy && !$0.conflictEdits.hasSaveInProgress }) else { return false }
        var approvedDiscards = Set<UUID>()
        for session in sessions {
            let drafts = session.conflictEdits.pendingDrafts
            for (file, revision) in drafts.sorted(by: { $0.key.path < $1.key.path }) {
                let response = confirm(file)
                guard session.conflictEdits.pendingDrafts[file] == revision else { return false }
                switch response {
                case .alertFirstButtonReturn:
                    guard await session.saveWorkspaceConflictDraft(file) else {
                        if let message = session.conflictEdits.error(for: file) { showError(message) }
                        return false
                    }
                case .alertSecondButtonReturn:
                    // Keep the draft if another document cancels quitting.
                    approvedDiscards.insert(revision)
                default: return false
                }
            }
        }
        return workspaceSessions.allSatisfy { session in
            !session.conflictEdits.hasSaveInProgress &&
                session.conflictEdits.pendingDrafts.values.allSatisfy(approvedDiscards.contains)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard hasPendingWorkspaceEdits || ComparePresenter.hasUnsavedChanges || WorkspaceTextPreviewPresenter.hasUnsavedChanges else {
            store?.flushSession()
            return .terminateNow
        }
        Task {
            let approved = WorkspaceTextPreviewPresenter.prepareToTerminate()
            let comparisonsApproved = approved ? await ComparePresenter.prepareToTerminate() : false
            let workspaceApproved = comparisonsApproved ? await prepareWorkspaceEditsToTerminate(
                confirm: { DialogAppearance.confirmClose(message: $0.path) },
                showError: { message in
                    let alert = NSAlert()
                    alert.messageText = message
                    alert.runModal()
                }
            ) : false
            if workspaceApproved { self.store?.flushSession() }
            sender.reply(toApplicationShouldTerminate: workspaceApproved)
        }
        return .terminateLater
    }
}

extension RepositoryStore {
    func historyPrimarySelectionChanged() {
        guard !isRestoringViewState else { return }
        guard !followsCurrentBranch else { return }
        guard let selectedCommit else { selectHistoryRows([]); return }
        if !selectedHistoryIDs.contains(selectedCommit) || selectedHistoryIDs.isEmpty {
            selectHistoryRows([selectedCommit])
        }
    }

    /// Journal selection keeps the workspace's file list and preview intact.
    func selectJournalRows(_ ids: Set<String>) {
        guard !isRestoringViewState else { return }
        let wasHistorical = displaysHistorySelection || historyComparisonRange != nil
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        detailTask?.cancel(); detailVersion = UUID()
        selectedHistoryIDs = ids.intersection(Set(commits.map(\.hash)))
        if !selectedHistoryIDs.isEmpty { selectFirstHistoryCommit = false }
        if !selectedHistoryIDs.contains(selectedCommit ?? "") {
            selectedCommit = commits.first(where: { selectedHistoryIDs.contains($0.hash) })?.hash
        }
        normalizeJournalSelection()
        if wasHistorical { Task { await loadDiff() } }
    }

    private func normalizeJournalSelection() {
        guard followsCurrentBranch else { return }
        let realIDs = selectedHistoryIDs.filter { id in
            if case .commit = HistoryEndpoint(id: id) { return true }
            return false
        }
        let primary = selectedCommit.flatMap { id -> String? in
            if case .commit = HistoryEndpoint(id: id) { return id }
            return nil
        } ?? realIDs.sorted().first
        selectedHistoryIDs = realIDs
        selectedCommit = primary
        displaysHistorySelection = false; historyComparisonRange = nil
        clearHistoryFileSelection(); mode = "workspace"
    }

    /// Cached log selections may predate the removal of workspace/index rows.
    private func normalizeLogSelection() {
        let virtualIDs: Set<String> = [HistoryEndpoint.workingTree.id, HistoryEndpoint.index.id]
        let realIDs = selectedHistoryIDs.subtracting(virtualIDs)
        let hasVirtualPrimary = selectedCommit.map(virtualIDs.contains) == true
        guard realIDs != selectedHistoryIDs || hasVirtualPrimary else { return }
        selectedHistoryIDs = realIDs
        if hasVirtualPrimary { selectedCommit = realIDs.sorted().first }
        historyComparisonRange = nil
        clearHistoryFileSelection()
    }

    func selectHistoryRows(_ ids: Set<String>) {
        if followsCurrentBranch { selectJournalRows(ids); return }
        guard !isRestoringViewState else { return }
        let available = Set(commits.map(\.hash) + historyVirtualRows.map(\.id))
        let selected = ids.intersection(available)
        if !selected.isEmpty { selectFirstHistoryCommit = false }
        // Re-clicking an active selection must retain its explicit direction.
        if !selected.isEmpty, selected == selectedHistoryIDs { return }
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        let version = historySelectionVersion
        detailTask?.cancel(); detailVersion = UUID(); diffTask?.cancel(); diffVersion = UUID()
        selectedHistoryIDs = selected; historyComparisonRange = nil
        if !selected.contains(selectedCommit ?? "") {
            selectedCommit = (historyVirtualRows.map(\.id) + commits.map(\.hash)).first(where: selected.contains)
        }
        clearHistoryFileSelection(); clearDiff()
        guard let repository, !selected.isEmpty else { return }
        let ordered = commits.map(\.hash)
        historySelectionTask = Task {
            do {
                let range: HistoryComparisonRange?
                if selected.count == 2 { range = try await repository.historyComparisonRange(ids: selected, orderedCommitIDs: ordered) }
                else if selected == [HistoryEndpoint.workingTree.id] { range = HistoryComparisonRange(from: .index, to: .workingTree) }
                else { range = nil }
                guard !Task.isCancelled, historySelectionVersion == version, self.repository === repository, selectedHistoryIDs == selected else { return }
                historyComparisonRange = range
                guard selected.count <= 2 else { return }
                await loadCommitFiles()
            } catch {
                if !Task.isCancelled, historySelectionVersion == version, self.repository === repository { report(error) }
            }
        }
    }

    func reverseHistoryComparison() {
        guard let range = historyComparisonRange, let repository else { return }
        historySelectionTask?.cancel(); historySelectionVersion = UUID()
        historyComparisonRange = range.reversed
        let version = historySelectionVersion
        historySelectionTask = Task {
            guard self.repository === repository, historySelectionVersion == version else { return }
            await loadCommitFiles()
        }
    }

    func historyComparisonTarget(for path: String) -> DiffTarget? {
        guard let source = historyFileSource else { return nil }
        let file = commitFiles.first { $0.path == path } ?? GitCommitFile(path: path, status: "M")
        let untracked = historyFileDetails?.source == source && historyFileDetails?.untracked.contains(path) == true
        return source.target(for: file, untrackedStashFile: untracked)
    }

    func showWorkspaceDiff() {
        displaysHistorySelection = false
        Task { await loadDiff() }
    }

    func setAuxiliaryHistoryBranch(_ reference: String?) {
        guard reference != auxiliaryHistoryBranch else { return }
        auxiliaryHistoryBranch = reference
        historyNavigationGeneration = UUID()
        Task { await loadHistory(reset: true) }
        requestSessionSave()
    }

    @discardableResult
    func performHistoryGraphDrop(_ request: HistoryGraphDropRequest) -> Bool {
        guard !isBusy, request.repositoryIdentity == graphRepositoryIdentity,
              let head = request.expectedHeadCommitID else { report(GitError(historyComparisonText("stalePreview"))); return false }
        let command: HistoryGraphCommand
        switch request.operation {
        case .cherryPick:
            guard case let .commits(hashes) = request.source else { return false }
            command = .cherryPick(commits: hashes, target: request.targetCommitID, expectedHead: head)
        case .reset:
            guard case .head = request.source else { return false }
            command = .reset(target: request.targetCommitID, expectedHead: head)
        case .moveBranch:
            guard case let .localBranch(name) = request.source, let source = request.expectedSourceCommitID else { return false }
            command = .moveBranch(name: name, target: request.targetCommitID, expectedSource: source)
        case .rebase:
            let branch: String?, source: String?, commits: [String]?
            switch request.source {
            case let .localBranch(name): branch = name; source = request.expectedSourceCommitID; commits = nil
            case let .commits(hashes): branch = nil; source = nil; commits = hashes
            case .head: branch = nil; source = nil; commits = nil
            }
            command = .rebase(target: request.targetCommitID, expectedHead: head, branch: branch, expectedSource: source, commits: commits)
        }
        let started = operation(graphFeatureText(request.operation.rawValue)) { repository in try await repository.executeHistoryGraphCommand(command) }
        if !started { report(GitError(workspaceStatusFailure ?? L10n.text("busy", table: "HistoryReset"))) }
        return started
    }

    func loadHistoryOverlap(_ selected: String, candidates: [String]) async throws -> [String: Int] {
        guard let repository else { return [:] }
        let version = repoVersion
        let result = try await repository.historyOverlap(selected: selected, candidates: candidates)
        guard !Task.isCancelled, repoVersion == version, self.repository === repository else { throw CancellationError() }
        return result
    }
}
