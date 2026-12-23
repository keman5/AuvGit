import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

extension MainWindow {
    func runToolbarNetwork(_ operation: NetworkOperation, remoteName: String? = nil, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil, credentialRemote: String? = nil) {
        guard let repository = store.repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: repository, operation: operation, remoteName: credentialRemote ?? remoteName,
                                                             preferring: suppliedCredential)
            var credentialsByRemote: [String: NetworkCredential] = [:]
            if operation == .fetch, remoteName == nil {
                for remote in store.remoteNames {
                    if remote == credentialRemote, let credential {
                        credentialsByRemote[remote] = credential
                    } else if let stored = await authentication.credential(for: repository, operation: .fetch, remoteName: remote) {
                        credentialsByRemote[remote] = stored
                    }
                }
            }
            guard store.repository === repository, !store.isBusy else { return }
            let name = operation == .pull ? "Pull" : "Fetch"
            store.operation(name, onFailure: { error in
                Task { @MainActor in
                    let failedRemote = (error as? NetworkRemoteFailure)?.remote
                    let prompted = await authentication.presentIfNeeded(error: error, repository: repository, operation: operation, remoteName: failedRemote ?? remoteName,
                        isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                        runToolbarNetwork(operation, remoteName: remoteName, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget, credentialRemote: failedRemote)
                    }
                    if operation == .pull, !prompted, store.repository === repository {
                        confirmation = PendingAction(title: networkText("pullRecoveryTitle"), message: PullResultNotice(error: error).message, action: {}, informational: true)
                    }
                }
            }) { active in
                try await authentication.perform(with: credential) {
                    if operation == .pull {
                        let result = try await active.runNetwork(.pull, credential: credential, remoteName: remoteName, progress: { _ in })
                        if let outcome = result.pullOutcome, outcome.needsNotice, store.repository === active {
                            confirmation = PendingAction(title: networkText("pullRecoveryTitle"), message: PullResultNotice(outcome: outcome).message, action: {}, informational: true)
                        }
                    }
                    else {
                        let outcome: FetchOperationOutcome?
                        var failedRemotes: [String] = []
                        var fetchOutput = ""
                        if let remoteName { outcome = try await active.fetchAllRemoteBranches(remote: remoteName, credential: credential) }
                        else {
                            let result = try await active.runNetwork(.fetch, credential: credential,
                                                                     credentialsByRemote: credentialsByRemote,
                                                                     progress: { _ in })
                            outcome = result.fetchOutcome
                            failedRemotes = result.failedRemotes
                            fetchOutput = result.output
                        }
                        if let outcome, store.repository === active {
                            fetchResult = FetchResultPrompt(repository: active, outcome: outcome)
                        }
                        if let failedRemote = failedRemotes.first, store.repository === active {
                            // Partial success: prompt only for the failed remote.
                            _ = await authentication.presentIfNeeded(error: GitError(fetchOutput), repository: active, operation: .fetch, remoteName: failedRemote,
                                isCurrent: { store.canPresentAuthentication(for: active) }) { retry in
                                Task { @MainActor in
                                    for _ in 0..<300 where store.isBusy {
                                        try? await Task.sleep(for: .milliseconds(100))
                                    }
                                    runToolbarNetwork(.fetch, credential: retry.credential,
                                                      credentialSaveTarget: retry.credentialSaveTarget,
                                                      credentialRemote: failedRemote)
                                }
                            }
                        }
                    }
                }
                await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: operation, remoteName: remoteName)
            }
        }
    }
    func prepareToolbarPush() {
        guard let repository = store.repository, !store.isBusy else { return }
        Task { @MainActor in
            do {
                let request = try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                    try await repository.firstPushRequest()
                }
                guard store.repository === repository, !store.isBusy else { return }
                if let request { firstPushPrompt = FirstBranchPushPrompt(repository: repository, request: request); return }
                store.checkNetworkPreflight(.push) { hint in
                    let execute = { executeToolbarPush(repository) }
                    if case let .pushBehind(preview) = hint { forcePushPrompt = ForcePushPrompt(repository: repository, preview: preview) }
                    else if let hint { confirm(mainText("pushTitle"), networkPreflightMessage(hint), action: execute) }
                    else { execute() }
                }
            } catch { if store.repository === repository { store.report(error) } }
        }
    }
    func executeToolbarPush(_ repository: GitRepository, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: repository, operation: .push,
                                                             preferring: suppliedCredential)
            guard store.repository === repository, !store.isBusy else { return }
            store.operation("Push", onFailure: { error in
                if ForcePushRejection.isNonFastForward(error), store.repository === repository {
                    prepareRejectedPush(repository, credential: credential, credentialSaveTarget: credentialSaveTarget)
                } else {
                    Task { @MainActor in
                        _ = await authentication.presentIfNeeded(error: error, repository: repository, operation: .push,
                            isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                            executeToolbarPush(repository, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                        }
                    }
                }
            }) { active in
                try await authentication.perform(with: credential) {
                    if let preview = try await active.preparePush(credential: credential) {
                        await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: .push)
                        await MainActor.run {
                            if store.repository === active {
                                forcePushPrompt = ForcePushPrompt(repository: active, preview: preview,
                                                                  credential: credential, credentialSaveTarget: credentialSaveTarget)
                            }
                        }
                        throw CancellationError()
                    }
                    try await active.push(credential: credential)
                }
                await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: .push)
            }
        }
    }
    func prepareRejectedPush(_ repository: GitRepository, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: repository, operation: .push,
                                                             preferring: suppliedCredential)
            guard store.repository === repository, !store.isBusy else { return }
            store.operation("Push preview", onFailure: { error in
                Task { @MainActor in
                    _ = await authentication.presentIfNeeded(error: error, repository: repository, operation: .push,
                        isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                        prepareRejectedPush(repository, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
            }) { active in
                let preview = try await authentication.perform(with: credential) { try await active.prepareForcePush(credential: credential) }
                await saveToolbarCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: active, operation: .push)
                await MainActor.run {
                    guard store.repository === active else { return }
                    forcePushPrompt = ForcePushPrompt(repository: active, preview: preview,
                                                      credential: credential, credentialSaveTarget: credentialSaveTarget)
                }
            }
        }
    }
    func runToolbarForcePush(_ prompt: ForcePushPrompt, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === prompt.repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: prompt.repository, operation: .push,
                                                             preferring: suppliedCredential ?? prompt.credential)
            let saveTarget = suppliedCredential == nil ? prompt.credentialSaveTarget : credentialSaveTarget
            guard store.repository === prompt.repository, !store.isBusy else { return }
            store.operation(forcePushText("action"), onFailure: { error in
                Task { @MainActor in
                    _ = await authentication.presentIfNeeded(error: error, repository: prompt.repository, operation: .push,
                        isCurrent: { store.canPresentAuthentication(for: prompt.repository) }) { retry in
                        if retry.requiresFreshForcePushPreparation {
                            executeToolbarPush(prompt.repository, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                        } else {
                            runToolbarForcePush(prompt, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                        }
                    }
                }
            }, precondition: { repository in
                try await ForcePushLeaseGuard.precondition(repository: repository, preview: prompt.preview)
            }, verify: { repository in
                try await ForcePushLeaseGuard.verify(repository: repository, preview: prompt.preview)
            }) { active in
                _ = try await authentication.perform(with: credential) {
                    try await active.forcePush(prompt.preview, credential: credential) { _ in }
                }
                await saveToolbarCredentialAfterSuccess(credential, target: saveTarget, repository: active, operation: .push)
            }
        }
    }
    func saveToolbarCredentialAfterSuccess(_ credential: NetworkCredential?, target: RemoteAuthenticationTarget?, repository: GitRepository, operation: NetworkOperation, remoteName: String? = nil) async {
        guard let target, let credential else { return }
        do { try await authentication.save(credential, for: repository, operation: operation, remoteName: remoteName, expected: target) }
        catch {
            guard store.repository === repository else { return }
            store.error = OperationFailure.message(error, repository: repository.url)
        }
    }
}
