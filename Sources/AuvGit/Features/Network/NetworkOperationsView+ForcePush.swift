import SwiftUI
import GitCore
import AuvGitLocalization

extension NetworkOperationsView {
    func runForcePush(_ prompt: ForcePushPrompt, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === prompt.repository, !store.isBusy, task == nil else { return }
        if let submitForcePush { submitForcePush(prompt); return }
        let name = forcePushText("action")
        store.beginUserOperation(name)
        let operationID = store.currentUserOperationID
        let progress: @Sendable (NetworkProgress) -> Void = progressHandler(for: prompt.repository, operationID: operationID)
        store.isBusy = true; store.error = nil; events = []
        task = Task { @MainActor in
            await store.cancelBackgroundRepositorySync()
            let credential = await authentication.credential(for: prompt.repository, operation: .push,
                                                             preferring: suppliedCredential ?? prompt.credential)
            let saveTarget = suppliedCredential == nil ? prompt.credentialSaveTarget : credentialSaveTarget
            var repositoryChanged = false
            do {
                try await ForcePushLeaseGuard.precondition(repository: prompt.repository, preview: prompt.preview)
                let result = try await authentication.perform(with: credential) { try await GitCommandLog.$operationID.withValue(operationID) { try await GitCommandLog.$userInitiated.withValue(true) { try await GitCommandLog.$progress.withValue(progress) { try await prompt.repository.forcePush(prompt.preview, credential: credential, progress: { _ in })
                } } } }
                try await ForcePushLeaseGuard.verify(repository: prompt.repository, preview: prompt.preview)
                repositoryChanged = true
                output += "\n" + result.output + "\n" + networkText("completed")
                await saveCredentialAfterSuccess(credential, target: saveTarget, repository: prompt.repository, operation: .push)
                store.completeNetworkOperation(forcePushText("action"), repository: prompt.repository)
            } catch is CancellationError {
                output += "\n" + networkText("cancelled")
                store.finishUserOperation(name, repository: prompt.repository, failure: CancellationError())
            }
            catch {
                output += "\n" + OperationFailure.message(error, repository: prompt.repository.url, recordInLog: false)
                _ = await authentication.presentIfNeeded(error: error, repository: prompt.repository, operation: .push,
                    isCurrent: { store.canPresentAuthentication(for: prompt.repository) }) { retry in
                    guard store.repository === prompt.repository else { return }
                    if retry.requiresFreshForcePushPreparation {
                        runVerified(.push, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget,
                                    acceptsMigratedPushIdentity: retry.acceptsMigratedPushIdentity)
                    } else {
                        runForcePush(prompt, credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
                store.finishUserOperation(name, repository: prompt.repository, failure: error)
            }
            store.isBusy = false; task = nil
            await store.refresh()
            if repositoryChanged { store.notifyRepositoryChange(prompt.repository) }
            await loadRepositoryContext()
        }
    }
    func saveCredentialAfterSuccess(_ credential: NetworkCredential?, target: RemoteAuthenticationTarget?, repository: GitRepository, operation: NetworkOperation) async {
        guard let target, let credential else { return }
        do { try await authentication.save(credential, for: repository, operation: operation, expected: target) }
        catch { output += "\n" + OperationFailure.message(error, repository: repository.url) }
    }
    func configureKeychain() {
        guard store.repository != nil, !store.isBusy else { return }
        store.operation(networkText("configureKeychain")) { active in try await active.configureKeychainHelper() }
        dismiss()
    }
}
