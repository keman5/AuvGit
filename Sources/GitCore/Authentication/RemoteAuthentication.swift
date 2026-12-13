import Foundation
import CryptoKit

/// App-owned known-hosts trust, separate from the user's ~/.ssh/known_hosts.
/// Keys are only added after the user confirms the scanned fingerprint.
public enum SSHHostKeyTrust {
    public static var knownHostsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".auvgit-known-hosts")
    }
    /// Extra ssh options, empty until the user has trusted a host key.
    static var sshOptions: String {
        guard FileManager.default.fileExists(atPath: knownHostsURL.path) else { return "" }
        let userHosts = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/known_hosts").path
        return " -o " + shellQuote("UserKnownHostsFile=" + userHosts + " " + knownHostsURL.path)
            + " -o StrictHostKeyChecking=yes"
    }
    public static func fingerprint(forKeyscanLine line: String) -> String? {
        let fields = line.split(separator: " ").map(String.init)
        guard fields.count >= 3, let key = Data(base64Encoded: fields[2]) else { return nil }
        let digest = SHA256.hash(data: key)
        var encoded = Data(digest).base64EncodedString()
        while encoded.hasSuffix("=") { encoded.removeLast() }
        return fields[1] + " SHA256:" + encoded
    }
    public static func scan(host: String, port: Int) async throws -> [String] {
        guard !host.isEmpty, !host.hasPrefix("-"),
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              host.rangeOfCharacter(from: .controlCharacters) == nil,
              (1...65535).contains(port) else { throw GitError("Invalid SSH host.") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
        process.arguments = ["-T", "8", "-p", String(port), host]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline {
            if Task.isCancelled { process.terminate(); throw CancellationError() }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n").map(String.init)
            .filter { !$0.hasPrefix("#") && fingerprint(forKeyscanLine: $0) != nil }
        guard !lines.isEmpty else { throw GitError("Could not read the SSH host key.") }
        return lines
    }
    public static func trust(lines: [String]) throws {
        let valid = lines.filter { fingerprint(forKeyscanLine: $0) != nil }
        guard !valid.isEmpty else { throw GitError("Invalid SSH host key.") }
        let url = knownHostsURL
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var known = Set(existing.split(separator: "\n").map(String.init))
        var merged = existing
        for line in valid where known.insert(line).inserted {
            if !merged.isEmpty, !merged.hasSuffix("\n") { merged += "\n" }
            merged += line + "\n"
        }
        try Data(merged.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

public struct RemoteCredentialIdentity: Equatable, Hashable, Sendable {
    public let transport: RemoteEndpoint.Transport
    public let host: String
    public let port: Int
    public let username: String

    public var storageKey: String {
        transport.rawValue + "|" + host + "|" + String(port) + "|" + username
    }
}

public struct RemoteEndpoint: Equatable, Hashable, Sendable {
    public enum Transport: String, Equatable, Hashable, Sendable { case https, ssh }

    public let transport: Transport
    public let host: String
    public let port: Int
    public let username: String?
    public let remoteURL: String

    public func identity(username: String) -> RemoteCredentialIdentity {
        RemoteCredentialIdentity(transport: transport, host: host, port: port, username: username)
    }

    public func convertingToSSH(username: String, port: Int) -> RemoteEndpoint? {
        guard transport == .https, Self.validField(username), (1...65535).contains(port),
              var components = URLComponents(string: remoteURL),
              components.scheme?.lowercased() == "https", components.host != nil,
              components.password == nil, components.query == nil, components.fragment == nil,
              !components.percentEncodedPath.isEmpty else { return nil }
        components.scheme = "ssh"
        components.host = host
        components.user = username
        components.port = port == 22 ? nil : port
        guard let value = components.string else { return nil }
        return Self.parse(value)
    }

    public static func parse(_ value: String) -> RemoteEndpoint? {
        guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else { return nil }
        if let components = URLComponents(string: value), let scheme = components.scheme?.lowercased() {
            let transport: Transport
            switch scheme {
            case "https": transport = .https
            case "ssh": transport = .ssh
            default: return nil
            }
            guard let host = components.host?.lowercased(), !host.isEmpty,
                  components.password == nil,
                  components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
            return RemoteEndpoint(transport: transport, host: host,
                                  port: components.port ?? (transport == .https ? 443 : 22),
                                  username: components.user, remoteURL: value)
        }
        guard let colon = value.firstIndex(of: ":"), colon != value.startIndex,
              !value[..<colon].contains("/"), !value[..<colon].contains("\\") else { return nil }
        let authority = String(value[..<colon])
        guard let at = authority.lastIndex(of: "@"), at != authority.startIndex,
              authority.index(after: at) != authority.endIndex else { return nil }
        let username = String(authority[..<at])
        let host = String(authority[authority.index(after: at)...]).lowercased()
        guard validField(username), validField(host) else { return nil }
        return RemoteEndpoint(transport: .ssh, host: host, port: 22, username: username, remoteURL: value)
    }

    static func authenticated(_ value: String) throws -> RemoteEndpoint {
        guard let endpoint = parse(value) else {
            throw GitError("The configured remote does not use HTTPS or SSH authentication.")
        }
        return endpoint
    }

    private static func validField(_ value: String) -> Bool {
        !value.isEmpty && !value.contains(where: { $0.isWhitespace || $0 == "\0" || $0 == "/" || $0 == "\\" })
    }
}

public struct RemoteAuthenticationTarget: Equatable, Sendable {
    public let remoteName: String
    public let endpoint: RemoteEndpoint
    public let usesPushURL: Bool

    public init(remoteName: String, endpoint: RemoteEndpoint, usesPushURL: Bool = false) {
        self.remoteName = remoteName; self.endpoint = endpoint; self.usesPushURL = usesPushURL
    }
}

public struct RemoteSSHMigrationPlan: Equatable, Sendable {
    public let operation: NetworkOperation
    public let source: RemoteAuthenticationTarget
    public let replacement: RemoteEndpoint
    public let explicitRemoteName: String?
}

public enum NetworkCredential: Sendable {
    case https(username: String, password: String)
    case ssh(username: String, privateKey: URL, passphrase: String?)
}

final class NetworkCredentialLease {
    let gitArguments: [String]
    let environment: [String: String]
    let privateValues: [String]
    let directoryURL: URL?
    let secretURL: URL?
    let askpassURL: URL?
    private let httpsLease: HTTPSCredentialLease?

    init(endpoint: RemoteEndpoint, credential: NetworkCredential, workingDirectory: URL) throws {
        switch credential {
        case let .https(username, password):
            try GitSecurityPolicy.requireCredentialScope(endpoint: endpoint, credential: credential)
            var components = URLComponents()
            components.scheme = "https"; components.host = endpoint.host
            if endpoint.port != 443 { components.port = endpoint.port }
            components.path = "/"
            guard let source = components.url else { throw GitError("HTTPS credentials require a valid remote.") }
            let lease = try HTTPSCredentialLease(source: source, credential: .init(username: username, password: password, saveToKeychain: false))
            httpsLease = lease; gitArguments = lease.gitArguments; environment = [:]
            privateValues = [password] + (username.count >= 4 ? [username] : []); directoryURL = lease.directoryURL
            secretURL = lease.credentialURL; askpassURL = nil
        case let .ssh(username, privateKey, passphrase):
            try GitSecurityPolicy.requireCredentialScope(endpoint: endpoint, credential: credential)
            guard Self.valid(username), privateKey.isFileURL, privateKey.path.hasPrefix("/"),
                  FileManager.default.fileExists(atPath: privateKey.path),
                  !privateKey.path.contains("\0"), !privateKey.path.contains("\n"), !privateKey.path.contains("\r") else {
                throw GitError("Choose a valid SSH private key and username.")
            }
            httpsLease = nil
            var command = "ssh -i " + Self.shellQuote(privateKey.path) + " -o IdentitiesOnly=yes"
            command += " -o BatchMode=" + ((passphrase?.isEmpty == false) ? "no" : "yes")
            command += " -p " + String(endpoint.port) + " -l " + Self.shellQuote(username)
            command += SSHHostKeyTrust.sshOptions
            gitArguments = []
            let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }
            if let passphrase, !Self.valid(passphrase) { throw GitError("SSH key passphrase must be a single-line value.") }
            let manager = FileManager.default
            let directory = manager.temporaryDirectory.appendingPathComponent("auvgit-ssh-" + UUID().uuidString, isDirectory: true)
            let secret = directory.appendingPathComponent("passphrase")
            let helper = directory.appendingPathComponent("askpass.sh")
            let launcher = directory.appendingPathComponent("ssh.sh")
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                var askpass = ""
                if let passphrase {
                    guard manager.createFile(atPath: secret.path, contents: Data(passphrase.utf8), attributes: [.posixPermissions: 0o600]),
                          manager.createFile(atPath: helper.path, contents: Data(("#!/bin/sh\nexec /bin/cat " + Self.shellQuote(secret.path) + "\n").utf8), attributes: [.posixPermissions: 0o700]) else {
                        throw GitError("Cannot create temporary SSH authentication files.")
                    }
                    askpass = "export SSH_ASKPASS=" + Self.shellQuote(helper.path) + " SSH_ASKPASS_REQUIRE=force DISPLAY=auvgit\n"
                }
                let cwd = workingDirectory.path
                let configured = GitRuntimePreferences.shared.environment(ProcessInfo.processInfo.environment)
                let fallback = configured["GIT_SSH_COMMAND"] ?? GitProcess.defaultSSHCommand
                // Recursive Git commands invoke SSH from the child Git directory.
                // Only the top-level command receives the explicitly selected identity.
                let script = """
                #!/bin/sh
                if [ . -ef \(Self.shellQuote(cwd)) ]; then
                  \(askpass)exec \(command) "$@"
                fi
                exec /bin/sh -c \(Self.shellQuote(fallback + " \"$@\"")) auvgit-ssh "$@"
                """
                guard manager.createFile(atPath: launcher.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else {
                    throw GitError("Cannot create temporary SSH authentication files.")
                }
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
            directoryURL = directory
            secretURL = passphrase == nil ? nil : secret
            askpassURL = passphrase == nil ? nil : helper
            environment = ["GIT_SSH_COMMAND": Self.shellQuote(launcher.path)]
            privateValues = (passphrase.map { [$0] } ?? []) + (username.count >= 4 ? [username] : [])
        }
    }

    func remove() {
        httpsLease?.remove()
        if let directoryURL { try? FileManager.default.removeItem(at: directoryURL) }
    }

    deinit { remove() }

    private static func valid(_ value: String) -> Bool {
        !value.isEmpty && !value.contains("\0") && !value.contains("\n") && !value.contains("\r")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

extension RemoteService {
    func remoteAuthenticationTarget(for operation: NetworkOperation, remoteName: String? = nil) async throws -> RemoteAuthenticationTarget {
        let branchOutput = try await GitProcess.run(at: url, arguments: ["symbolic-ref", "--quiet", "--short", "HEAD"], allowedCodes: [0, 1])
        let branch = branchOutput.code == 0 ? branchOutput.text.trimmingCharacters(in: .newlines) : nil
        let names = try await GitProcess.run(at: url, arguments: ["remote"]).text.split(separator: "\n").map(String.init)
        let push = operation == .push || operation == .pushPreview
        let preferred: [String?]
        if push, let branch {
            preferred = [
                try await remoteConfigurationValue("branch." + branch + ".pushRemote"),
                try await remoteConfigurationValue("remote.pushDefault"),
                try await remoteConfigurationValue("branch." + branch + ".remote")
            ]
        } else if let branch {
            preferred = [try await remoteConfigurationValue("branch." + branch + ".remote")]
        } else {
            preferred = []
        }
        if let remoteName, !names.contains(remoteName) { throw GitError("Unknown remote") }
        let remote = remoteName ?? preferred.compactMap { $0 }.first(where: { $0 != "." && names.contains($0) })
            ?? (names.contains("origin") ? "origin" : names.count == 1 ? names[0] : nil)
        guard let remote else { throw GitError("Cannot resolve a single configured remote for authentication.") }
        let effectiveURL = try await effectiveRemoteURL(remote, push: push)
        let endpoint = try RemoteEndpoint.authenticated(effectiveURL)
        let usesPushURL: Bool
        if push {
            let configured = try await GitProcess.run(at: url, arguments: ["config", "--get-all", "remote." + remote + ".pushurl"], allowedCodes: [0, 1])
            usesPushURL = configured.code == 0 && !configured.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } else { usesPushURL = false }
        return RemoteAuthenticationTarget(remoteName: remote, endpoint: endpoint, usesPushURL: usesPushURL)
    }

    func remoteSSHMigrationPlan(for operation: NetworkOperation, username: String, port: Int, remoteName: String? = nil) async throws -> RemoteSSHMigrationPlan {
        let source = try await remoteAuthenticationTarget(for: operation, remoteName: remoteName)
        guard let replacement = source.endpoint.convertingToSSH(username: username, port: port) else {
            throw GitError("The HTTPS remote cannot be converted to a valid SSH remote.")
        }
        return RemoteSSHMigrationPlan(operation: operation, source: source, replacement: replacement, explicitRemoteName: remoteName)
    }

    func migrateRemoteToSSH(_ plan: RemoteSSHMigrationPlan, credential: NetworkCredential) async throws {
        let directory = url
        try await migrateRemoteToSSH(plan, credential: credential) { endpoint, credential in
            _ = try await NetworkAuthentication.withCredential(credential, at: directory, endpoint: { endpoint }) { authentication in
                try await GitProcess.run(at: directory,
                                         arguments: authentication.arguments + ["ls-remote", "--heads", endpoint.remoteURL],
                                         environmentOverrides: authentication.environment)
            }
        }
    }

    func migrateRemoteToSSH(_ plan: RemoteSSHMigrationPlan, credential: NetworkCredential,
                            verify: @Sendable (RemoteEndpoint, NetworkCredential) async throws -> Void) async throws {
        guard case let .ssh(username, _, _) = credential,
              username == plan.replacement.username else { throw GitError("SSH migration requires the selected SSH credential.") }
        try await verify(plan.replacement, credential)
        let current = try await remoteAuthenticationTarget(for: plan.operation, remoteName: plan.explicitRemoteName)
        guard current == plan.source else { throw GitError("Remote configuration changed during SSH authentication; retry.") }
        var arguments = ["remote", "set-url"]
        if current.usesPushURL { arguments.append("--push") }
        arguments += [current.remoteName, plan.replacement.remoteURL]
        _ = try await GitProcess.run(at: url, arguments: arguments)
    }

    private func remoteConfigurationValue(_ key: String) async throws -> String? {
        let output = try await GitProcess.run(at: url, arguments: ["config", "--get", key], allowedCodes: [0, 1])
        return output.code == 0 ? output.text.trimmingCharacters(in: .newlines) : nil
    }
}

extension RemoteService {
    func effectiveRemoteURL(_ remote: String, push: Bool = false, timeout: TimeInterval? = nil) async throws -> String {
        let arguments = ["remote", "get-url"] + (push ? ["--push"] : []) + ["--", remote]
        let result = try await GitProcess.run(at: url, arguments: arguments, timeout: timeout)
        return result.text.trimmingCharacters(in: .newlines)
    }
}
