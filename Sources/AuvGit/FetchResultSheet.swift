import SwiftUI
import GitCore
import AuvGitLocalization

struct FetchResultPrompt: Identifiable {
    let id = UUID()
    let repository: GitRepository
    let outcome: FetchOperationOutcome
}

struct FetchResultNotice {
    let outcome: FetchOperationOutcome

    var message: String {
        var parts = [L10n.text("fetchBranchCounts", table: "Network", arguments: [
            outcome.addedBranches.count, outcome.updatedBranches.count, outcome.prunedBranches.count
        ])]
        if outcome.addedBranches.isEmpty, outcome.updatedBranches.isEmpty, outcome.prunedBranches.isEmpty {
            parts.append(networkText("fetchNoChanges"))
        }
        for (key, names) in [("fetchAdded", outcome.addedBranches), ("fetchUpdated", outcome.updatedBranches), ("fetchPruned", outcome.prunedBranches)] where !names.isEmpty {
            parts.append(networkText(key) + ": " + names.joined(separator: ", "))
        }
        if let missing = outcome.missingUpstream {
            parts.append(L10n.text("fetchMissingUpstream", table: "Network", arguments: [missing.localBranch, missing.trackingBranch]))
        }
        if let failure = outcome.upstreamCheckFailure {
            parts.append(networkText("fetchUpstreamCheckFailed") + "\n" +
                OperationFailure.display(failure))
        }
        return parts.joined(separator: "\n\n")
    }
}

struct FetchResultSheet: View {
    @ObservedObject var store: RepositoryStore
    let prompt: FetchResultPrompt
    let close: () -> Void
    @State private var trackingBranch = ""
    @State private var error = ""
    @StateObject private var authentication = RemoteAuthenticationCoordinator()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(networkText("fetchResultTitle")).font(.headline)
            ScrollView {
                Text(FetchResultNotice(outcome: prompt.outcome).message)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 260)
            if let missing = prompt.outcome.missingUpstream {
                if missing.availableBranches.isEmpty {
                    Text(networkText("fetchNoTrackingCandidates")).foregroundStyle(.orange)
                } else {
                    Picker(sidebarRefinementText("Remote Branch"), selection: $trackingBranch) {
                        Text(networkText("fetchChooseTracking")).tag("")
                        ForEach(missing.availableBranches, id: \.self) { Text($0).tag($0) }
                    }.auvGitCompactPicker()
                    Text(networkText("fetchTrackingOnly")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            HStack {
                DialogButton(networkText("close"), role: .cancel, action: close).disabled(store.isBusy)
                if let missing = prompt.outcome.missingUpstream, !missing.availableBranches.isEmpty {
                    DialogButton(sidebarRefinementText("Set Tracking Branch…"), prominent: true) {
                        repair(missing: missing, selected: trackingBranch)
                    }.disabled(trackingBranch.isEmpty || store.isBusy)
                }
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(24).frame(width: 520)
        .interactiveDismissDisabled(store.isBusy)
        .onChange(of: store.repositoryURL) { _, _ in authentication.cancel(); close() }
        .onDisappear { authentication.cancel() }
        .auvGitSheet(item: $authentication.request) { request in
            RemoteAuthenticationSheet(request: request, error: authentication.submissionError, isSubmitting: authentication.isSubmitting, submit: { submission in
                Task { await authentication.submit(submission, requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            }, cancel: { authentication.cancel() }, trustHostKey: {
                Task { await authentication.trustHostKey(requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            })
        }
    }

    private func repair(missing: MissingRemoteUpstream, selected: String,
                        credential supplied: NetworkCredential? = nil,
                        credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repository === prompt.repository, !store.isBusy else { return }
        Task { @MainActor in
            let credential = await authentication.credential(for: prompt.repository, operation: .fetch,
                                                             remoteName: missing.remote, preferring: supplied)
            guard store.repository === prompt.repository, !store.isBusy else { return }
            store.operation(sidebarRefinementText("Set Tracking Branch…"), onFailure: { failure in
                error = OperationFailure.message(failure, repository: prompt.repository.url)
                Task { @MainActor in
                    _ = await authentication.presentIfNeeded(error: failure, repository: prompt.repository,
                        operation: .fetch, remoteName: missing.remote,
                        isCurrent: { store.canPresentAuthentication(for: prompt.repository) }) { retry in
                        guard store.repository === prompt.repository else { return }
                        repair(missing: missing, selected: selected, credential: retry.credential,
                               credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
            }) { repository in
                try await authentication.perform(with: credential) {
                    try await repository.repairUpstream(missing, trackingBranch: selected, credential: credential)
                }
                if let credentialSaveTarget, let credential {
                    try? await authentication.save(credential, for: repository, operation: .fetch,
                                                   remoteName: missing.remote, expected: credentialSaveTarget)
                }
                close()
            }
        }
    }
}
