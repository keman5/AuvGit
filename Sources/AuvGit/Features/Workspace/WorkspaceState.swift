import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Workspace state cluster split out of RepositoryStore (repository
/// identity/opening, file list, commit draft). @Observable (macOS 14);
/// the store facade keeps the original names. Persisted fields
/// (repositoryURL/openRepositories/mode/fileFilter/commitMessage/amend)
/// report on the session channel; live fields never touch it.
@MainActor
@Observable
final class WorkspaceState {
    struct UnavailableRepository: Identifiable, Equatable {
        let path: String
        var directoryToInitialize: URL? = nil
        var id: String { path }
    }
    var repository: GitRepository? {
        willSet { notifyChange() }
        didSet { onRepositoryChanged?(oldValue, repository) }
    }
    var repositoryURL: URL? {
        willSet { notifyChange(session: true) }
        didSet { repositoryURLChanged.send(repositoryURL) }
    }
    var openRepositories: [String] = [] {
        willSet { notifyChange(session: true) }
    }
    var pendingRepositoryPath: String? {
        willSet { notifyChange() }
    }
    var unavailableRepository: UnavailableRepository? {
        willSet { notifyChange() }
    }
    var repositoryOperation: RepositoryOperationState? {
        willSet { notifyChange() }
    }
    var rebaseEditStop = false {
        willSet { notifyChange() }
    }
    var recreatableConflicts: Set<String> = [] {
        willSet { notifyChange() }
    }
    var files: [GitFile] = [] {
        willSet { notifyChange() }
        didSet { filesChanged.send(files) }
    }
    var filesGeneration = UUID() {
        willSet { notifyChange() }
    }
    var mode = "workspace" {
        willSet { notifyChange(session: true) }
    }
    var fileFilter = "" {
        willSet { notifyChange(session: true) }
    }
    var commitMessage = "" {
        willSet { notifyChange(session: true) }
    }
    var recentCommitMessages: [String] = [] {
        willSet { notifyChange() }
    }
    var workspaceCommitRequest: WorkspaceCommitRequest? {
        willSet { notifyChange() }
    }
    var amend = false {
        willSet { notifyChange(session: true) }
    }
    var workspaceStatusFailure: String? {
        willSet { notifyChange() }
    }
    /// Combine bridges for non-SwiftUI consumers that used the old
    /// published publishers for files/repositoryURL; SwiftUI uses
    /// Observation tracking instead.
    @ObservationIgnored let filesChanged = PassthroughSubject<[GitFile], Never>()
    @ObservationIgnored let repositoryURLChanged = PassthroughSubject<URL?, Never>()
    /// Set by RepositoryStore: rebinds the runtime and clears per-repository
    /// selection/detail state when the shown repository changes (the former
    /// repository didSet in the store).
    @ObservationIgnored var onRepositoryChanged: (@MainActor (GitRepository?, GitRepository?) -> Void)?
    /// Transitional bridge: set by RepositoryStore to forward cluster
    /// mutations to its objectWillChange synchronously, matching the old
    /// published-property invalidation timing for non-body consumers
    /// (WorkspaceProjects forwarding, App commands, creation runner).
    /// Remove once every consumer observes its cluster directly.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// Session-persisted fields only: forwarded synchronously, never
    /// coalesced, so live churn cannot request session encoding.
    @ObservationIgnored var onSessionChange: (@MainActor () -> Void)?
    func notifyChange(session: Bool = false) {
        onChange?()
        if session { onSessionChange?() }
    }
}

@MainActor
extension RepositoryStore {
    typealias UnavailableRepository = WorkspaceState.UnavailableRepository
    var repository: GitRepository? {
        get { workspaceState.repository }
        set { workspaceState.repository = newValue }
    }
    var repositoryURL: URL? {
        get { workspaceState.repositoryURL }
        set { workspaceState.repositoryURL = newValue }
    }
    var openRepositories: [String] {
        get { workspaceState.openRepositories }
        set { workspaceState.openRepositories = newValue }
    }
    var pendingRepositoryPath: String? {
        get { workspaceState.pendingRepositoryPath }
        set { workspaceState.pendingRepositoryPath = newValue }
    }
    var unavailableRepository: UnavailableRepository? {
        get { workspaceState.unavailableRepository }
        set { workspaceState.unavailableRepository = newValue }
    }
    var repositoryOperation: RepositoryOperationState? {
        get { workspaceState.repositoryOperation }
        set { workspaceState.repositoryOperation = newValue }
    }
    var rebaseEditStop: Bool {
        get { workspaceState.rebaseEditStop }
        set { workspaceState.rebaseEditStop = newValue }
    }
    var recreatableConflicts: Set<String> {
        get { workspaceState.recreatableConflicts }
        set { workspaceState.recreatableConflicts = newValue }
    }
    var files: [GitFile] {
        get { workspaceState.files }
        set { workspaceState.files = newValue }
    }
    var filesGeneration: UUID {
        get { workspaceState.filesGeneration }
        set { workspaceState.filesGeneration = newValue }
    }
    var mode: String {
        get { workspaceState.mode }
        set { workspaceState.mode = newValue }
    }
    var fileFilter: String {
        get { workspaceState.fileFilter }
        set { workspaceState.fileFilter = newValue }
    }
    var commitMessage: String {
        get { workspaceState.commitMessage }
        set { workspaceState.commitMessage = newValue }
    }
    var recentCommitMessages: [String] {
        get { workspaceState.recentCommitMessages }
        set { workspaceState.recentCommitMessages = newValue }
    }
    var workspaceCommitRequest: WorkspaceCommitRequest? {
        get { workspaceState.workspaceCommitRequest }
        set { workspaceState.workspaceCommitRequest = newValue }
    }
    var amend: Bool {
        get { workspaceState.amend }
        set { workspaceState.amend = newValue }
    }
    var workspaceStatusFailure: String? {
        get { workspaceState.workspaceStatusFailure }
        set { workspaceState.workspaceStatusFailure = newValue }
    }
}
