import SwiftUI
import Foundation
import Security
import GitCore
import AuvGitLocalization

func aiCommitText(_ key: String) -> String { L10n.text(key, table: "AICommit") }

enum AICommitScopeChoice {
    static let key = SettingsKeys.aiCommitRememberedScope.name
    static func remembered(defaults: UserDefaults = .standard) -> AICommitScope? {
        SettingsStore(defaults: defaults).optionalValue(for: SettingsKeys.aiCommitRememberedScope)
            .flatMap(AICommitScope.init(rawValue:))
    }
    static func save(_ scope: AICommitScope, remember: Bool, defaults: UserDefaults = .standard) {
        let settings = SettingsStore(defaults: defaults)
        if remember { settings.set(scope.rawValue, for: SettingsKeys.aiCommitRememberedScope) }
        else { settings.remove(SettingsKeys.aiCommitRememberedScope) }
    }
}

struct AICommitScopeSheet: View {
    let generate: (AICommitScope) -> Void
    @SheetDismiss private var dismiss
    @State private var scope = AICommitScopeChoice.remembered() ?? .staged
    @State private var remember = true
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(aiCommitText("Generate commit message")).font(.headline)
            Text(aiCommitText("Choose which changes AI should describe."))
            VStack(alignment: .leading, spacing: 8) {
                KeyViewProxy(label: aiCommitText("Staged files only"), checked: scope == .staged, radio: true) { scope = .staged }
                KeyViewProxy(label: aiCommitText("All workspace changes"), checked: scope == .workspace, radio: true) { scope = .workspace }
            }.accessibilityLabel(aiCommitText("Generation scope"))
            Text(aiCommitText("Workspace scope includes staged, unstaged, and untracked changes. Unchanged and ignored files are excluded. No files are staged or committed."))
                .font(.caption).foregroundStyle(.secondary)
            KeyViewProxy(label: aiCommitText("Remember my choice"), checked: remember) { remember.toggle() }
            HStack {
                DialogButton(aiCommitText("Cancel"), role: .cancel) { dismiss() }
                DialogButton(aiCommitText("Generate"), prominent: true) {
                    AICommitScopeChoice.save(scope, remember: remember)
                    generate(scope)
                }
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(24).frame(width: 380)
    }
}

struct AICommitConfiguration {
    var provider = SettingsStore.shared.value(for: SettingsKeys.aiCommitProvider)
    var endpoint = SettingsStore.shared.value(for: SettingsKeys.aiCommitEndpoint)
    var model = SettingsStore.shared.value(for: SettingsKeys.aiCommitModel)
    var executable = SettingsStore.shared.optionalValue(for: SettingsKeys.aiCommitExecutable) ?? Self.defaultExecutable
    var maximumPatchKB = AICommitInputPolicy.loadLimit()
    var message = AICommitMessagePreferences()
    private static var defaultExecutable: String {
        let paths = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/pnpm/bin/codex").path, "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }.map { resolvedExecutable($0) } ?? "/opt/homebrew/bin/codex"
    }
    static func resolvedExecutable(_ path: String) -> String {
        let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var javascript = executable
        if let shim = try? String(contentsOf: executable, encoding: .utf8),
           let target = shim.components(separatedBy: "\n").first(where: { $0.hasPrefix("# cmd-shim-target=") }) {
            javascript = URL(fileURLWithPath: String(target.dropFirst("# cmd-shim-target=".count))).resolvingSymlinksInPath()
        }
        guard javascript.lastPathComponent == "codex.js" else { return path }
        let package = javascript.deletingLastPathComponent().deletingLastPathComponent()
        #if arch(arm64)
        let platform = "darwin-arm64", triple = "aarch64-apple-darwin"
        #else
        let platform = "darwin-x64", triple = "x86_64-apple-darwin"
        #endif
        let candidates = [package.appendingPathComponent("vendor/" + triple + "/bin/codex"), package.deletingLastPathComponent().appendingPathComponent("codex-" + platform + "/vendor/" + triple + "/bin/codex")]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }?.resolvingSymlinksInPath().path ?? path
    }
    static var isConfigured: Bool { ["codex", "api"].contains(Self().provider) }
    func save() {
        AICommitInputPolicy.saveLimit(maximumPatchKB)
        message.save()
        SettingsStore.shared.set(provider, for: SettingsKeys.aiCommitProvider)
        SettingsStore.shared.set(endpoint, for: SettingsKeys.aiCommitEndpoint)
        SettingsStore.shared.set(model, for: SettingsKeys.aiCommitModel)
        SettingsStore.shared.set(executable, for: SettingsKeys.aiCommitExecutable)
    }
}

enum AICommitSecret {
    /// Outcome of one Keychain lookup. Only `.notFound` means no key is
    /// stored; authorization failures (for example after a reinstall
    /// changed the app's code signature and the stored ACL no longer
    /// matches) must not be reported as a missing key.
    enum ReadResult: Equatable {
        case key(String)
        case notFound
        case accessDenied(OSStatus)
        case failed(OSStatus)
    }

    private static var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "AuvGit.AICommit", kSecAttrAccount as String: "api-key"] }

    /// Pure OSStatus mapping, unit-tested without touching the Keychain.
    static func readResult(status: OSStatus, data: Data?) -> ReadResult {
        switch status {
        case errSecSuccess:
            guard let data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
                return .failed(status)
            }
            return .key(key)
        case errSecItemNotFound:
            return .notFound
        case errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled, errSecNotAvailable:
            return .accessDenied(status)
        default:
            return .failed(status)
        }
    }

    /// Localization key describing a non-success Keychain status, or nil
    /// for success / not-found (handled by the caller).
    static func failureKey(for status: OSStatus, reading: Bool = true) -> String? {
        switch readResult(status: status, data: nil) {
        case .accessDenied:
            return "Keychain access was denied. Allow access in the system prompt, or re-save the API key in AI settings."
        case .failed:
            return reading ? "Could not read the API key from Keychain. Re-save the key in AI settings." : "Could not save API key"
        case .key, .notFound:
            return nil
        }
    }

    private static func lookup(service: String) -> ReadResult {
        var value = query
        value[kSecAttrService as String] = service
        value[kSecReturnData as String] = true
        value[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(value as CFDictionary, &result)
        return readResult(status: status, data: result as? Data)
    }

    /// Returns the stored key, or "" only when no key is stored.
    /// Authorization and other Keychain failures throw a specific
    /// message instead of masquerading as a missing key.
    static func read() throws -> String {
        var denied: OSStatus?
        for service in ["AuvGit.AICommit", "RayGit.AICommit"] {
            switch lookup(service: service) {
            case .key(let key):
                return key
            case .notFound:
                continue
            case .accessDenied(let status):
                denied = denied ?? status
            case .failed(let status):
                throw AICommitFailure(failureKey(for: status) ?? "Could not read the API key from Keychain. Re-save the key in AI settings.")
            }
        }
        if let denied {
            throw AICommitFailure(failureKey(for: denied) ?? "Keychain access was denied. Allow access in the system prompt, or re-save the API key in AI settings.")
        }
        return ""
    }

    static func save(_ key: String) throws {
        let data = Data(key.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var value = query; value[kSecValueData as String] = data
            status = SecItemAdd(value as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw AICommitFailure(failureKey(for: status, reading: false) ?? "Could not save API key")
        }
    }
}
struct AICommitFailure: LocalizedError {
    let key: String
    init(_ key: String) { self.key = key }
    var errorDescription: String? { aiCommitText(key) }
}
