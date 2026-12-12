import SwiftUI
import GitCore
import AuvGitLocalization

func networkText(_ key: String) -> String { L10n.text(key, table: "Network") }

struct NetworkOperationsView: View {
    @SheetDismiss private var dismiss
    @ObservedObject var store: RepositoryStore
    var submit: ((NetworkOperation) -> Void)? = nil
    var submitFirstPush: ((FirstBranchPushPrompt, String, String) -> Void)? = nil
    var submitForcePush: ((ForcePushPrompt) -> Void)? = nil
    @StateObject private var authentication = RemoteAuthenticationCoordinator()
    @State private var operation = NetworkOperation.fetch
    @State private var events: [NetworkProgress] = []
    @State private var output = ""
    @State private var task: Task<Void, Never>?
    @State private var previewReady = false
    @State private var previewIdentity: String?
    @State private var previewRepository: URL?
    @State private var credentials: CredentialConfiguration?
    @State private var keychainConfirm = false
    @State private var pullPrompt: PullOperationPrompt?
    @State private var pullResultNotice: PullResultNotice?
    @State private var fetchResult: FetchResultPrompt?
    @State private var forcePushPrompt: ForcePushPrompt?
    @State private var firstPushPrompt: FirstBranchPushPrompt?
    @State private var preflightPrompt: NetworkPreflightPrompt?
    @State private var remoteNames: [String] = []
    @State private var upstream = ""
    @State private var divergence: BranchDivergence?
    @State private var outgoing: [OutgoingCommit] = []
    private struct OutgoingCommit: Identifiable {
        let hash: String
        let author: String
        let date: Date
        let subject: String
        var id: String { hash }
        var shortHash: String { String(hash.prefix(8)) }
    }
    var body: some View {
        VStack(spacing: 0) {
            DesignPageHeading(title: networkText("title"), subtitle: designText("Synchronize with your remote repository"), icon: "arrow.triangle.branch")
                .padding(.horizontal, 24).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Picker(networkText("operation"), selection: $operation) {
                        Text(networkText("fetch")).tag(NetworkOperation.fetch)
                        Text(networkText("pull")).tag(NetworkOperation.pull)
                        Text(networkText("push")).tag(NetworkOperation.pushPreview)
                    }.pickerStyle(.segmented).disabled(task != nil)
                    DesignCard {
                        VStack(alignment: .leading, spacing: 15) {
                            HStack(spacing: 12) {
                                Image(systemName: operation == .pushPreview ? "square.and.arrow.up" : "square.and.arrow.down").font(.system(size: 23))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(networkText(operation == .fetch ? "fetch" : operation == .pull ? "pull" : "push")).font(.system(size: 16, weight: .semibold))
                                    Text(designText(operation == .pushPreview ? "Preview the configured push before executing" : "Use your repository Git configuration")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Divider()
                            HStack {
                                Text(designText("Current branch")).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                                DesignActionChip(title: store.branch.isEmpty ? "HEAD" : store.branch)
                                if !upstream.isEmpty { Image(systemName: "arrow.right").foregroundStyle(.secondary); DesignActionChip(title: upstream) }
                                Spacer()
                            }
                            HStack {
                                Text(workflowText("Remote name")).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                                Text(remoteNames.isEmpty ? panelText("No configured remotes") : remoteNames.joined(separator: ", ")).textSelection(.enabled)
                                Spacer()
                            }
                            if let divergence {
                                HStack(spacing: 13) {
                                    Image(systemName: divergence.ahead > 0 ? "arrow.up.circle.fill" : "checkmark.circle.fill").font(.system(size: 30)).foregroundStyle(.green)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(designText("Branch comparison")).font(.system(size: 13, weight: .semibold))
                                        Text((store.branch.isEmpty ? "HEAD" : store.branch) + " → " + upstream).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    DesignActionChip(title: designText("Ahead") + " \(divergence.ahead)", color: .green)
                                    DesignActionChip(title: designText("Behind") + " \(divergence.behind)", color: .secondary)
                                }.padding(12).background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                                if operation == .pushPreview {
                                    HStack {
                                        Text(designText("Commits to push")).font(.system(size: 13, weight: .semibold))
                                        DesignActionChip(title: "\(divergence.ahead)")
                                        Spacer()
                                    }
                                    if outgoing.isEmpty {
                                        Text(designText("No outgoing commits")).font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        VStack(spacing: 0) {
                                            ForEach(outgoing.prefix(8)) { commit in
                                                HStack(spacing: 12) {
                                                    Image(systemName: "person.crop.circle.fill").foregroundStyle(Color.blue.opacity(0.55))
                                                    Text(commit.shortHash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
                                                    Text(commit.subject).font(.system(size: 12)).lineLimit(1)
                                                    Spacer()
                                                    Text(commit.author).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: 90)
                                                    Text(preferencesDate(commit.date, style: "relative")).font(.caption).foregroundStyle(.secondary).frame(width: 100, alignment: .trailing)
                                                }.padding(.vertical, 8)
                                                Divider()
                                            }
                                        }
                                    }
                                }
                            } else if upstream.isEmpty {
                                Text(designText("No upstream branch is configured")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    DesignCard(panelText("Results")) {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(spacing: 12) {
                                if task != nil { ProgressView().controlSize(.small) }
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(events.last.map { RepositoryStore.progressDetail($0.message) } ?? networkText("progressHint")).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                                    if let fraction = events.last?.fraction {
                                        HStack { ProgressView(value: fraction); Text("\(Int(fraction * 100))%").monospacedDigit() }
                                    }
                                }
                                Spacer(minLength: 0)
                                if task != nil { Button(networkText("cancel")) { task?.cancel() } }
                            }
                            Divider()
                            ScrollView {
                                VStack(alignment: .leading, spacing: 8) {
                                    if events.isEmpty && output.isEmpty { Text(panelText("Run an operation to view its result.")).foregroundStyle(.secondary) }
                                    ForEach(Array(events.enumerated()), id: \.offset) { _, event in Text(RepositoryStore.progressDetail(event.message)) }
                                    if !output.isEmpty { Text(output) }
                                }.font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(minHeight: 115, maxHeight: 220)
                        }
                    }
                    DesignCard {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "key").font(.system(size: 19)).padding(.top, 2)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(networkText("credentials")).font(.system(size: 13, weight: .semibold))
                                if let credentials {
                                    Text(networkText("helpers") + ": " + (credentials.helpers.isEmpty ? networkText("none") : credentials.helpers.joined(separator: ", "))).font(.system(size: 12))
                                    Text(networkText(credentials.sshAgentAvailable ? "sshAvailable" : "sshHint")).font(.caption).foregroundStyle(.secondary)
                                }
                                Text(networkText("credentialHint")).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button(networkText("configureKeychain")) { keychainConfirm = true }.disabled(task != nil || store.isBusy || store.repository == nil)
                        }
                    }
                }.padding(20)
            }
            Divider()
            HStack(spacing: 10) {
                if previewReady { Label(designText("Push preview is ready"), systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green) }
                if task != nil {
                    DialogButton(networkText("cancel"), role: .cancel) { task?.cancel() }
                } else {
                    DialogButton(networkText("close"), role: .cancel) { dismiss() }
                }
                if operation == .pushPreview && previewReady {
                    Button(networkText("preview")) { run(operation) }.disabled(task != nil || store.isBusy || store.repository == nil)
                    DialogButton(networkText("executePush"), prominent: true) { run(.push) }.disabled(task != nil || store.isBusy)
                } else {
                    DialogButton(networkText(operation == .pushPreview ? "preview" : "run"), prominent: true) { run(operation) }
                        .disabled(task != nil || store.isBusy || store.repository == nil)
                }
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 16)
        }.tint(.blue).background(Color(nsColor: .windowBackgroundColor)).frame(width: 800, height: 720)
        .interactiveDismissDisabled(task != nil)
        // Rehosting a sheet cancels SwiftUI .task; keep these finite reads alive.
        .onAppear { Task { await loadCredentials(); await loadRepositoryContext() } }
        .onChange(of: operation) { _, _ in previewReady = false; events = []; output = "" }
        .onChange(of: store.repositoryURL) { _, _ in authentication.cancel() }
        .onDisappear { task?.cancel(); authentication.cancel() }
        .auvGitSheet(item: $authentication.request) { request in
            RemoteAuthenticationSheet(request: request, error: authentication.submissionError, isSubmitting: authentication.isSubmitting, submit: { submission in
                Task { await authentication.submit(submission, requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            }, cancel: { authentication.cancel() }, trustHostKey: {
                Task { await authentication.trustHostKey(requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            })
        }
        .auvGitAlert(item: $preflightPrompt) { prompt in
            AuvGitAlert(title: networkText("knownStateTitle"), message: networkPreflightMessage(prompt.hint), buttons: [
                AuvGitAlertButton(networkText("cancel"), role: .cancel),
                AuvGitAlertButton(networkText("verifyRemote")) {
                    guard store.repository === prompt.repository else { return }
                    runVerified(prompt.operation)
                }
            ])
        }
        .auvGitSheet(item: $pullPrompt) { prompt in
            PullOperationConfirmation(hint: prompt.hint) { pullPrompt = nil } execute: { operation in
                pullPrompt = nil
                guard store.repository === prompt.repository else { return }
                runVerified(operation)
            }
        }
        .auvGitAlert(item: $pullResultNotice, focusesOnPresentation: false) { notice in
            AuvGitAlert(title: networkText("pullRecoveryTitle"), message: notice.message, buttons: [
                AuvGitAlertButton(networkText("close"), role: .cancel) { pullResultNotice = nil }
            ])
        }
        .auvGitSheet(item: $fetchResult, focusesOnPresentation: false) { prompt in
            FetchResultSheet(store: store, prompt: prompt) {
                fetchResult = nil
                Task { await loadRepositoryContext() }
            }
        }
        .auvGitSheet(item: $forcePushPrompt) { prompt in
            ForcePushConfirmation(preview: prompt.preview) { forcePushPrompt = nil } execute: {
                forcePushPrompt = nil
                guard store.repository === prompt.repository, !store.isBusy, task == nil else { return }
                runForcePush(prompt)
            }
        }
        .auvGitSheet(item: $firstPushPrompt, focusesOnPresentation: false) { prompt in
            FirstBranchPushSheet(store: store, prompt: prompt, close: {
                firstPushPrompt = nil
                Task { await loadRepositoryContext() }
            }, submit: submitFirstPush.map { submit in { remote, branch in firstPushPrompt = nil; submit(prompt, remote, branch) } })
        }
        .auvGitAlert(networkText("configureKeychain"), isPresented: $keychainConfirm) {
            AuvGitAlertButton(networkText("cancel"), role: .cancel) {}
            AuvGitAlertButton(networkText("run")) { configureKeychain() }
        } message: { Text(networkText("keychainConfirm")) }
    }
    private func loadCredentials() async {
        guard let repository = store.repository else { return }
        do {
            let loaded = try await repository.credentialConfiguration()
            guard store.repository === repository else { return }
            credentials = loaded
        } catch {
            guard store.repository === repository else { return }
            output = OperationFailure.message(error, repository: store.repositoryURL)
        }
    }
    private func loadRepositoryContext() async {
        guard let repository = store.repository else { return }
        do {
            let names = try await repository.workflowRead(["remote"])
            let tracked = try? await repository.workflowRead(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"])
            guard store.repositoryURL == repository.url else { return }
            remoteNames = names.split(separator: "\n").map(String.init)
            upstream = tracked?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            divergence = nil; outgoing = []
            if !upstream.isEmpty {
                let currentDivergence = try await repository.upstreamDivergence()
                let commitText = try await repository.workflowRead(["log", "-8", "--format=%H%x00%an%x00%at%x00%s", "@{upstream}..HEAD", "--"])
                let commits: [OutgoingCommit] = commitText.split(separator: "\n").compactMap { line in
                    let fields = line.split(separator: "\0", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
                    guard fields.count == 4, let timestamp = Double(fields[2]) else { return nil }
                    return OutgoingCommit(hash: fields[0], author: fields[1], date: Date(timeIntervalSince1970: timestamp), subject: fields[3])
                }
                guard store.repositoryURL == repository.url else { return }
                divergence = currentDivergence
                outgoing = commits
            }
        } catch {
            guard store.repository === repository else { return }
            output = OperationFailure.message(error, repository: store.repositoryURL)
        }
    }
    private func progressHandler(for repository: GitRepository, operationID: UUID) -> @Sendable (NetworkProgress) -> Void {
        let footerProgress = store.progressHandler(for: repository, operationID: operationID)
        return { event in
            footerProgress(event)
            Task { @MainActor in
                guard store.repository === repository, store.currentUserOperationID == operationID, store.isBusy else { return }
                events.append(event)
                if events.count > 300 { events.removeFirst(events.count - 300) }
            }
        }
    }
    private func run(_ operation: NetworkOperation) {
        guard let repository = store.repository, !store.isBusy, task == nil else { return }
        if operation != .pushPreview, let submit { submit(operation); return }
        if operation == .fetch { runVerified(operation); return }
        if operation == .push || operation == .pushPreview {
            Task { @MainActor in
                do {
                    let request = try await repository.firstPushRequest()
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
    private func runPreflight(_ operation: NetworkOperation, repository: GitRepository) {
        store.checkNetworkPreflight(operation) { hint in
            if operation == .pull { pullPrompt = PullOperationPrompt(repository: repository, hint: hint) }
            else if case let .pushBehind(preview) = hint { forcePushPrompt = ForcePushPrompt(repository: repository, preview: preview) }
            else if let hint { preflightPrompt = NetworkPreflightPrompt(operation: operation, repository: repository, hint: hint) }
            else { runVerified(operation) }
        }
    }
    private func runVerified(_ operation: NetworkOperation, credential suppliedCredential: NetworkCredential? = nil,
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
    private func runForcePush(_ prompt: ForcePushPrompt, credential suppliedCredential: NetworkCredential? = nil, credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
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
                let result = try await authentication.perform(with: credential) { try await GitCommandLog.$operationID.withValue(operationID) { try await GitCommandLog.$userInitiated.withValue(true) { try await GitCommandLog.$progress.withValue(progress) { try await prompt.repository.forcePush(prompt.preview, credential: credential, progress: { _ in })
                } } } }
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
    private func saveCredentialAfterSuccess(_ credential: NetworkCredential?, target: RemoteAuthenticationTarget?, repository: GitRepository, operation: NetworkOperation) async {
        guard let target, let credential else { return }
        do { try await authentication.save(credential, for: repository, operation: operation, expected: target) }
        catch { output += "\n" + OperationFailure.message(error, repository: repository.url) }
    }
    private func configureKeychain() {
        guard let repository = store.repository, !store.isBusy else { return }
        store.operation(networkText("configureKeychain")) { active in try await active.configureKeychainHelper() }
        dismiss()
    }
}
