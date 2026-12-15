import SwiftUI
import GitCore

struct FirstBranchPushPrompt: Identifiable {
    let repository: GitRepository
    let request: FirstBranchPushRequest
    var id: UUID { request.id }
}

struct FirstBranchPushSheet: View {
    @ObservedObject var store: RepositoryStore
    let prompt: FirstBranchPushPrompt
    let close: () -> Void
    var submit: ((String, String) -> Void)? = nil
    @StateObject private var authentication = RemoteAuthenticationCoordinator()
    @State private var remote: String
    @State private var branch: String
    @State private var error = ""

    init(store: RepositoryStore, prompt: FirstBranchPushPrompt, close: @escaping () -> Void, submit: ((String, String) -> Void)? = nil) {
        self.store = store; self.prompt = prompt; self.close = close
        self.submit = submit
        _remote = State(initialValue: prompt.request.remotes.contains("origin") ? "origin" : prompt.request.remotes.first ?? "")
        _branch = State(initialValue: prompt.request.branch)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(networkText("firstPushTitle")).font(.title3.weight(.semibold))
            Text(networkText("firstPushHint")).font(.callout).foregroundStyle(.secondary)
            Text(prompt.request.branch).font(.system(.body, design: .monospaced))
            if prompt.request.remotes.isEmpty {
                Text(panelText("No configured remotes")).foregroundStyle(.orange)
            } else {
                Picker(workflowText("Remote name"), selection: $remote) {
                    ForEach(prompt.request.remotes, id: \.self) { Text($0).tag($0) }
                }.auvGitCompactPicker()
                HStack {
                    StableTextField(sidebarRefinementText("Remote Branch"), text: $branch).textFieldStyle(.roundedBorder)
                    Menu(networkText("chooseExistingBranch")) {
                        ForEach(prompt.request.remoteBranches.filter { $0.name.hasPrefix(remote + "/") }) { item in
                            let name = String(item.name.dropFirst(remote.count + 1))
                            Button(name) { branch = name }
                        }
                    }.fixedSize()
                }
                Text(networkText("firstPushDestination") + " " + remote + "/" + branch).font(.caption).foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            HStack {
                if store.isBusy { ProgressView().controlSize(.small) }
                DialogButton(networkText("cancel"), role: .cancel, action: close).disabled(store.isBusy)
                DialogButton(networkText("executePush"), prominent: true) { push() }
                    .disabled(store.isBusy || remote.isEmpty || branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(24).frame(width: 490)
        .interactiveDismissDisabled(store.isBusy)
        .onChange(of: store.repositoryURL) { _, _ in authentication.cancel(); close() }
        .onDisappear { authentication.cancel() }
        .auvGitSheet(item: $authentication.request, focusesOnPresentation: false) { request in
            RemoteAuthenticationSheet(request: request, error: authentication.submissionError, isSubmitting: authentication.isSubmitting,
                submit: { submission in
                    Task { await authentication.submit(submission, requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
                }, cancel: { authentication.cancel() }, trustHostKey: {
                    Task { await authentication.trustHostKey(requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
                })
        }
    }

    private func push() {
        guard store.repository === prompt.repository, !store.isBusy else { return }
        let selectedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        if let submit { submit(remote, selectedBranch); return }
        store.submitFirstBranchPush(prompt, remote: remote, branch: selectedBranch, authentication: authentication,
                                    onError: { error = $0.map { OperationFailure.message($0, repository: prompt.repository.url) } ?? "" },
                                    onSuccess: close)
    }
}

extension RepositoryStore {
    func submitFirstBranchPush(_ prompt: FirstBranchPushPrompt, remote: String, branch: String,
                               authentication: RemoteAuthenticationCoordinator, credential supplied: NetworkCredential? = nil,
                               credentialSaveTarget: RemoteAuthenticationTarget? = nil, onError: ((Error?) -> Void)? = nil, onSuccess: (() -> Void)? = nil) {
        let repository = prompt.repository
        guard self.repository === repository, !isBusy else { return }
        Task { [self, authentication] in
            let credential = await authentication.credential(for: repository, operation: .push, remoteName: remote,
                                                             preferring: supplied)
            guard self.repository === repository, !isBusy else { return }
            onError?(nil)
            operation("Push", onFailure: { failure in
                onError?(failure)
                Task { [self, authentication] in
                    await authentication.presentIfNeeded(error: failure, repository: repository, operation: .push, remoteName: remote,
                        isCurrent: { self.canPresentAuthentication(for: repository) }) { [weak self, weak authentication] retry in
                        guard let self, let authentication else { return }
                        self.submitFirstBranchPush(prompt, remote: remote, branch: branch, authentication: authentication,
                                                   credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget,
                                                   onError: onError, onSuccess: onSuccess)
                    }
                }
            }) { active in
                try await authentication.perform(with: credential) {
                    try await active.pushFirstBranch(prompt.request, remote: remote, remoteBranch: branch, credential: credential)
                }
                if let credentialSaveTarget, let credential {
                    do { try await authentication.save(credential, for: active, operation: .push, remoteName: remote, expected: credentialSaveTarget) }
                    catch { self.report(error) }
                }
                onSuccess?()
            }
        }
    }
}
