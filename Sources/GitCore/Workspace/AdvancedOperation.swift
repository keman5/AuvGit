import Foundation

extension WorkspaceService {
    func advancedOperation(_ operation: RepositoryWorkflow, first: String, second: String,
                           credential: NetworkCredential? = nil) async throws -> String {
        func name(_ value: String) throws { guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("\0"), !value.contains("\n") else { throw GitError("Invalid name") } }
        var args: [String]
        switch operation {
        case .rebasePlan:
            return try await context.history.generatedRebasePlan(onto: first).todo
        case .interactiveRebase: return try await context.history.interactiveRebase(onto: first, plan: second)
        case .stashRename: return try await context.stash.renameStash(reference: first, message: second)
        case .compare: return try await context.history.compareReferences(first, second)
        case .reflog: return try await context.history.reflogText()
        case .blame: return try await context.history.blameText(path: first, revision: second.isEmpty ? "HEAD" : second)
        case .remoteList: args = ["remote", "-v"]
        case .remoteAdd: try name(first); try name(second); try GitSecurityPolicy.validateCloneSource(second); args = ["remote", "add", first, second]
        case .remoteRemove: try name(first); args = ["remote", "remove", first]
        case .upstream: try name(first); args = ["branch", "--set-upstream-to=" + first]
        case .trackingBranch: try name(first); try name(second); args = ["switch", "--track", "-c", first, second]
        case .tags: args = ["tag", "-n99"]
        case .tagDelete: try name(first); args = ["tag", "-d", "--", first]
        case .annotatedTag: try name(first); args = ["tag", "-a", first, "-m", second]
        case .aheadBehind: return try await context.refs.upstreamDivergenceOutput()
        case .pushPreview:
            return try await NetworkAuthentication.withCredential(credential, at: url, endpoint: {
                try await context.remote.remoteAuthenticationTarget(for: .pushPreview).endpoint
            }) { authentication in
                try await workflowRead(["push", "--dry-run", "--porcelain", "--recurse-submodules=no"],
                                       authentication: authentication)
            }
        case .forcePush: throw GitError("Force push requires a guarded preview. Preview the push again.")
        case .merge: args = ["merge", "--no-edit", try await workflowRevision(first)]
        case .resetSoft, .resetMixed, .resetHard: return try await context.history.reset(to: first, mode: operation == .resetSoft ? .soft : operation == .resetMixed ? .mixed : .hard)
        case .mergeContinue: args = ["-c", "core.editor=true", "merge", "--continue"]
        case .mergeAbort: args = ["merge", "--abort"]
        case .rebaseContinue:
            let editor = try await context.history.rebaseToolsDirectory().appendingPathComponent("message-editor")
            let result = try await workflowRead(["-c", "core.editor=" + (FileManager.default.fileExists(atPath: editor.path) ? workflowShellPath(editor.path) : "true"), "rebase", "--continue"])
            await context.history.cleanupRebaseToolsIfFinished(); return result
        case .rebaseAbort:
            let result = try await workflowRead(["rebase", "--abort"]); await context.history.cleanupRebaseToolsIfFinished(); return result
        case .cherryContinue: args = ["-c", "core.editor=true", "cherry-pick", "--continue"]
        case .cherryAbort: args = ["cherry-pick", "--abort"]
        case .revertContinue: args = ["-c", "core.editor=true", "revert", "--continue"]
        case .revertAbort: args = ["revert", "--abort"]
        case .partialStash: let paths = first.split(separator: "\n").map(String.init); guard !paths.isEmpty else { throw GitError("Select at least one path") }; for path in paths { try workflowPath(path) }; args = ["stash", "push", "--include-untracked", "-m", second, "--"] + paths
        case .submodules: args = ["submodule", "status", "--recursive"]
        case .submoduleUpdate:
            // .gitmodules is repository-controlled, so file transport stays
            // blocked unless the user explicitly allowed it in their own
            // global/system configuration. The repository's local config
            // must not opt itself in, so only the user scopes are read and
            // that explicit opt-in is forwarded to the clone child.
            args = (await GitSecurityPolicy.userAllowsFileTransport(at: url)
                    ? ["-c", "protocol.file.allow=always"] : [])
                + ["submodule", "update", "--init", "--recursive"]
        case .submoduleAdd:
            try name(first); try GitSecurityPolicy.validateCloneSource(first); try workflowPath(second)
            // The user typed this source, so a local path / file URL is a
            // deliberate choice; Git otherwise rejects file transport for
            // submodule clones even when the parent config allows it.
            guard GitProcess.isLocalEndpoint(first) else {
                args = ["submodule", "add", "--", first, second]
                break
            }
            // submodule add has no --upload-pack option, and -c overrides
            // are stripped before the upload-pack grandchild that discovers
            // a bare source. A temporary GIT_CONFIG_GLOBAL (the user's real
            // global config included, then safe.bareRepository relaxed)
            // survives that sanitization for this operation only.
            let globalConfig = try GitProcess.localEndpointGlobalConfig()
            defer { try? FileManager.default.removeItem(at: globalConfig) }
            return try await GitProcess.run(at: url, arguments: [
                "-c", "protocol.file.allow=always", "-c", "safe.bareRepository=all",
                "submodule", "add", "--", first, second
            ], environmentOverrides: ["GIT_CONFIG_GLOBAL": globalConfig.path]).text
        case .lfsStatus: args = ["lfs", "status"]
        case .lfsInstall: args = ["lfs", "install", "--local"]
        case .lfsTrack: try name(first); args = ["lfs", "track", "--", first]
        case .flowStart: try name(first); _ = try await workflowRead(["check-ref-format", "refs/heads/feature/" + first]); args = ["switch", "-c", "feature/" + first, try await workflowRevision(second.isEmpty ? "develop" : second)]
        case .commitTemplate: try name(first); args = ["config", "--local", "commit.template", first]
        case .signingKey: args = ["config", "--local", "user.signingkey", first]
        case .signingEnable: guard ["true", "false"].contains(first) else { throw GitError("Use true or false") }; args = ["config", "--local", "commit.gpgsign", first]
        }
        return try await workflowRead(args)
    }
}

public enum RepositoryWorkflow: String, CaseIterable, Identifiable, Sendable {
    case rebasePlan, interactiveRebase, stashRename, compare, reflog, blame, remoteList, remoteAdd, remoteRemove, upstream, trackingBranch, tags, tagDelete, annotatedTag, aheadBehind, pushPreview, forcePush, merge, resetSoft, resetMixed, resetHard, mergeContinue, mergeAbort, rebaseContinue, rebaseAbort, cherryContinue, cherryAbort, revertContinue, revertAbort, partialStash, submodules, submoduleUpdate, submoduleAdd, lfsStatus, lfsInstall, lfsTrack, flowStart, commitTemplate, signingKey, signingEnable
    public var id: String { rawValue }
    public var writes: Bool { ![Self.rebasePlan, .compare, .reflog, .blame, .remoteList, .tags, .aheadBehind, .pushPreview, .submodules, .lfsStatus].contains(self) }
}

