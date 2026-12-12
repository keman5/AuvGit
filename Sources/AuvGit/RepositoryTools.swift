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
    @SheetDismiss private var dismiss
    @State private var operation = RepositoryWorkflow.compare
    @State private var first = "HEAD~1"
    @State private var second = "HEAD"
    @State private var output = ""
    @State private var resultFailed = false
    @State private var busy = false
    @State private var confirm = false
    @State private var confirmForcePush = false
    @State private var compared: (String, String)?
    @State private var inspected: (String?, String)?
    @State private var pending: RepositoryToolsConfirmationRequest?
    @StateObject private var authentication = RemoteAuthenticationCoordinator()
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
    private func prepareConfirmation(_ repository: GitRepository, _ operation: RepositoryWorkflow, _ first: String, _ second: String,
                                     credential supplied: NetworkCredential? = nil,
                                     credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        busy = true
        resultFailed = false
        output = ""
        Task { @MainActor in
            let credential = operation == .forcePush
                ? await authentication.credential(for: repository, operation: .push, preferring: supplied)
                : supplied
            do {
                let request = try await authentication.perform(with: credential) {
                    try await RepositoryToolsConfirmationRequest.capture(repository: repository, operation: operation,
                                                                         first: first, second: second, credential: credential)
                }
                if let credentialSaveTarget, let credential {
                    try? await authentication.save(credential, for: repository, operation: .push, expected: credentialSaveTarget)
                }
                guard store.repository === repository, store.repositoryURL == repository.url else { busy = false; return }
                pending = request
                busy = false
                if request.forcePushPreview != nil { confirmForcePush = true }
                else { confirm = true }
            } catch {
                busy = false
                resultFailed = true
                output = OperationFailure.message(error, repository: store.repositoryURL)
                if operation == .forcePush {
                    _ = await authentication.presentIfNeeded(error: error, repository: repository, operation: .push,
                        isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                        guard store.repository === repository else { return }
                        prepareConfirmation(repository, operation, first, second,
                                            credential: retry.credential,
                                            credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
            }
        }
    }
    private func runConfirmed(_ request: RepositoryToolsConfirmationRequest,
                              credential supplied: NetworkCredential? = nil,
                              credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard !store.isBusy, store.repository === request.repository else { return }
        if request.operation != .forcePush {
            store.operation(request.operation.rawValue) { repository in try await request.perform(on: repository) }
            dismiss()
            return
        }
        // Keep the sheet alive so an authentication failure can prompt and
        // retry instead of dead-ending after dismissal.
        Task { @MainActor in
            let credential = await authentication.credential(for: request.repository, operation: .push,
                                                             preferring: supplied)
            guard !store.isBusy, store.repository === request.repository else { return }
            store.operation(request.operation.rawValue, onFailure: { error in
                resultFailed = true
                output = OperationFailure.message(error, repository: store.repositoryURL)
                Task { @MainActor in
                    _ = await authentication.presentIfNeeded(error: error, repository: request.repository, operation: .push,
                        isCurrent: { store.canPresentAuthentication(for: request.repository) }) { retry in
                        guard store.repository === request.repository else { return }
                        runConfirmed(request, credential: retry.credential,
                                     credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
            }, onSuccess: { dismiss() }) { repository in
                try await authentication.perform(with: credential) {
                    try await request.perform(on: repository, credential: credential)
                }
                if let credentialSaveTarget, let credential {
                    try? await authentication.save(credential, for: repository, operation: .push, expected: credentialSaveTarget)
                }
            }
        }
    }
    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(workflowText(label)).font(.callout)
            StableTextField(workflowText(label), text: text).textFieldStyle(.roundedBorder)
                .disabled(busy || store.isBusy)
        }
    }
    @ViewBuilder private var results: some View {
        if busy {
            VStack(spacing: 12) { ProgressView().controlSize(.small); Text(panelText("Running operation…")).foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if resultFailed {
            ScrollView {
                Text(output).font(.system(size: 12, design: .monospaced)).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        } else if operation == .compare, let refs = compared, let repo = store.repository {
            ReferenceChangesView(repository: repo, left: refs.0, right: refs.1).id(refs.0 + "\0" + refs.1)
        } else if (operation == .reflog || operation == .blame), let inspection = inspected, let repo = store.repository {
            StructuredHistoryView(repository: repo, blamePath: inspection.0, revision: inspection.1).id((inspection.0 ?? "") + inspection.1)
        } else if output.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass").font(.title2).foregroundStyle(.tertiary)
                Text(panelText("Run an operation to view its result.")).font(.callout).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView([.vertical, .horizontal]) {
                Text(output).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        }
    }
    private func loadPlan() {
        guard let repo = store.repository, !store.isBusy else { return }; let base = first
        busy = true; store.isBusy = true
        Task {
            await store.cancelBackgroundRepositorySync()
            do { let plan = try await repo.advancedOperation(.rebasePlan, first: base, second: ""); if operation == .interactiveRebase && first == base && store.repositoryURL == repo.url { second = plan } } catch { resultFailed = true; output = OperationFailure.message(error, repository: store.repositoryURL) }
            busy = false; store.isBusy = false
        }
    }
    private var firstLabel: String {
        switch operation {
        case .compare, .rebasePlan, .interactiveRebase: return "Base revision"
        case .stashRename: return "Stash reference"
        case .blame: return "File path"
        case .remoteAdd, .remoteRemove: return "Remote name"
        case .upstream: return "Remote branch"
        case .trackingBranch: return "Local branch name"
        case .annotatedTag, .tagDelete: return "Tag name"
        case .merge, .resetHard, .resetMixed, .resetSoft: return "Target revision"
        case .submoduleAdd: return "Repository URL"
        case .lfsTrack: return "File pattern"
        case .flowStart: return "Feature name"
        case .commitTemplate: return "Template file path"
        case .signingKey: return "Signing key ID"
        case .signingEnable: return "true / false"
        default: return ""
        }
    }
    private var secondLabel: String {
        switch operation {
        case .compare: return "Target revision"
        case .blame: return "Revision"
        case .remoteAdd: return "Repository URL"
        case .trackingBranch: return "Remote branch"
        case .annotatedTag: return "Annotation"
        case .partialStash, .stashRename: return "Stash message"
        case .submoduleAdd: return "Destination path"
        case .flowStart: return "Base branch"
        default: return ""
        }
    }
    private func run(_ repository: GitRepository, _ op: RepositoryWorkflow, _ a: String, _ b: String,
                     credential supplied: NetworkCredential? = nil,
                     credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard !store.isBusy, store.repositoryURL == repository.url else { return }
        busy = true; store.isBusy = true; output = ""; resultFailed = false
        Task { @MainActor in
            await store.cancelBackgroundRepositorySync()
            let credential = op == .pushPreview
                ? await authentication.credential(for: repository, operation: .pushPreview, preferring: supplied)
                : supplied
            do {
                if op == .blame || op == .reflog { inspected = (op == .blame ? a : nil, b.isEmpty ? "HEAD" : b); output = "" }
                else {
                    output = try await authentication.perform(with: credential) {
                        try await repository.advancedOperation(op, first: a, second: b, credential: credential)
                    }
                }
                if let credentialSaveTarget, let credential {
                    try? await authentication.save(credential, for: repository, operation: .pushPreview, expected: credentialSaveTarget)
                }
                if op == .compare { compared = (a, b) }
                if output.isEmpty { output = workflowText("Completed") }
            } catch {
                resultFailed = true; output = OperationFailure.message(error, repository: store.repositoryURL)
                busy = false; store.isBusy = false
                if op == .pushPreview {
                    _ = await authentication.presentIfNeeded(error: error, repository: repository, operation: .pushPreview,
                        isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                        guard store.repository === repository else { return }
                        run(repository, op, a, b, credential: retry.credential,
                            credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
                return
            }
            busy = false; store.isBusy = false
        }
    }
}

extension Notification.Name {
    static let auvGitRepositoryCreated = Notification.Name("AuvGitRepositoryCreated")
}

struct CreateRepositorySheet: View {
    @ObservedObject var store: RepositoryStore
    @SheetDismiss private var dismiss
    @ObservedObject private var creation: RepositoryCreationOperation
    init(store: RepositoryStore) {
        self.store = store
        _creation = ObservedObject(wrappedValue: store.creationOperation)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(workflowText("Create Repository")).font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 12) {
                KeyViewProxy(label: workflowText("Clone existing repository"), checked: creation.clone) { creation.clone.toggle() }
                    .onChange(of: creation.clone) { _, value in
                        if value { creation.cloneDestination.sourceChanged(creation.source); creation.destination = creation.cloneDestination.path }
                        else { creation.authenticationRequested = false; creation.sshAuthenticationRequested = false; creation.username = ""; creation.password = ""; creation.keyPassphrase = ""; creation.privateKey = nil }
                    }
                if creation.clone {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(workflowText("Clone URL or local path")).font(.callout)
                        StableTextField(workflowText("Clone URL or local path"), text: $creation.source).textFieldStyle(.roundedBorder)
                            .onChange(of: creation.source) { _, value in
                                creation.authenticationRequested = false; creation.username = ""; creation.password = ""; creation.error = ""
                                creation.sshAuthenticationRequested = false; creation.privateKey = nil; creation.keyPassphrase = ""
                                creation.cloneDestination.sourceChanged(value); creation.destination = creation.cloneDestination.path
                            }
                    }
                    if creation.authenticationRequested {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text(workflowText("HTTPS authentication")).font(.headline)
                            StableTextField(workflowText("Username"), text: $creation.username).textFieldStyle(.roundedBorder)
                            SecureField(workflowText("Password or personal access token"), text: $creation.password).textFieldStyle(.roundedBorder)
                            KeyViewProxy(label: workflowText("Save authenticated credentials in macOS Keychain"), checked: creation.saveCredential) { creation.saveCredential.toggle() }
                            Text(workflowText("Git saves credentials after authentication succeeds, even if cloning fails later.")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if creation.sshAuthenticationRequested {
                        Divider()
                        Text(networkText("sshPrivateKey")).font(.headline)
                        StableTextField(networkText("username"), text: $creation.username).textFieldStyle(.roundedBorder)
                        HStack {
                            Text(creation.privateKey?.path ?? networkText("noPrivateKeySelected"))
                                .lineLimit(1).truncationMode(.middle)
                            KeyViewProxy(label: networkText("choosePrivateKey")) {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
                                panel.showsHiddenFiles = true
                                if panel.runModal() == .OK { creation.privateKey = panel.url }
                            }
                        }
                        SecureField(networkText("keyPassphraseOptional"), text: $creation.keyPassphrase).textFieldStyle(.roundedBorder)
                        KeyViewProxy(label: workflowText("Save authenticated credentials in macOS Keychain"), checked: creation.saveCredential) { creation.saveCredential.toggle() }
                        Text(networkText("sshCredentialScope")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(workflowText("Destination folder")).font(.callout)
                    HStack(spacing: 8) {
                        StableTextField(workflowText("Destination folder"), text: Binding(get: { creation.destination }, set: {
                            creation.destination = $0
                            if creation.clone { creation.cloneDestination.edit($0) }
                        })).textFieldStyle(.roundedBorder)
                        KeyViewProxy(label: workflowText(creation.clone ? "Choose parent folder…" : "Choose…")) {
                            let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
                            if creation.clone { panel.directoryURL = creation.cloneDestination.parent }
                            if panel.runModal() == .OK, let folder = panel.url {
                                if creation.clone { creation.cloneDestination.chooseParent(folder, source: creation.source); creation.destination = creation.cloneDestination.path }
                                else { creation.destination = folder.path }
                            }
                        }
                    }
                }
            }.disabled(creation.busy)
            if !creation.error.isEmpty { Text(creation.error).font(.callout).foregroundStyle(.orange).textSelection(.enabled) }
            Divider()
            HStack(spacing: 8) {
                if creation.busy { ProgressView().controlSize(.small) }
                if creation.busy {
                    DialogButton(networkText("cancel"), role: .cancel) { creation.cancel() }
                } else {
                    DialogButton(workflowText("Cancel"), role: .cancel) { dismiss() }
                }
                KeyViewProxy(label: workflowText(creation.authenticationRequested || creation.sshAuthenticationRequested ? "Retry Clone" : "Create"), prominent: true, minimumWidth: AuvGitDialogButtonStyle.minimumWidth) { creation.create() }
                    .disabled(creation.busy || CloneDestination.targetURL(creation.destination) == nil || (creation.clone && creation.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || (creation.authenticationRequested && (creation.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || creation.password.isEmpty)))
                    .disabled(creation.sshAuthenticationRequested && (creation.privateKey == nil || creation.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.controlSize(.small).interactiveDismissDisabled(creation.busy).padding(20).frame(width: 440)
            .nativeFocusRoot(reusingParent: true)
            .background(RepositoryCreationAlerts(creation: creation, inForm: true))
            .onChange(of: creation.clone) { _, _ in creation.saveDraft() }
            .onChange(of: creation.source) { _, _ in creation.saveDraft() }
            .onChange(of: creation.destination) { _, _ in creation.saveDraft() }
            .onChange(of: creation.cloneDestination) { _, _ in creation.saveDraft() }
            .onDisappear { creation.endPresentation() }
    }
}

struct RepositoryCreationAlerts: View {
    @ObservedObject var creation: RepositoryCreationOperation
    var inForm = false
    var body: some View {
        Color.clear.frame(width: 0, height: 0).auvGitAlert(item: Binding(
            get: { creation.isPresented == inForm ? creation.prompt : nil },
            set: { creation.prompt = $0 }
        )) { prompt in
            switch prompt {
            case .replace(let target):
                return AuvGitAlert(title: workflowText("Destination already exists"),
                    message: workflowText("Move the existing folder to Trash and clone again? All existing contents will be moved to Trash.") + "\n\n" + target.path,
                    buttons: [AuvGitAlertButton(workflowText("Cancel"), role: .cancel),
                        AuvGitAlertButton(workflowText("Move to Trash and Clone Again"), role: .destructive) {
                            Task { creation.replaceAndCreate(target) }
                        }])
            case .retry(let message):
                return AuvGitAlert(title: workflowText("Clone failed"), message: message + "\n\n" + workflowText("Retry cloning this repository?"),
                    buttons: [AuvGitAlertButton(workflowText("Cancel"), role: .cancel),
                        AuvGitAlertButton(workflowText("Retry Clone")) { Task { creation.create() } }])
            }
        }
        .environment(\.isEnabled, true)
    }
}

struct HistoricalRecordsView: View {
    let text: String
    let repository: GitRepository?
    @State private var selected: Set<Int> = []
    @State private var error = ""
    var body: some View {
        VStack {
            List(selection: $selected) {
                ForEach(Array(text.split(separator: "\n").enumerated()), id: \.offset) { index, line in
                    Text(String(line)).font(.system(size: 12, design: .monospaced)).tag(index)
                }
            }.contextMenu(forSelectionType: Int.self) { rows in
                let lines = text.split(separator: "\n").map(String.init)
                let chosen = rows.sorted().compactMap { lines.indices.contains($0) ? lines[$0] : nil }
                if chosen.count == 1, let line = chosen.first { Button(workflowText("Open commit")) { open(line) } }
                if !chosen.isEmpty { Button(workflowText("Copy record")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(chosen.joined(separator: "\n"), forType: .string) } }
            } primaryAction: { rows in
                let lines = text.split(separator: "\n").map(String.init)
                if let row = rows.sorted().first, lines.indices.contains(row) { open(lines[row]) }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
        }
    }
    private func open(_ line: String) {
        guard let repository, let word = line.split(separator: " ").first else { return }
        let revision = String(word).trimmingCharacters(in: CharacterSet(charactersIn: "^"))
        Task { do { let hash = try await repository.workflowRevision(revision); if let commit = try await repository.log(limit: 1, ref: hash).first { CommitDetailPresenter.show(commit: commit, repository: repository) } } catch { self.error = OperationFailure.message(error) } }
    }
}
