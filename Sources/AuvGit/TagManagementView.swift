import SwiftUI
import GitCore
import AppKit

struct TagManagementView: View {
    @ObservedObject var store: RepositoryStore
    @SheetDismiss private var dismiss
    @State private var tags: [ManagedTag] = []
    @State private var selection: String?
    @State private var rangeSelection = ListSelectionState<String>()
    private var singleSelection: String? {
        rangeSelection.selected(primary: selection, orderedIDs: filteredTags.map(\.id)).count == 1 ? selection : nil
    }
    @State private var name = ""
    @State private var revision = "HEAD"
    @State private var annotation = ""
    @State private var tagKind = "lightweight"
    @State private var showCreate = false
    @State private var query = ""
    @State private var typeFilter = "all"
    @State private var tagTypes: [String: String] = [:]
    @State private var remotes: [String] = []
    @State private var remote = "origin"
    @State private var output = ""
    @State private var pending: TagRequest?
    @State private var reloadID = UUID()
    @State private var loading = true
    @StateObject private var authentication = RemoteAuthenticationCoordinator()
    @State private var task: Task<Void, Never>?
    struct TagRequest: Identifiable {
        let id = UUID()
        let repo: GitRepository
        let name: String
        let remote: String
        let delete: Bool
        let local: Bool
        let objectHash: String?
        let synchronization: TagSynchronizationPreview?
    }
    private var filteredTags: [ManagedTag] {
        tags.filter { tag in
            let matchesType = typeFilter == "all" || tagTypes[tag.name] == typeFilter
            return matchesType && (query.isEmpty || [tag.name, tag.commitHash ?? "", tag.message].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                DesignPageHeading(title: workflowText("Tag Management"), subtitle: designText("View and manage repository Git tags"))
                Button { showCreate = true } label: { Label(workflowText("Create tag"), systemImage: "plus") }.buttonStyle(.borderedProminent)
                    .accessibilityLabel(workflowText("Create tag"))
                Button { fetch() } label: { Label(workflowText("Fetch tags"), systemImage: "arrow.down.to.line") }.disabled(remotes.isEmpty)
            }.padding(.horizontal, 24).padding(.vertical, 14)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    DesignActionChip(title: designText("Local tags") + "  \(tags.count)")
                    Picker(designText("Tag type"), selection: $typeFilter) {
                        Text(designText("All types")).tag("all")
                        Text(designText("Lightweight")).tag("commit")
                        Text(designText("Annotated")).tag("tag")
                    }.frame(width: 170)
                    Spacer()
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        StableTextField(designText("Search tags, annotations or commits"), text: $query, rounded: false)
                        if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary) }
                    }.padding(8).frame(width: 300).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor).opacity(0.6)))
                }
                Group {
                    if loading || tags.isEmpty || filteredTags.isEmpty {
                        VStack(spacing: 12) {
                            if loading { ProgressView().controlSize(.small) } else { Image(systemName: "tag").font(.system(size: 27)).foregroundStyle(.tertiary) }
                            Text(loading ? panelText("Loading tags…") : tags.isEmpty ? panelText("No local tags") : designText("No matching tags")).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Table(filteredTags, selection: ListSelectionState.binding($rangeSelection, primary: $selection, orderedIDs: filteredTags.map(\.id))) {
                            TableColumn(workflowText("Tag name")) { tag in
                                Label(tag.name, systemImage: "tag").font(.system(size: 13, weight: .medium))
                            }.width(min: 140, ideal: 180)
                            TableColumn(designText("Tag type")) { tag in
                                if let type = tagTypes[tag.name] {
                                    DesignActionChip(title: designText(type == "tag" ? "Annotated" : type == "commit" ? "Lightweight" : "Other"), color: type == "tag" ? .blue : .secondary)
                                }
                            }.width(110)
                            TableColumn(workflowText("Commit hash")) { tag in
                                HStack(spacing: 8) {
                                    Text(tag.commitHash.map { String($0.prefix(10)) } ?? "—").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                                    if let hash = tag.commitHash {
                                        Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(hash, forType: .string) } label: { Image(systemName: "doc.on.doc") }
                                            .buttonStyle(.plain).foregroundStyle(.secondary).help(designText("Copy commit hash"))
                                    }
                                }
                            }.width(min: 150, ideal: 180)
                            TableColumn(workflowText("Annotation"), value: \.message)
                        }
                    }
                }.frame(minHeight: 230, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor).opacity(0.6)))
                DesignCard {
                    HStack(spacing: 12) {
                        if remotes.isEmpty {
                            Text(panelText("No configured remotes")).foregroundStyle(.secondary)
                        } else {
                            Picker(workflowText("Remote name"), selection: $remote) { ForEach(remotes, id: \.self) { Text($0).tag($0) } }.frame(width: 200)
                        }
                        Spacer()
                        Button { preview(delete: false) } label: { Label(workflowText("Preview tag push"), systemImage: "square.and.arrow.up") }.disabled(singleSelection == nil || remotes.isEmpty)
                        Button(workflowText("Delete local tag"), role: .destructive) {
                            if let repo = store.repository, let selected = singleSelection, let tag = tags.first(where: { $0.name == selected }) { output = tag.objectHash; pending = TagRequest(repo: repo, name: selected, remote: "", delete: true, local: true, objectHash: tag.objectHash, synchronization: nil) }
                        }.disabled(singleSelection == nil)
                        Button(workflowText("Preview remote deletion"), role: .destructive) { preview(delete: true) }.disabled(singleSelection == nil || remotes.isEmpty)
                    }
                    Text(selection ?? panelText("Select a tag to synchronize or delete.")).font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                }
                if !output.isEmpty {
                    ScrollView { Text(output).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 72)
                }
            }.padding(22)
            Divider()
            HStack {
                if store.isBusy { ProgressView().controlSize(.small) }
                if task != nil {
                    DialogButton(networkText("cancel"), role: .cancel) { task?.cancel() }
                }
                DialogButton(workflowText("Close"), prominent: true, role: .cancel) { dismiss() }
                    .disabled(store.isBusy)
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 14)
        }.tint(.blue).background(Color(nsColor: .windowBackgroundColor)).disabled(store.isBusy && task == nil).interactiveDismissDisabled(store.isBusy).frame(width: 1020, height: 700)
        // Rehosting a sheet cancels SwiftUI .task; keep these finite reads alive.
        .onAppear { Task { await reload() } }
        .onChange(of: store.repositoryURL) { _, _ in authentication.cancel() }
        .onDisappear { authentication.cancel() }
        .auvGitSheet(item: $authentication.request) { request in
            RemoteAuthenticationSheet(request: request, error: authentication.submissionError, isSubmitting: authentication.isSubmitting, submit: { submission in
                Task { await authentication.submit(submission, requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            }, cancel: { authentication.cancel() }, trustHostKey: {
                Task { await authentication.trustHostKey(requestID: request.id, isCurrent: { store.canPresentAuthentication(for: request.repository) }) }
            })
        }
        .auvGitSheet(isPresented: $showCreate) { createSheet }
        .auvGitAlert(item: $pending) { request in
            AuvGitAlert(title: workflowText("Confirm repository change"), message: request.name + "\n" + request.remote + "\n" + output, buttons: [
                AuvGitAlertButton(workflowText("Cancel"), role: .cancel),
                AuvGitAlertButton(workflowText("Continue"), role: .destructive) { publish(request) }
            ])
        }
    }
    private var createSheet: some View {
        VStack(alignment: .leading, spacing: 22) {
            DesignPageHeading(title: workflowText("Create tag"), subtitle: designText("Point a new tag at a repository revision"), icon: "tag")
            VStack(alignment: .leading, spacing: 8) {
                Text(workflowText("Tag name")).font(.callout)
                StableTextField(workflowText("Tag name"), text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(workflowText("Target revision")).font(.callout)
                StableTextField(workflowText("Target revision"), text: $revision).textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(designText("Tag type")).font(.callout)
                KeyViewProxy(label: designText("Lightweight"), checked: tagKind == "lightweight", radio: true) { tagKind = "lightweight" }
                KeyViewProxy(label: designText("Annotated"), checked: tagKind == "annotated", radio: true) { tagKind = "annotated" }
                KeyViewProxy(label: workflowText("Signed tag"), checked: tagKind == "signed", radio: true) { tagKind = "signed" }
            }
            if tagKind != "lightweight" {
                Text(workflowText("Annotation")).font(.system(size: 13, weight: .medium))
                TextEditor(text: $annotation).font(.system(size: 13)).frame(height: 100)
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor)))
            }
            if !output.isEmpty { Text(output).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(4) }
            Divider()
            HStack {
                if store.isBusy { ProgressView().controlSize(.small) }
                DialogButton(workflowText("Cancel"), role: .cancel) { showCreate = false }
                DialogButton(workflowText("Create tag"), prominent: true) { create() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || revision.isEmpty || (tagKind != "lightweight" && annotation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(22).frame(width: 360).disabled(store.isBusy).interactiveDismissDisabled(store.isBusy)
    }
    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(workflowText(label)).font(.callout)
            StableTextField(workflowText(label), text: text).textFieldStyle(.roundedBorder)
        }
    }
    private func reload() async {
        loading = true
        defer { loading = false }
        guard let repo = store.repository else { return }; let token = UUID(); reloadID = token
        do { let newTags = try await repo.managedTags(); let newRemotes = try await repo.workflowRead(["remote"]).split(separator: "\n").map(String.init); let types = try await repo.workflowRead(["for-each-ref", "--format=%(refname:short)%00%(objecttype)", "refs/tags"]); guard reloadID == token, store.repositoryURL == repo.url else { return }; tags = newTags; tagTypes = Dictionary(uniqueKeysWithValues: types.split(separator: "\n").compactMap { line in let fields = line.split(separator: "\0").map(String.init); return fields.count == 2 ? (fields[0], fields[1]) : nil }); remotes = newRemotes; if let selection, !tags.contains(where: { $0.name == selection }) { self.selection = nil }; if !remotes.contains(remote) { remote = remotes.first ?? "" } } catch { output = OperationFailure.message(error, repository: store.repositoryURL) }
    }
    private func create() {
        guard store.repository != nil, !store.isBusy else { return }
        let tag = name, ref = revision, message = tagKind == "lightweight" ? "" : annotation, sign = tagKind == "signed"
        showCreate = false
        store.operation("Create tag") { active in
            try await active.createManagedTag(name: tag, revision: ref, message: message, signed: sign)
        }
        dismiss()
    }
    private func fetch(credential supplied: NetworkCredential? = nil,
                       credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard let repo = store.repository, !store.isBusy, task == nil else { return }
        let target = remote
        store.isBusy = true
        task = Task { @MainActor in
            await store.cancelBackgroundRepositorySync()
            let credential = await authentication.credential(for: repo, operation: .fetch,
                                                             remoteName: target, preferring: supplied)
            do {
                _ = try await authentication.perform(with: credential) {
                    try await repo.fetchTags(remote: target, credential: credential)
                }
                if let credentialSaveTarget, let credential {
                    try? await authentication.save(credential, for: repo, operation: .fetch,
                                                   remoteName: target, expected: credentialSaveTarget)
                }
                store.isBusy = false; task = nil
                await reload()
                store.notifyRepositoryChange(repo)
            } catch is CancellationError {
                output = networkText("cancelled")
                store.isBusy = false; task = nil
            } catch {
                output = OperationFailure.message(error, repository: store.repositoryURL)
                store.isBusy = false; task = nil
                _ = await authentication.presentIfNeeded(error: error, repository: repo, operation: .fetch,
                    remoteName: target, isCurrent: { store.canPresentAuthentication(for: repo) }) { retry in
                    guard store.repository === repo else { return }
                    fetch(credential: retry.credential, credentialSaveTarget: retry.credentialSaveTarget)
                }
            }
        }
    }
    private func preview(delete: Bool, credential supplied: NetworkCredential? = nil,
                         credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard let repo = store.repository, let selected = singleSelection, !store.isBusy, task == nil else { return }
        let target = remote
        store.isBusy = true
        task = Task { @MainActor in
            await store.cancelBackgroundRepositorySync()
            let credential = await authentication.credential(for: repo, operation: .push,
                                                             remoteName: target, preferring: supplied)
            do {
                let preview = try await authentication.perform(with: credential) {
                    try await repo.prepareTagSynchronization(name: selected, remote: target, delete: delete,
                                                             credential: credential)
                }
                if let credentialSaveTarget, let credential {
                    try? await authentication.save(credential, for: repo, operation: .push,
                                                   remoteName: target, expected: credentialSaveTarget)
                }
                guard store.repositoryURL == repo.url else { store.isBusy = false; task = nil; return }
                output = preview.output
                pending = TagRequest(repo: repo, name: selected, remote: target, delete: delete, local: false, objectHash: nil, synchronization: preview)
                store.isBusy = false; task = nil
            } catch is CancellationError {
                output = networkText("cancelled")
                store.isBusy = false; task = nil
            } catch {
                output = OperationFailure.message(error, repository: store.repositoryURL)
                store.isBusy = false; task = nil
                _ = await authentication.presentIfNeeded(error: error, repository: repo, operation: .push,
                    remoteName: target, isCurrent: { store.canPresentAuthentication(for: repo) }) { retry in
                    guard store.repository === repo else { return }
                    preview(delete: delete, credential: retry.credential,
                            credentialSaveTarget: retry.credentialSaveTarget)
                }
            }
        }
    }
    private func publish(_ request: TagRequest, credential supplied: NetworkCredential? = nil,
                         credentialSaveTarget: RemoteAuthenticationTarget? = nil) {
        guard store.repositoryURL == request.repo.url, !store.isBusy, task == nil else { return }
        pending = nil
        let repo = request.repo
        store.isBusy = true
        task = Task { @MainActor in
            await store.cancelBackgroundRepositorySync()
            let credential = request.synchronization == nil ? nil
                : await authentication.credential(for: repo, operation: .push,
                                                  remoteName: request.remote, preferring: supplied)
            do {
                if let hash = request.objectHash {
                    try await repo.deleteManagedTag(name: request.name, expectedObjectHash: hash)
                } else if let preview = request.synchronization {
                    _ = try await authentication.perform(with: credential) {
                        try await repo.synchronizeTag(preview, credential: credential)
                    }
                    if let credentialSaveTarget, let credential {
                        try? await authentication.save(credential, for: repo, operation: .push,
                                                       remoteName: request.remote, expected: credentialSaveTarget)
                    }
                }
                store.isBusy = false; task = nil
                await reload()
                store.notifyRepositoryChange(repo)
                dismiss()
            } catch is CancellationError {
                output = networkText("cancelled")
                store.isBusy = false; task = nil
            } catch {
                output = OperationFailure.message(error, repository: store.repositoryURL)
                store.isBusy = false; task = nil
                if request.synchronization != nil {
                    _ = await authentication.presentIfNeeded(error: error, repository: repo, operation: .push,
                        remoteName: request.remote, isCurrent: { store.canPresentAuthentication(for: repo) }) { retry in
                        guard store.repository === repo else { return }
                        publish(request, credential: retry.credential,
                                credentialSaveTarget: retry.credentialSaveTarget)
                    }
                }
            }
        }
    }
}
