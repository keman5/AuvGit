import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Operation/presentation state cluster split out of RepositoryStore.
/// @Observable (macOS 14) so views reading operation state through the
/// store facade track only these fields.
@MainActor
@Observable
final class OperationState {
    let commandRecords = RepositoryCommandRecords()
    var userOperationLog: [GitCommandRecord] = [] {
        willSet { notifyChange() }
    }
    /// Recently begun/finished user operations, so command records delivered
    /// after the operation finished (or a new one began) still route home.
    var recentOperationIDs: [UUID] = [] {
        willSet { notifyChange() }
    }
    var operationLogCache: (key: String, value: [GitCommandRecord])? {
        willSet { notifyChange() }
    }
    var userOperationLogVersion = 0 {
        willSet { notifyChange() }
    }
    var latestOperationKey: String? {
        willSet { notifyChange() }
    }
    var latestOperationName = "" {
        willSet { notifyChange() }
    }
    var operationStarted = Date() {
        willSet { notifyChange() }
    }
    var currentUserOperationID = UUID() {
        willSet { notifyChange() }
    }
    @ObservationIgnored var userOperationCancel: (() -> Void)?
    var userOperationTaskID: UUID? {
        willSet { notifyChange() }
    }
    var networkPreflightID: UUID? {
        willSet { notifyChange() }
    }
    var canCancelUserOperation = false {
        willSet { notifyChange() }
    }
    var liveProgress: NetworkProgress? {
        willSet { notifyChange() }
    }
    var progressOperationID: UUID? {
        willSet { notifyChange() }
    }
    var progressRepository: URL? {
        willSet { notifyChange() }
    }
    var isBusy = false {
        willSet { notifyChange() }
        didSet { isBusyChanged.send(isBusy) }
    }
    var statusKey = "Open a Git repository to begin" {
        willSet { notifyChange() }
    }
    var statusArguments: [String] = [] {
        willSet { notifyChange() }
    }
    var errorMessage: String? {
        willSet { notifyChange() }
    }
    var activityRecords: [(date: Date?, operation: String?, error: String?)] = [] {
        willSet { notifyChange() }
    }
    /// Combine bridge for non-SwiftUI consumers that used $isBusy.
    @ObservationIgnored let isBusyChanged = PassthroughSubject<Bool, Never>()
    /// Transitional bridge (phase 3): set by RepositoryStore to forward
    /// cluster mutations to its objectWillChange synchronously, matching
    /// the old @Published invalidation timing for non-body consumers.
    /// Remove once every consumer observes its cluster directly.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    func notifyChange() { onChange?() }
}

@MainActor
extension RepositoryStore {
    var commandRecords: RepositoryCommandRecords { operationState.commandRecords }
    var userOperationLog: [GitCommandRecord] {
        get { operationState.userOperationLog }
        set { operationState.userOperationLog = newValue }
    }
    var recentOperationIDs: [UUID] {
        get { operationState.recentOperationIDs }
        set { operationState.recentOperationIDs = newValue }
    }
    var operationLogCache: (key: String, value: [GitCommandRecord])? {
        get { operationState.operationLogCache }
        set { operationState.operationLogCache = newValue }
    }
    var userOperationLogVersion: Int {
        get { operationState.userOperationLogVersion }
        set { operationState.userOperationLogVersion = newValue }
    }
    var latestOperationKey: String? {
        get { operationState.latestOperationKey }
        set { operationState.latestOperationKey = newValue }
    }
    var latestOperationName: String {
        get { operationState.latestOperationName }
        set { operationState.latestOperationName = newValue }
    }
    var operationStarted: Date {
        get { operationState.operationStarted }
        set { operationState.operationStarted = newValue }
    }
    var currentUserOperationID: UUID {
        get { operationState.currentUserOperationID }
        set { operationState.currentUserOperationID = newValue }
    }
    var userOperationCancel: (() -> Void)? {
        get { operationState.userOperationCancel }
        set { operationState.userOperationCancel = newValue }
    }
    var userOperationTaskID: UUID? {
        get { operationState.userOperationTaskID }
        set { operationState.userOperationTaskID = newValue }
    }
    var networkPreflightID: UUID? {
        get { operationState.networkPreflightID }
        set { operationState.networkPreflightID = newValue }
    }
    var canCancelUserOperation: Bool {
        get { operationState.canCancelUserOperation }
        set { operationState.canCancelUserOperation = newValue }
    }
    var liveProgress: NetworkProgress? {
        get { operationState.liveProgress }
        set { operationState.liveProgress = newValue }
    }
    var progressOperationID: UUID? {
        get { operationState.progressOperationID }
        set { operationState.progressOperationID = newValue }
    }
    var progressRepository: URL? {
        get { operationState.progressRepository }
        set { operationState.progressRepository = newValue }
    }
    var isBusy: Bool {
        get { operationState.isBusy }
        set { operationState.isBusy = newValue }
    }
    var statusKey: String {
        get { operationState.statusKey }
        set { operationState.statusKey = newValue }
    }
    var statusArguments: [String] {
        get { operationState.statusArguments }
        set { operationState.statusArguments = newValue }
    }
    var errorMessage: String? {
        get { operationState.errorMessage }
        set { operationState.errorMessage = newValue }
    }
    var activityRecords: [(date: Date?, operation: String?, error: String?)] {
        get { operationState.activityRecords }
        set { operationState.activityRecords = newValue }
    }
    /// Recently begun/finished user operations, so command records delivered
    /// after the operation finished (or a new one began) still route home.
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
    var hasLatestOperation: Bool { latestOperationKey != nil }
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
    func rememberOperationID(_ id: UUID) {
        if !recentOperationIDs.contains(id) {
            recentOperationIDs.append(id)
            if recentOperationIDs.count > 32 { recentOperationIDs.removeFirst(recentOperationIDs.count - 32) }
        }
    }
    func prependSummary(_ record: GitCommandRecord) {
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
    var status: String { latestOperationKey.map { L10n.text($0, arguments: [operationName(latestOperationName)]) } ?? L10n.text(statusKey, arguments: statusArguments.map { operationName($0) as CVarArg }) }
    var error: String? {
        get { errorMessage.map(OperationFailure.display) }
        set { errorMessage = newValue }
    }
    func recordActivity(date: Date?, operation: String?, error: String?) {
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
    func setStatus(_ key: String, arguments: [String] = []) { if statusKey != key { statusKey = key }; if statusArguments != arguments { statusArguments = arguments } }
    func operationName(_ name: String) -> String { L10n.text(name) }
}
