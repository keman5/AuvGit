import SwiftUI
import GitCore
import AuvGitLocalization

struct HistoryResetRequest: Identifiable {
    let id = UUID()
    let commit: GitCommit
    let context: GitResetContext
    let advanced: Bool
    /// True when no commit was selected and the target fell back to HEAD;
    /// the sheet must say so instead of implying a selected commit.
    var targetsHeadWithoutSelection = false
    var repositoryURL: URL { context.repositoryURL }
}

@MainActor
extension RepositoryStore {
    func historyResetRequest(advanced: Bool, targetCommit: GitCommit? = nil) async throws -> HistoryResetRequest? {
        guard let repository, !isBusy else { return nil }
        // Menu and toolbar clicks can move focus without changing the selected commit.
        let selectedHash = selectedCommit.flatMap { hash in
            historyVirtualRows.contains(where: { $0.id == hash }) ? nil : hash
        }
        let selected = targetCommit ?? commits.first { $0.hash == selectedHash }
        let context = try await repository.resetContext()
        guard self.repository === repository, !isBusy else { return nil }
        let commit: GitCommit?
        if let selected {
            commit = selected
        } else {
            commit = try await repository.log(limit: 1, ref: selectedHash ?? context.head).first
        }
        guard let commit, self.repository === repository, !isBusy else { return nil }
        return HistoryResetRequest(commit: commit, context: context, advanced: advanced,
                                   targetsHeadWithoutSelection: targetCommit == nil && selectedHash == nil)
    }

    func presentHistoryReset(advanced: Bool, targetCommit: GitCommit? = nil,
                             in presentation: Binding<HistoryResetRequest?>) {
        guard presentation.wrappedValue == nil, let repository, !isBusy else { return }
        Task {
            guard self.repository === repository else { return }
            do {
                if let request = try await historyResetRequest(advanced: advanced, targetCommit: targetCommit),
                   presentation.wrappedValue == nil {
                    presentation.wrappedValue = request
                }
            } catch {
                if self.repository === repository { report(error) }
            }
        }
    }

    func startHistoryReset(_ request: HistoryResetRequest, mode: GitResetMode,
                           onFailure: ((Error) -> Void)? = nil, onSuccess: (() -> Void)? = nil) throws {
        let context = request.context
        guard repository?.url == request.repositoryURL else {
            throw GitError("Repository or HEAD changed. Reopen the reset confirmation.")
        }
        if let workspaceStatusFailure { throw GitError(workspaceStatusFailure) }
        let started = operation(historyActionText(request.advanced ? "resetAdvanced" : "reset"),
                                waitForBackgroundSync: false, onFailure: onFailure, onSuccess: onSuccess,
                                precondition: { repository in
                                    // Re-check the confirmed HEAD at execution time;
                                    // reset(expected:) checks again inside GitCore.
                                    let current = try await repository.resetContext()
                                    guard current.head == context.head, current.reference == context.reference else {
                                        throw GitError("Repository or HEAD changed. Reopen the reset confirmation.")
                                    }
                                },
                                verify: { repository in
                                    let current = try await repository.resetContext()
                                    guard current.head == request.commit.hash else {
                                        throw GitError("Repository or HEAD changed. Reopen the reset confirmation.")
                                    }
                                }) { repository in
            _ = try await repository.reset(to: request.commit.hash, mode: mode, expected: context)
        }
        guard started else { throw GitError(L10n.text("busy", table: "HistoryReset")) }
    }
}

struct HistoryResetSheet: View {
    @ObservedObject var store: RepositoryStore
    let request: HistoryResetRequest
    @SheetDismiss private var dismiss
    @State private var mode = GitResetMode.mixed
    @State private var error: String?
    @State private var resetting = false
    private var selectedMode: GitResetMode { request.advanced ? mode : .hard }
    private func text(_ key: String) -> String { L10n.text(key, table: "HistoryReset") }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(historyActionText(request.advanced ? "resetAdvanced" : "reset")).font(.title3.weight(.semibold))
            if request.targetsHeadWithoutSelection {
                Label(text("headFallback"), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.orange)
            }
            Text(request.commit.subject).lineLimit(3)
            Text(request.commit.hash).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Text(request.context.reference).font(.caption).foregroundStyle(.secondary)
            if request.advanced {
                VStack(alignment: .leading, spacing: 6) {
                    Text(text("mode"))
                    ForEach(GitResetMode.allCases, id: \.self) { option in
                        KeyViewProxy(label: text(option.rawValue), checked: mode == option, radio: true) {
                            mode = option
                        }.disabled(resetting)
                    }
                }
            }
            Text(text(selectedMode.rawValue + "Message")).font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                DialogButton(workflowText(resetting ? "Close" : "Cancel"), prominent: selectedMode == .hard, role: .cancel) { dismiss() }
                DialogButton(text(resetting ? "resetting" : "confirm"), prominent: selectedMode != .hard, role: selectedMode == .hard ? .destructive : nil) {
                    guard !resetting else { return }
                    error = nil
                    do {
                        try store.startHistoryReset(request, mode: selectedMode, onFailure: { failure in
                            resetting = false
                            error = OperationFailure.display(failure.localizedDescription)
                        }, onSuccess: { dismiss() })
                        resetting = true
                    } catch {
                        self.error = OperationFailure.message(error, repository: request.repositoryURL)
                    }
                }.disabled(resetting)
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(22).frame(width: 360)
    }
}
