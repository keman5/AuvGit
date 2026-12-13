import SwiftUI
import AppKit
import GitCore

enum RemoteAuthenticationMethod: String, CaseIterable {
    case accessToken, accountPassword, sshPrivateKey
}

struct RemoteAuthenticationMethodPicker: NSViewRepresentable {
    @Binding var selection: RemoteAuthenticationMethod
    var isEnabled: Bool
    @Environment(\.nativeFocusScope) private var scope

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: [networkText("accessTokenOrAppPassword"),
            networkText("accountPassword"), networkText("sshPrivateKey")], trackingMode: .selectOne,
            target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.segmentDistribution = .fillEqually
        NativeFocusAppearance.rememberOriginalRing(for: control)
        return control
    }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegment = RemoteAuthenticationMethod.allCases.firstIndex(of: selection) ?? 0
        control.isEnabled = isEnabled
        scope?.register(control)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 576, height: 28)
    }
    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<RemoteAuthenticationMethod>
        init(selection: Binding<RemoteAuthenticationMethod>) { self.selection = selection }
        @objc func changed(_ control: NSSegmentedControl) {
            guard RemoteAuthenticationMethod.allCases.indices.contains(control.selectedSegment) else { return }
            selection.wrappedValue = RemoteAuthenticationMethod.allCases[control.selectedSegment]
        }
    }
}

struct RemoteAuthenticationSubmission {
    let credential: NetworkCredential
    let sshPort: Int?
}

struct RemoteAuthenticationRetryContext {
    let credential: NetworkCredential?
    let credentialSaveTarget: RemoteAuthenticationTarget?
    let remoteChanged: Bool

    var acceptsMigratedPushIdentity: Bool { remoteChanged }
    var requiresFreshForcePushPreparation: Bool { remoteChanged }
}

struct RemoteAuthenticationDraft {
    let endpoint: RemoteEndpoint
    var method: RemoteAuthenticationMethod
    var httpsUsername: String
    var token = ""
    var password = ""
    var sshUsername: String
    var sshPort: String
    var privateKey: URL?
    var passphrase = ""

    init(endpoint: RemoteEndpoint, preferredUsername: String?, privateKey: URL? = nil,
         preferredSSHUsername: String? = nil) {
        self.endpoint = endpoint
        method = endpoint.transport == .https ? .accessToken : .sshPrivateKey
        httpsUsername = endpoint.transport == .https ? (preferredUsername ?? endpoint.username ?? "") : ""
        sshUsername = endpoint.transport == .ssh ? (preferredUsername ?? endpoint.username ?? "git") : (preferredSSHUsername ?? "git")
        sshPort = String(endpoint.transport == .ssh ? endpoint.port : 22)
        self.privateKey = privateKey
    }

    var validationMessageKey: String? {
        guard method == .accessToken else { return nil }
        return NetworkAuthenticationPolicy.tokenValidationMessageKey(token, endpoint: endpoint)
    }

    var submission: RemoteAuthenticationSubmission? {
        guard validationMessageKey == nil else { return nil }
        let name = (method == .sshPrivateKey ? sshUsername : httpsUsername).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("\n"), !name.contains("\r"), !name.contains("\0") else { return nil }
        switch method {
        case .accessToken, .accountPassword:
            guard endpoint.transport == .https else { return nil }
            let value = method == .accessToken ? token : password
            guard !value.isEmpty, !value.contains("\n"), !value.contains("\r"), !value.contains("\0") else { return nil }
            return RemoteAuthenticationSubmission(credential: .https(username: name, password: value), sshPort: nil)
        case .sshPrivateKey:
            guard let port = Int(sshPort), (1...65535).contains(port) else { return nil }
            guard let privateKey, FileManager.default.fileExists(atPath: privateKey.path) else { return nil }
            guard !passphrase.contains("\n"), !passphrase.contains("\r"), !passphrase.contains("\0") else { return nil }
            return RemoteAuthenticationSubmission(credential: .ssh(username: name, privateKey: privateKey, passphrase: passphrase.isEmpty ? nil : passphrase), sshPort: port)
        }
    }
}

@MainActor
struct RemoteAuthenticationRequest: Identifiable {
    let id = UUID()
    let repository: GitRepository
    let operation: NetworkOperation
    let remoteName: String?
    let target: RemoteAuthenticationTarget
    var endpoint: RemoteEndpoint { target.endpoint }
    let preferredUsername: String?
    let preferredSSHUsername: String?
    let privateKey: URL?
    var hostKeyLines: [String] = []
    var hostKeyFingerprints: [String] = []
    let retry: @MainActor (RemoteAuthenticationRetryContext) -> Void
}
