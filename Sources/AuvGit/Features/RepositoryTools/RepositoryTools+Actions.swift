import SwiftUI
import GitCore
import AuvGitLocalization

extension RepositoryTools {
    func prepareConfirmation(_ repository: GitRepository, _ operation: RepositoryWorkflow, _ first: String, _ second: String,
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
    func runConfirmed(_ request: RepositoryToolsConfirmationRequest,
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
    func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(workflowText(label)).font(.callout)
            StableTextField(workflowText(label), text: text).textFieldStyle(.roundedBorder)
                .disabled(busy || store.isBusy)
        }
    }
    @ViewBuilder var results: some View {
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
    func loadPlan() {
        guard let repo = store.repository, !store.isBusy else { return }; let base = first
        busy = true; store.isBusy = true
        Task {
            await store.cancelBackgroundRepositorySync()
            do { let plan = try await repo.advancedOperation(.rebasePlan, first: base, second: ""); if operation == .interactiveRebase && first == base && store.repositoryURL == repo.url { second = plan } } catch { resultFailed = true; output = OperationFailure.message(error, repository: store.repositoryURL) }
            busy = false; store.isBusy = false
        }
    }
    var firstLabel: String {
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
    var secondLabel: String {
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
    func run(_ repository: GitRepository, _ op: RepositoryWorkflow, _ a: String, _ b: String,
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
