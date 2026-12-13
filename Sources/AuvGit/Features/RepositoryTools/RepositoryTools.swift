import SwiftUI
import GitCore
import AuvGitLocalization

func workflowText(_ key: String) -> String { L10n.text(key, table: "Workflow") }
func panelText(_ key: String) -> String { L10n.text(key, table: "VisualPanels") }

struct RepositoryToolsConfirmationRequest {
    let repository: GitRepository
    let operation: RepositoryWorkflow
    let first: String
    let second: String
    let resetContext: GitResetContext?
    let stash: GitStash?
    let forcePushPreview: ForcePushPreview?
    let tag: ManagedTag?

    static func capture(repository: GitRepository, operation: RepositoryWorkflow, first: String, second: String,
                        credential: NetworkCredential? = nil) async throws -> Self {
        let resetContext: GitResetContext?
        if operation == .resetSoft || operation == .resetMixed || operation == .resetHard {
            resetContext = try await repository.resetContext(for: first)
        } else { resetContext = nil }
        let stash: GitStash?
        if operation == .stashRename {
            guard let selected = try await repository.stashes().first(where: { $0.ref == first }) else {
                throw GitError("Stash selection changed. Reopen the rename confirmation.")
            }
            stash = selected
        } else { stash = nil }
        let tag: ManagedTag?
        if operation == .tagDelete {
            guard let selected = try await repository.managedTags().first(where: { $0.name == first }) else {
                throw GitError("The local tag changed after confirmation. Confirm its deletion again.")
            }
            tag = selected
        } else { tag = nil }
        let forcePushPreview = operation == .forcePush ? try await repository.prepareForcePush(credential: credential) : nil
        return Self(repository: repository, operation: operation, first: first, second: second, resetContext: resetContext, stash: stash, forcePushPreview: forcePushPreview, tag: tag)
    }

    func perform(on activeRepository: GitRepository, credential: NetworkCredential? = nil) async throws {
        guard activeRepository.url.standardizedFileURL == repository.url.standardizedFileURL else {
            throw GitError("Repository changed. Reopen the operation confirmation.")
        }
        if let forcePushPreview {
            guard operation == .forcePush else { throw GitError("Invalid force-push confirmation") }
            _ = try await activeRepository.forcePush(forcePushPreview, credential: credential, progress: { _ in })
        } else if let context = resetContext {
            let mode: GitResetMode
            switch operation {
            case .resetSoft: mode = .soft
            case .resetMixed: mode = .mixed
            case .resetHard: mode = .hard
            default: throw GitError("Invalid reset confirmation")
            }
            guard let target = context.targetCommit else { throw GitError("Reset target is missing. Reopen the confirmation.") }
            _ = try await activeRepository.reset(to: target, mode: mode, expected: context)
        } else if let tag {
            guard operation == .tagDelete else { throw GitError("Invalid tag confirmation") }
            try await activeRepository.deleteManagedTag(name: tag.name, expectedObjectHash: tag.objectHash)
        } else if let stash {
            guard operation == .stashRename else { throw GitError("Invalid stash confirmation") }
            _ = try await activeRepository.renameStash(stash, message: second)
        } else {
            _ = try await activeRepository.advancedOperation(operation, first: first, second: second, credential: credential)
        }
    }
}

struct RepositoryTools: View {
    @ObservedObject var store: RepositoryStore
    @SheetDismiss var dismiss
    @State var operation = RepositoryWorkflow.compare
    @State var first = "HEAD~1"
    @State var second = "HEAD"
    @State var output = ""
    @State var resultFailed = false
    @State var busy = false
    @State var confirm = false
    @State var confirmForcePush = false
    @State var compared: (String, String)?
    @State var inspected: (String?, String)?
    @State var pending: RepositoryToolsConfirmationRequest?
    @StateObject var authentication = RemoteAuthenticationCoordinator()
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(workflowText("Repository Tools")).font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 12) {
                Picker(workflowText("Operation"), selection: $operation) {
                    Section(workflowText("Inspect")) { ForEach(RepositoryWorkflow.allCases.filter { !$0.writes }) { item in Text(workflowText(item.rawValue)).tag(item) } }
                    Section(workflowText("Change")) { ForEach(RepositoryWorkflow.allCases.filter { $0.writes }) { item in Text(workflowText(item.rawValue)).tag(item) } }
                }
                .fixedSize(horizontal: true, vertical: false)
                .disabled(busy || store.isBusy)
                .onChange(of: operation) { _, _ in
                    output = ""; resultFailed = false; compared = nil; inspected = nil
                    first = operation == .compare ? "HEAD~1" : ""
                    second = operation == .compare || operation == .blame ? "HEAD" : ""
                }
                if operation == .interactiveRebase {
                    RebaseWorkflowView(store: store, onClose: { dismiss() })
                } else {
                    Text(workflowText(operation.rawValue + ".help"))
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    if !firstLabel.isEmpty, operation != .partialStash { field(firstLabel, text: $first) }
                    if !secondLabel.isEmpty { field(secondLabel, text: $second) }
                    if operation == .partialStash {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(workflowText("File path")).font(.callout)
                            TextEditor(text: $first).font(.system(.caption, design: .monospaced))
                                .frame(height: 88).overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: .separatorColor)))
                                .disabled(busy || store.isBusy)
                        }
                    }
                }
            }
            if operation != .interactiveRebase {
                GroupBox(resultFailed ? L10n.text("Operation failed") : panelText("Results")) { results.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
                    .frame(maxHeight: .infinity)
            }
            if operation != .interactiveRebase {
                Divider()
                HStack(spacing: 8) {
                    if busy || store.isBusy { ProgressView().controlSize(.small) }
                    DialogButton(workflowText("Close"), role: .cancel) { dismiss() }
                        .disabled(busy || store.isBusy)
                    DialogButton(workflowText(operation.writes ? "Run change…" : "Read"), prominent: true) {
                        if operation.writes, let repo = store.repository { prepareConfirmation(repo, operation, first, second) }
                        else if let repo = store.repository { run(repo, operation, first, second) }
                    }
                    .disabled(busy || store.isBusy || store.repository == nil || (!firstLabel.isEmpty && first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || (operation == .partialStash && first.isEmpty))
                }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
            }
        }
        .controlSize(.small)
        .onChange(of: store.repositoryURL) { _, _ in authentication.cancel() }
        .onDisappear { authentication.cancel() }
        .auvGitSheet(item: $authentication.request) { request in
            RemoteAuthenticationSheet(request: request, error: authentication.submissionError, isSubmitting: authentication.isSubmitting, submit: { submission in
                Task { await authentication.submit(submission, requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            }, cancel: { authentication.cancel() }, trustHostKey: {
                Task { await authentication.trustHostKey(requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            })
        }
        .onChange(of: confirm) { _, value in if !value { pending = nil } }
        .interactiveDismissDisabled(busy || store.isBusy).padding(20).frame(width: operation == .interactiveRebase ? 1100 : 850, height: operation == .interactiveRebase ? 850 : 640)
        .auvGitSheet(isPresented: $confirmForcePush) {
            if let request = pending, let preview = request.forcePushPreview {
                ForcePushConfirmation(preview: preview) {
                    confirmForcePush = false; pending = nil
                } execute: {
                    confirmForcePush = false; pending = nil; runConfirmed(request)
                }
            }
        }
        .auvGitAlert(workflowText("Confirm repository change"), isPresented: $confirm) {
            AuvGitAlertButton(workflowText("Cancel"), role: .cancel) { pending = nil }
            AuvGitAlertButton(workflowText("Continue"), role: operation == .resetHard ? .destructive : nil) {
                if let request = pending { pending = nil; runConfirmed(request) }
            }
        } message: { Text(workflowText(operation.rawValue) + "\n" + first + "\n" + second + "\n" + workflowText(operation.rawValue + ".help")) }
    }
}
