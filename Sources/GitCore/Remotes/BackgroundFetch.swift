import Foundation

extension RemoteService {
    /// Poll advertised heads first; fetch changed heads without touching the checked-out branch or worktree.
    public func backgroundFetch(credentialsByRemote: [String: NetworkCredential] = [:]) async throws {
        let remotes = try await GitProcess.run(at: url, arguments: ["remote"], timeout: 30, noninteractive: true).text.split(separator: "\n").map(String.init)
        var failure: Error?
        for remote in remotes {
            try Task.checkCancellation()
            do {
                let credential = credentialsByRemote[remote]
                let endpoint = try await effectiveRemoteURL(remote, timeout: 30)
                try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
                    try RemoteEndpoint.authenticated(endpoint)
                }) { authentication in
                    // Background refresh is automatic: never execute commands
                    // named by the repository's own config (credential
                    // helpers, askpass, proxy/vcs helpers, hooks, ext/fd
                    // transports). A stored credential lease is re-added
                    // after the helper chain is cleared.
                    // An empty remote.<name>.vcs is not "no helper": Git
                    // tries to run a helper literally named "" (git-remote-),
                    // breaking every background fetch. There is no config
                    // value that unsets a helper, so a remote that configures
                    // one is left to manual fetch instead of executing it
                    // automatically.
                    let vcs = try await GitProcess.run(at: url, arguments: [
                        "config", "--get", "remote." + remote + ".vcs"
                    ], allowedCodes: [0, 1], timeout: 10)
                    guard vcs.code != 0 else {
                        throw GitError("Background refresh does not run the remote helper configured for '\(remote)'. Fetch manually to use it.")
                    }
                    let prefix = GitSecurityPolicy.untrustedRepositoryArguments
                        + (authentication.endpoint == nil ? [] : authentication.arguments)
                    let environment = try GitSecurityPolicy.clearingRemoteProxyEnvironment(
                        remote: remote, base: authentication.environment)
                    let sshCommand = credential == nil
                        ? try GitSecurityPolicy.backgroundSSHCommand(endpoint: endpoint) : nil
                    let specs = try await GitProcess.run(at: url, arguments: [
                        "config", "--get-all", "remote." + remote + ".fetch"
                    ], allowedCodes: [0, 1], timeout: 10).text.split(separator: "\n").map(String.init)
                    let trackingPrefix = "refs/remotes/" + remote + "/"
                    let negative = specs.filter { $0.hasPrefix("^") }.map { String($0.dropFirst()) }
                    let positive = specs.filter { !$0.hasPrefix("^") }.map {
                        $0.drop(while: { $0 == "+" }).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    }
                    // Automatic fetches may update only this remote's tracking
                    // namespace. Freeze the validated refspecs for execution too.
                    guard !positive.isEmpty, positive.allSatisfy({
                        $0.count == 2 && $0[0].hasPrefix("refs/heads/")
                            && $0[1].hasPrefix(trackingPrefix)
                            && !$0[1].split(separator: "/").contains("..")
                    }) else {
                        throw GitError("Background refresh requires fetch mappings into " + trackingPrefix + ". Fetch manually to use this mapping.")
                    }
                    func mapped(_ value: String, from pattern: String, to destination: String) -> String? {
                        guard let star = pattern.firstIndex(of: "*") else {
                            return value == pattern ? destination : nil
                        }
                        let prefix = pattern[..<star], suffix = pattern[pattern.index(after: star)...]
                        guard value.count >= prefix.count + suffix.count,
                              value.hasPrefix(prefix), value.hasSuffix(suffix) else { return nil }
                        let middle = value.dropFirst(prefix.count).dropLast(suffix.count)
                        return destination.replacingOccurrences(of: "*", with: String(middle))
                    }
                    func excluded(_ ref: String) -> Bool {
                        negative.contains { mapped(ref, from: $0, to: "") != nil }
                    }
                    let advertised = try await GitProcess.run(at: url, arguments: prefix + ["ls-remote", "--heads", "--", remote],
                        timeout: 10, environmentOverrides: environment, noninteractive: credential == nil, sshCommand: sshCommand).text
                    let tracking = try await GitProcess.run(at: url, arguments: ["for-each-ref", "--format=%(objectname) %(refname) %(symref)", trackingPrefix], timeout: 10).text
                    let local = Dictionary(tracking.split(separator: "\n").compactMap { line -> (String, String)? in
                        let fields = line.split(separator: " ")
                        guard fields.count == 2 else { return nil }
                        return (String(fields[1]), String(fields[0]))
                    }, uniquingKeysWith: { first, _ in first })
                    var expected: [String: String] = [:]
                    for line in advertised.split(separator: "\n") {
                        let fields = line.split(whereSeparator: { $0.isWhitespace })
                        guard fields.count == 2 else { continue }
                        let source = String(fields[1])
                        guard !excluded(source) else { continue }
                        for spec in positive {
                            if let target = mapped(source, from: spec[0], to: spec[1]) {
                                expected[target] = String(fields[0])
                            }
                        }
                    }
                    let stale = local.keys.contains { target in
                        expected[target] == nil && positive.contains { spec in
                            guard let source = mapped(target, from: spec[1], to: spec[0]) else { return false }
                            return !excluded(source)
                        }
                    }
                    let pruneEnabled = GitRuntimePreferences.shared.fetchPrune
                    let changed = expected.contains { local[$0.key] != $0.value } || (pruneEnabled && stale)
                    guard changed else { return }
                    let current = try? await effectiveRemoteURL(remote, timeout: 30)
                    try Task.checkCancellation()
                    guard current == endpoint else {
                        throw GitError("The remote changed during background refresh. Fetch again to check the updated remote.")
                    }
                    let prune = pruneEnabled ? "--prune" : "--no-prune"
                    let fetchArguments = prefix + [
                        "fetch", "--quiet", prune, "--no-prune-tags", "--no-tags", "--no-recurse-submodules",
                        "--no-write-fetch-head", "--no-auto-maintenance", "--refmap=", "--", remote
                    ] + specs
                    _ = try await GitProcess.run(at: url, arguments: fetchArguments,
                        timeout: 30, environmentOverrides: environment,
                        noninteractive: credential == nil, sshCommand: sshCommand,
                        outputLimitPolicy: .truncateTail)
                }
            }
            catch { if Task.isCancelled { throw CancellationError() }; failure = error }
        }
        if let failure { throw failure }
    }
}
