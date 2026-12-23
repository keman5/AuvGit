import SwiftUI
import GitCore
import AuvGitLocalization

extension NetworkOperationsView {
    func run(_ operation: NetworkOperation) {
        guard let repository = store.repository, !store.isBusy, task == nil else { return }
        if operation != .pushPreview, let submit { submit(operation); return }
        if operation == .fetch { runVerified(operation); return }
        if operation == .push || operation == .pushPreview {
            Task { @MainActor in
                do {
                    let request = try await GitCommandLog.$suppressRoutineReads.withValue(true) {
                        try await repository.firstPushRequest()
                    }
                    guard store.repository === repository, !store.isBusy, task == nil else { return }
                    if let request { firstPushPrompt = FirstBranchPushPrompt(repository: repository, request: request); return }
                    runPreflight(operation, repository: repository)
                } catch {
                    guard store.repository === repository else { return }
                    output = OperationFailure.message(error, repository: repository.url)
                }
            }
        } else { runPreflight(operation, repository: repository) }
    }
    func runPreflight(_ operation: NetworkOperation, repository: GitRepository) {
        store.checkNetworkPreflight(operation) { hint in
            if operation == .pull { pullPrompt = PullOperationPrompt(repository: repository, hint: hint) }
            else if case let .pushBehind(preview) = hint { forcePushPrompt = ForcePushPrompt(repository: repository, preview: preview) }
            else if let hint { preflightPrompt = NetworkPreflightPrompt(operation: operation, repository: repository, hint: hint) }
            else { runVerified(operation) }
        }
    }
    func runVerified(_ operation: NetworkOperation, credential suppliedCredential: NetworkCredential? = nil,
                             credentialSaveTarget: RemoteAuthenticationTarget? = nil, acceptsMigratedPushIdentity: Bool = false,
                             credentialRemote: String? = nil) {
        guard let repository = store.repository, !store.isBusy, task == nil else { return }
        let expected = previewReady ? previewIdentity : nil, expectedRepository = previewRepository
        let name = operation == .fetch ? "Fetch" : operation == .pull ? "Pull" : operation == .push ? "Push" : "Push preview"
        store.beginUserOperation(name)
        let operationID = store.currentUserOperationID
        let progress: @Sendable (NetworkProgress) -> Void = progressHandler(for: repository, operationID: operationID)
        store.isBusy = true; events = []; output = ""; previewReady = false
        task = Task { @MainActor in
            await store.cancelBackgroundRepositorySync()
            let credential = await authentication.credential(for: repository, operation: operation,
                                                             remoteName: credentialRemote,
                                                             preferring: suppliedCredential)
            var credentialsByRemote: [String: NetworkCredential] = [:]
            if operation == .fetch {
                for remote in remoteNames {
                    if remote == credentialRemote, let credential {
                        credentialsByRemote[remote] = credential
                    } else if let stored = await authentication.credential(for: repository, operation: .fetch, remoteName: remote) {
                        credentialsByRemote[remote] = stored
                    }
                }
            }
            var repositoryChanged = false
            var partialFailedRemote: String?
            var partialFailureOutput = ""
            do { try await authentication.perform(with: credential) { try await GitCommandLog.$operationID.withValue(operationID) { try await GitCommandLog.$userInitiated.withValue(true) { try await GitCommandLog.$progress.withValue(progress) {
                let identity = try await repository.networkPreviewIdentity()
                if operation == .push && !acceptsMigratedPushIdentity && expected != nil && (expected != identity || expectedRepository != repository.url) { throw GitError(networkText("previewExpired")) }
                if operation == .push || operation == .pushPreview {
                    let forcePreview = try await repository.preparePush(credential: credential, verifyRemote: operation == .pushPreview || acceptsMigratedPushIdentity)
                    if let forcePreview {
                        await saveCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: repository, operation: operation)
                        // Diverted into force-push confirmation: not a user cancellation.
                        store.finishUserOperation(name, repository: repository, divertedNote: L10n.text("Needs force-push confirmation", table: "OperationLog"))
                        store.isBusy = false; task = nil
                        if store.repository === repository {
                            forcePushPrompt = ForcePushPrompt(repository: repository, preview: forcePreview,
                                                              credential: credential, credentialSaveTarget: credentialSaveTarget)
                        }
                        return
                    }
                }
                if operation == .pushPreview {
                    let after = try await repository.networkPreviewIdentity()
                    previewReady = after == identity
                    previewIdentity = previewReady ? identity : nil; previewRepository = repository.url
                    output = networkText(previewReady ? "completed" : "previewExpired")
                    await saveCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: repository, operation: operation)
                    if previewReady { store.completeNetworkOperation(name, repository: repository) }
                    else { store.finishUserOperation(name, repository: repository, failure: GitError(networkText("previewExpired"))) }
                    return
                }
                let result = try await repository.runNetwork(operation, credential: credential,
                                                             credentialsByRemote: credentialsByRemote,
                                                             progress: { _ in })
                repositoryChanged = true
                partialFailedRemote = result.failedRemotes.first
                partialFailureOutput = result.output
                let detail = result.output.components(separatedBy: .newlines)
                    .map(RepositoryStore.progressDetail).joined(separator: "\n")
                output = detail + "\n" + networkText("completed")
                if let outcome = result.fetchOutcome, store.repository === repository {
                    output = FetchResultNotice(outcome: outcome).message + "\n\n" + detail
                    fetchResult = FetchResultPrompt(repository: repository, outcome: outcome)
                }
                if let outcome = result.pullOutcome, outcome.needsNotice, store.repository === repository {
                    pullResultNotice = PullResultNotice(outcome: outcome)
                }
                await saveCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: repository, operation: operation)
                store.completeNetworkOperation(name, repository: repository)
            } } } } } catch is CancellationError {
                output = networkText("cancelled")
                store.finishUserOperation(name, repository: repository, failure: CancellationError())
            }
            catch {
                output = OperationFailure.message(error, repository: repository.url, recordInLog: false)
                if (operation == .push || operation == .pushPreview), ForcePushRejection.isNonFastForward(error),
                   let preview = try? await GitCommandLog.$progress.withValue(progress, operation: { try await repository.prepareForcePush(credential: credential) }), store.repository === repository {
                    await saveCredentialAfterSuccess(credential, target: credentialSaveTarget, repository: repository, operation: operation)
                    forcePushPrompt = ForcePushPrompt(repository: repository, preview: preview,
                                                      credential: credential, credentialSaveTarget: credentialSaveTarget)
                } else {
                    let failedRemote = (error as? NetworkRemoteFailure)?.remote
                    let prompted = await authentication.presentIfNeeded(error: error, repository: repository, operation: operation,
                        remoteName: failedRemote,
                        isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                        guard store.repository === repository else { return }
                        runVerified(operation, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget,
                                    acceptsMigratedPushIdentity: retry.acceptsMigratedPushIdentity,
                                    credentialRemote: failedRemote)
                    }
                    if operation == .pull, !prompted, store.repository === repository {
                        pullResultNotice = PullResultNotice(error: error)
                    }
                }
                store.finishUserOperation(name, repository: repository, failure: error)
            }
            store.isBusy = false; task = nil
            if operation != .pushPreview { await store.refresh() }
            if repositoryChanged { store.notifyRepositoryChange(repository) }
            await loadRepositoryContext()
            if let partialFailedRemote, store.repository === repository {
                _ = await authentication.presentIfNeeded(error: GitError(partialFailureOutput), repository: repository,
                    operation: .fetch, remoteName: partialFailedRemote,
                    isCurrent: { store.canPresentAuthentication(for: repository) }) { retry in
                    guard store.repository === repository else { return }
                    runVerified(.fetch, credential: retry.credential,
                                credentialSaveTarget: retry.credentialSaveTarget,
                                credentialRemote: partialFailedRemote)
                }
            }
        }
    }
}
