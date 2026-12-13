import Foundation

enum NetworkAuthentication {
    struct CommandOptions {
        let arguments: [String]
        let environment: [String: String]
        let endpoint: RemoteEndpoint?

        static var configured: Self {
            Self(arguments: NetworkAuthentication.arguments, environment: [:], endpoint: nil)
        }
    }

    // Inheriting the caller's isolation lets `endpoint`/`run` capture the
    // calling service actor's state without sending non-Sendable closures
    // across an isolation boundary (Swift 6 region isolation).
    static func withCredential<T>(_ credential: NetworkCredential?, at directory: URL, endpoint: () async throws -> RemoteEndpoint,
                                  run: (CommandOptions) async throws -> T,
                                  isolation: isolated (any Actor)? = #isolation) async throws -> T {
        guard let credential else {
            return try await run(.configured)
        }
        let resolved = try await endpoint()
        let lease = try NetworkCredentialLease(endpoint: resolved, credential: credential, workingDirectory: directory)
        defer { lease.remove() }
        let options = CommandOptions(arguments: lease.gitArguments, environment: lease.environment, endpoint: resolved)
        return try await GitCommandLog.$privateCredentials.withValue(GitCommandLog.privateCredentials + lease.privateValues) {
            try await run(options)
        }
    }

    // Command-local configuration leaves repository and global credential settings untouched.
    // Existing helpers are tried first; gh supplies an already signed-in GitHub account.
    static func arguments(ghPath: String?) -> [String] {
        guard let ghPath else { return [] }
        let quoted = "'" + ghPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return ["-c", "credential.https://github.com.helper=!\(quoted) auth git-credential"]
    }
    static var arguments: [String] {
        let path = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        return arguments(ghPath: path)
    }
}
