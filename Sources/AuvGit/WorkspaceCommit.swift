import SwiftUI
import GitCore
import AuvGitLocalization

/// Staged, untracked and unstaged files captured when the commit confirmation sheet
/// opens, so a change made while it is open cannot silently shrink the
/// scope the user just confirmed.
struct WorkspaceCommitScope: Equatable {
    let stagedPaths: Set<String>
    let untrackedPaths: Set<String>
    let unstagedFiles: Set<GitFile>
    init(files: [GitFile]) {
        stagedPaths = Set(files.filter(\.isStaged).map(\.path))
        untrackedPaths = Set(files.filter(\.isUntracked).map(\.path))
        unstagedFiles = Set(files.filter(\.isUnstaged))
    }
}

/// What an automatic stage-all (commit with nothing staged, or Stage All)
/// would sweep into the index, including the risky cases worth naming.
struct AutoStageSummary: Equatable {
    var totalCount = 0
    var untrackedCount = 0
    var largeFiles: [String] = []
    var nestedRepositories: [String] = []
    static let largeFileThreshold: Int64 = 50_000_000

    static func compute(files: [GitFile], root: URL) -> AutoStageSummary {
        var summary = AutoStageSummary()
        for file in files where file.isUnstaged && !file.isConflict {
            summary.totalCount += 1
            if file.isUntracked { summary.untrackedCount += 1 }
            let relative = file.path.hasSuffix("/") ? String(file.path.dropLast()) : file.path
            let target = root.appendingPathComponent(relative)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: target.path) else { continue }
            if attrs[.type] as? FileAttributeType == .typeDirectory {
                if FileManager.default.fileExists(atPath: target.appendingPathComponent(".git").path) {
                    summary.nestedRepositories.append(relative)
                }
            } else if let size = (attrs[.size] as? NSNumber)?.int64Value, size > largeFileThreshold {
                summary.largeFiles.append(relative)
            }
        }
        summary.largeFiles.sort(); summary.nestedRepositories.sort()
        return summary
    }

    var hasWarnings: Bool { !largeFiles.isEmpty || !nestedRepositories.isEmpty }
}

struct WorkspaceCommitRequest: Identifiable {
    let id = UUID()
    let repository: GitRepository
    let message: String
    let hasTrackedChanges: Bool
    var amending = false
    var scope = WorkspaceCommitScope(files: [])
    var summary = AutoStageSummary()
}

/// Pure commit-message edits, kept testable away from the async lookups.
enum CommitMessageEditing {
    static func shouldFillAmendMessage(currentMessage: String, repositoryMatches: Bool, amend: Bool) -> Bool {
        repositoryMatches && amend && currentMessage.isEmpty
    }

    static func appendingSignoff(to message: String, name: String, email: String) -> String {
        let line = "Signed-off-by: " + name + " <" + email + ">"
        let existing = message.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !existing.contains(line) else { return message }
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return line }
        return message + (message.hasSuffix("\n\n") ? "" : message.hasSuffix("\n") ? "\n" : "\n\n") + line
    }
}

extension RepositoryStore {
    var canCommit: Bool { commitPaneState.canCommit }

    /// One-line description of what committing now would include, shown in
    /// the commit pane so the automatic stage-all scope is never invisible.
    var commitScopeText: String? { commitPaneState.scopeText }

    /// Scope text and commit eligibility from a single pass over `files`;
    /// the commit pane body reads both on every publish.
    var commitPaneState: (scopeText: String?, canCommit: Bool) {
        // Body-evaluated: count only, never stat. AutoStageSummary.compute
        // stats every unstaged file for the large-file/nested-repository
        // warnings; that belongs in the one-shot commit/stage-all
        // confirmation, not in a view body that re-runs on every publish.
        var staged = 0, total = 0, untracked = 0, hasConflict = false
        for file in files {
            if file.isConflict { hasConflict = true }
            if file.isStaged { staged += 1 }
            else if file.isUnstaged && !file.isConflict {
                total += 1
                if file.isUntracked { untracked += 1 }
            }
        }
        let canCommit = repository != nil && workspaceStatusFailure == nil && pendingRepositoryPath == nil && !isBusy &&
            workspaceCommitRequest == nil &&
            !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (amend || !files.isEmpty) && !hasConflict &&
            (repositoryOperation?.requiresContinue != true || (amend && repositoryOperation == .rebase && rebaseEditStop)) &&
            !(amend && repositoryOperation == .merge)
        if let operation = repositoryOperation {
            if operation.requiresContinue && !(amend && operation == .rebase && rebaseEditStop) {
                return (workflowText("Finish the in-progress operation with Continue before committing."), canCommit)
            }
            if amend && operation == .merge { return (workflowText("Cannot amend while a merge is in progress."), canCommit) }
        }
        if staged > 0 {
            return (L10n.text("Only %ld staged file(s) will be committed.", table: "Workflow", arguments: [staged]), canCommit)
        }
        guard total > 0 else { return (nil, canCommit) }
        var text = L10n.text("No staged files: %ld changed file(s) will be staged automatically.", table: "Workflow", arguments: [total])
        if untracked > 0 {
            text += " " + L10n.text("Includes %ld untracked file(s).", table: "Workflow", arguments: [untracked])
        }
        return (text, canCommit)
    }

    func commit(includeUntracked: Bool? = nil) {
        commit(includeUntracked: includeUntracked, expectedScope: nil)
    }

    private func commit(includeUntracked: Bool?, expectedScope: WorkspaceCommitScope?) {
        guard canCommit, let repository else { return }
        let message = commitMessage, amending = amend
        isBusy = true
        Task {
            do {
                let current = try await repository.status()
                let operationState = try await repository.operationState()
                let editStop = operationState == .rebase && amending ? try await repository.rebaseStoppedForEdit() : false
                guard self.repository === repository else { isBusy = false; return }
                isBusy = false
                guard !current.contains(where: \.isConflict) else {
                    throw GitError(workflowText("Resolve conflicts before committing."))
                }
                if let operationState {
                    if operationState.requiresContinue && !editStop {
                        throw GitError(workflowText("Finish the in-progress operation with Continue before committing."))
                    }
                    if amending && operationState == .merge { throw GitError(workflowText("Cannot amend while a merge is in progress.")) }
                }
                let scope = WorkspaceCommitScope(files: current)
                let needsSheet = !current.contains(where: \.isStaged) && current.contains(where: \.isUntracked)
                if let expectedScope, expectedScope != scope {
                    // The confirmed scope no longer matches reality: ask again
                    // instead of silently committing a different set.
                    if needsSheet {
                        workspaceCommitRequest = WorkspaceCommitRequest(repository: repository, message: message,
                            hasTrackedChanges: current.contains { !$0.isUntracked && $0.isUnstaged },
                            amending: amending, scope: scope,
                            summary: AutoStageSummary.compute(files: current, root: repository.url))
                        return
                    }
                    throw GitError(workflowText("Workspace changed since this was confirmed. Review the staged files and try again."))
                }
                if needsSheet, includeUntracked == nil {
                    if workspaceCommitRequest == nil {
                        workspaceCommitRequest = WorkspaceCommitRequest(repository: repository, message: message,
                            hasTrackedChanges: current.contains { !$0.isUntracked && $0.isUnstaged },
                            amending: amending, scope: scope,
                            summary: AutoStageSummary.compute(files: current, root: repository.url))
                    }
                    return
                }
                operation(amending ? "修订提交" : "提交") { repo in
                    let latest = try await repo.status()
                    guard WorkspaceCommitScope(files: latest) == scope else {
                        throw GitError(workflowText("Workspace changed since this was confirmed. Review the staged files and try again."))
                    }
                    guard !latest.contains(where: \.isConflict) else {
                        throw GitError(workflowText("Resolve conflicts before committing."))
                    }
                    if let state = try await repo.operationState() {
                        let editStop = state == .rebase && amending ? try await repo.rebaseStoppedForEdit() : false
                        if (state.requiresContinue && !editStop) || (amending && state == .merge) {
                            throw GitError(workflowText("Finish the in-progress operation with Continue before committing."))
                        }
                    }
                    var autoStaged: [String] = []
                    if !latest.contains(where: \.isStaged) {
                        autoStaged = latest.filter { $0.isUnstaged && (!$0.isUntracked || includeUntracked == true) }.map(\.path)
                    }
                    do {
                        if !autoStaged.isEmpty { try await repo.stage(paths: autoStaged) }
                        try await repo.commit(message: message, amend: amending)
                    } catch {
                        // Roll back only the automatic staging, so a failed
                        // commit (hook, signing, …) does not silently change
                        // what the next commit would include.
                        if !autoStaged.isEmpty {
                            do { try await repo.unstage(paths: autoStaged) }
                            catch { throw GitError(error.localizedDescription + " " + workflowText("Automatic staging could not be rolled back; review the staged files.")) }
                        }
                        throw error
                    }
                    self.recordSuccessfulCommitMessage(message, for: repo.url)
                    if self.repository === repo, self.commitMessage == message {
                        self.commitMessage = ""; self.amend = false
                    }
                }
            } catch { isBusy = false; report(error) }
        }
    }

    func confirmWorkspaceCommit(_ request: WorkspaceCommitRequest, includeUntracked: Bool) {
        workspaceCommitRequest = nil
        guard repository === request.repository, commitMessage == request.message, amend == request.amending else { return }
        commit(includeUntracked: includeUntracked, expectedScope: request.scope)
    }

    func recordSuccessfulCommitMessage(_ message: String, for repositoryURL: URL) {
        commitHistory.record(message, for: repositoryURL)
        if self.repositoryURL == repositoryURL { recentCommitMessages = commitHistory.messages(for: repositoryURL) }
    }

    func clearRecentCommitMessages() {
        guard let repositoryURL else { return }
        commitHistory.clear(for: repositoryURL)
        recentCommitMessages = []
    }
}

struct WorkspaceCommitSheet: View {
    @ObservedObject var store: RepositoryStore
    let request: WorkspaceCommitRequest
    @SheetDismiss private var dismiss
    @State private var includeUntracked = true
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(workflowText("Commit workspace changes")).font(.headline)
            Text(workflowText(request.amending
                ? "There are no staged files. Amending will stage all tracked changes. Include untracked files too?"
                : "There are no staged files. All tracked changes will be staged and committed. Include untracked files too?"))
            Text(L10n.text("%ld changed file(s), including %ld untracked.", table: "Workflow",
                           arguments: [request.summary.totalCount, request.summary.untrackedCount]))
                .font(.caption).foregroundStyle(.secondary)
            if request.summary.hasWarnings {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(request.summary.largeFiles, id: \.self) { path in
                        Text(L10n.text("Large file over 50 MB: %@", table: "Workflow", arguments: [path]))
                    }
                    ForEach(request.summary.nestedRepositories, id: \.self) { path in
                        Text(L10n.text("Nested Git repository (staged as a gitlink): %@", table: "Workflow", arguments: [path]))
                    }
                }.font(.caption).foregroundStyle(.orange)
            }
            KeyViewProxy(label: workflowText("Include untracked files"), checked: includeUntracked) { includeUntracked.toggle() }
            HStack {
                DialogButton(workflowText("Cancel"), role: .cancel) { dismiss() }
                DialogButton(L10n.text("commit", table: "Main"), prominent: true) {
                    store.confirmWorkspaceCommit(request, includeUntracked: includeUntracked)
                    dismiss()
                }.disabled(!request.hasTrackedChanges && !includeUntracked)
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(24).frame(width: 360)
    }
}
