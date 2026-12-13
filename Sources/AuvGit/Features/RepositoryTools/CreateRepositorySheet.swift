import SwiftUI
import GitCore
import AuvGitLocalization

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
