import Foundation

extension RemoteService {
    public func credentialConfiguration() async throws -> CredentialConfiguration {
        let result = try await GitProcess.run(at: url, arguments: ["config", "--get-all", "credential.helper"], allowedCodes: [0, 1])
        let helpers = result.text.split(separator: "\n").map { helper -> String in
            let value = helper.trimmingCharacters(in: .whitespaces)
            // Custom helpers may embed secrets. Only expose known names, never shell/helper arguments.
            if ["osxkeychain", "cache", "store", "manager", "manager-core"].contains(value) { return value }
            return "Custom helper"
        }
        let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        return CredentialConfiguration(helpers: helpers, sshAgentAvailable: socket.map { FileManager.default.fileExists(atPath: $0) } ?? false)
    }
    public func configureKeychainHelper() async throws {
        _ = try await GitProcess.run(at: url, arguments: ["config", "--local", "--replace-all", "credential.helper", "osxkeychain"])
    }
}
