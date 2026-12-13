import SwiftUI
import GitCore
import AuvGitLocalization

func networkText(_ key: String) -> String { L10n.text(key, table: "Network") }

struct NetworkOperationsView: View {
    @SheetDismiss var dismiss
    @ObservedObject var store: RepositoryStore
    var submit: ((NetworkOperation) -> Void)? = nil
    var submitFirstPush: ((FirstBranchPushPrompt, String, String) -> Void)? = nil
    var submitForcePush: ((ForcePushPrompt) -> Void)? = nil
    @StateObject var authentication = RemoteAuthenticationCoordinator()
    @State var operation = NetworkOperation.fetch
    @State var events: [NetworkProgress] = []
    @State var output = ""
    @State var task: Task<Void, Never>?
    @State var previewReady = false
    @State var previewIdentity: String?
    @State var previewRepository: URL?
    @State var credentials: CredentialConfiguration?
    @State var keychainConfirm = false
    @State var pullPrompt: PullOperationPrompt?
    @State var pullResultNotice: PullResultNotice?
    @State var fetchResult: FetchResultPrompt?
    @State var forcePushPrompt: ForcePushPrompt?
    @State var firstPushPrompt: FirstBranchPushPrompt?
    @State var preflightPrompt: NetworkPreflightPrompt?
    @State var remoteNames: [String] = []
    @State var upstream = ""
    @State var divergence: BranchDivergence?
    @State var outgoing: [CommitSummary] = []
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
    func loadCredentials() async {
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
    func loadRepositoryContext() async {
        guard let repository = store.repository else { return }
        do {
            let names = try await repository.remoteNames()
            let tracked = try? await repository.upstreamRef()
            guard store.repositoryURL == repository.url else { return }
            remoteNames = names
            upstream = tracked ?? ""
            divergence = nil; outgoing = []
            if !upstream.isEmpty {
                let currentDivergence = try await repository.upstreamDivergence()
                let commits = try await repository.unpushedCommits(limit: 8)
                guard store.repositoryURL == repository.url else { return }
                divergence = currentDivergence
                outgoing = commits
            }
        } catch {
            guard store.repository === repository else { return }
            output = OperationFailure.message(error, repository: store.repositoryURL)
        }
    }
    func progressHandler(for repository: GitRepository, operationID: UUID) -> @Sendable (NetworkProgress) -> Void {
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
}
