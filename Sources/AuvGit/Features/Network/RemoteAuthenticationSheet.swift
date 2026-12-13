import SwiftUI
import AppKit
import GitCore

struct RemoteAuthenticationSheet: View {
    let request: RemoteAuthenticationRequest
    let error: String?
    let isSubmitting: Bool
    let submit: (RemoteAuthenticationSubmission) -> Void
    let cancel: () -> Void
    var trustHostKey: (() -> Void)? = nil
    @State private var draft: RemoteAuthenticationDraft

    init(request: RemoteAuthenticationRequest, error: String?, isSubmitting: Bool,
         submit: @escaping (RemoteAuthenticationSubmission) -> Void, cancel: @escaping () -> Void,
         trustHostKey: (() -> Void)? = nil) {
        self.request = request; self.error = error; self.isSubmitting = isSubmitting
        self.submit = submit; self.cancel = cancel; self.trustHostKey = trustHostKey
        _draft = State(initialValue: RemoteAuthenticationDraft(endpoint: request.endpoint,
                                                                preferredUsername: request.preferredUsername,
                                                                privateKey: request.privateKey,
                                                                preferredSSHUsername: request.preferredSSHUsername))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: request.endpoint.transport == .https ? "person.badge.key.fill" : "key.fill")
                    .font(.system(size: 22)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(networkText("authenticationRequired")).font(.headline)
                    Text(request.endpoint.host + ":" + String(request.endpoint.port)).font(.caption).foregroundStyle(.secondary)
                    Text(request.repository.url.lastPathComponent).font(.caption)
                        .foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                }
            }
            Divider()
            RemoteAuthenticationMethodPicker(selection: $draft.method, isEnabled: !isSubmitting)
                .frame(height: 28).accessibilityLabel(networkText("authenticationMethod"))
            VStack(alignment: .leading, spacing: 8) {
                Text(networkText("username")).font(.caption).foregroundStyle(.secondary)
                StableTextField(networkText("username"), text: draft.method == .sshPrivateKey ? $draft.sshUsername : $draft.httpsUsername)
                    .textFieldStyle(.roundedBorder).disabled(isSubmitting)
            }
            if draft.method == .accessToken {
                VStack(alignment: .leading, spacing: 8) {
                    Text(networkText("accessTokenOrAppPassword")).font(.caption).foregroundStyle(.secondary)
                    SecureField(networkText("accessTokenOrAppPassword"), text: $draft.token).textFieldStyle(.roundedBorder).disabled(isSubmitting)
                }
            } else if draft.method == .accountPassword {
                VStack(alignment: .leading, spacing: 8) {
                    Text(networkText("accountPassword")).font(.caption).foregroundStyle(.secondary)
                    SecureField(networkText("accountPassword"), text: $draft.password).textFieldStyle(.roundedBorder).disabled(isSubmitting)
                    Text(networkText("twoFactorHint")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(networkText("sshPort")).font(.caption).foregroundStyle(.secondary)
                    StableTextField("22", text: $draft.sshPort).textFieldStyle(.roundedBorder).frame(width: 90).disabled(isSubmitting)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(networkText("privateKey")).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(draft.privateKey?.path ?? networkText("noPrivateKeySelected"))
                            .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                        Button(networkText("choosePrivateKey")) { choosePrivateKey() }.disabled(isSubmitting)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(networkText("keyPassphraseOptional")).font(.caption).foregroundStyle(.secondary)
                    SecureField(networkText("keyPassphraseOptional"), text: $draft.passphrase).textFieldStyle(.roundedBorder).disabled(isSubmitting)
                }
            }
            Text(networkText(draft.method == .sshPrivateKey
                             ? (request.endpoint.transport == .https ? "sshMigrationScope" : "sshCredentialScope")
                             : "httpsCredentialScope"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !request.hostKeyFingerprints.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(request.hostKeyFingerprints, id: \.self) { fingerprint in
                        Text(fingerprint).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            // Reserve feedback space so typing and validation never resize the footer.
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let key = draft.validationMessageKey {
                        Text(networkText(key)).font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let error, !error.isEmpty {
                        Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 60)
            Divider()
            HStack {
                ProgressView().controlSize(.small).frame(width: 16, height: 16).opacity(isSubmitting ? 1 : 0)
                    .accessibilityHidden(!isSubmitting)
                DialogButton(networkText("cancel"), role: .cancel, action: cancel).disabled(isSubmitting).fixedSize()
                if let trustHostKey, !request.hostKeyLines.isEmpty {
                    DialogButton(networkText("trustHostKeyAndRetry"), prominent: true) { trustHostKey() }
                        .disabled(isSubmitting).fixedSize()
                }
                DialogButton(networkText("retry"), prominent: request.hostKeyLines.isEmpty) {
                    guard let submission = draft.submission else { return }
                    submit(submission)
                }.disabled(draft.submission == nil || isSubmitting).fixedSize()
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity).frame(height: 32)
        }.padding(22).frame(width: 620).fixedSize(horizontal: false, vertical: true)
            .interactiveDismissDisabled()
            .onDisappear { draft.token = ""; draft.password = ""; draft.passphrase = "" }
    }

    private func choosePrivateKey() {
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.prompt = networkText("choosePrivateKey")
        if panel.runModal() == .OK { draft.privateKey = panel.url }
    }
}
