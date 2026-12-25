import Foundation

public enum AICommitInputError: Error { case exceedsLimit }
public enum AICommitScope: String, CaseIterable, Sendable { case staged, workspace }
public enum AICommitInputSource: String, Equatable, Sendable {
    case staged
    case unstaged
    case untracked
    case workspace
}

public struct AICommitResolvedInput: Equatable, Sendable {
    public let source: AICommitInputSource
    public let content: String
    public var isEmpty: Bool { content.isEmpty }
    public var includesUntracked: Bool { source == .untracked || source == .workspace }
    public init(source: AICommitInputSource, content: String) {
        self.source = source
        self.content = content
    }
}

extension WorkspaceService {
    /// A prefix is used only to detect oversize; partial input is never returned.
    func aiCommitRead(_ arguments: [String], maximumBytes: Int, allowedCodes: Set<Int32> = [0]) async throws -> String {
        let limit = min(4_000_000, max(1, maximumBytes))
        let output = try await GitProcess.run(at: url, arguments: arguments, allowedCodes: allowedCodes, outputPrefixBytes: limit + 1)
        guard output.data.count <= limit else { throw AICommitInputError.exceedsLimit }
        return String(decoding: output.data, as: UTF8.self)
    }

    /// Reads changes without staging anything. Under `.staged`, automatically
    /// falls back to unstaged tracked modifications when nothing is staged,
    /// and to untracked new files when only new files exist.
    func resolveAICommitInput(scope: AICommitScope, summaryOnly: Bool, maximumBytes: Int) async throws -> AICommitResolvedInput {
        let limit = min(4_000_000, max(1, maximumBytes))
        let common = ["--no-ext-diff", "--no-textconv", "--no-color"]
        func append(_ text: String, label: String, to result: inout String) throws {
            guard !text.isEmpty else { return }
            let section = "\n[\(label)]\n" + text
            guard result.utf8.count + section.utf8.count <= limit else { throw AICommitInputError.exceedsLimit }
            result += section
        }
        func appendDiff(cached: Bool, to result: inout String) async throws {
            let arguments = ["diff"] + (cached ? ["--cached"] : []) + common
            let label = cached ? "Staged changes" : "Unstaged changes"
            if summaryOnly {
                try append(try await aiCommitRead(arguments + ["--name-status", "--no-renames"], maximumBytes: limit - result.utf8.count), label: label, to: &result)
                try append(try await aiCommitRead(arguments + ["--shortstat", "--no-renames"], maximumBytes: limit - result.utf8.count), label: label + " counts", to: &result)
            } else {
                try append(try await aiCommitRead(arguments + ["--unified=3"], maximumBytes: limit - result.utf8.count), label: label, to: &result)
            }
        }
        func appendUntracked(to result: inout String) async throws {
            let paths = try await aiCommitRead(["ls-files", "--others", "--exclude-standard", "-z"], maximumBytes: limit)
            for path in paths.split(separator: "\0").map(String.init) {
                try Task.checkCancellation()
                let attributes = try FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(path).path)
                let kind = attributes[.type] as? FileAttributeType
                if summaryOnly || (kind != .typeRegular && kind != .typeSymbolicLink) {
                    try append("? " + String(reflecting: path) + "\n", label: "Untracked file", to: &result)
                } else {
                    let patch = try await aiCommitRead(["diff", "--no-index"] + common + ["--unified=3", "--", "/dev/null", path], maximumBytes: limit - result.utf8.count, allowedCodes: [0, 1])
                    try append(patch.isEmpty ? "? " + String(reflecting: path) + " (empty file)\n" : patch, label: "Untracked file", to: &result)
                }
            }
        }

        if scope == .workspace {
            var result = ""
            try await appendDiff(cached: true, to: &result)
            try await appendDiff(cached: false, to: &result)
            try await appendUntracked(to: &result)
            return AICommitResolvedInput(source: .workspace, content: result)
        }

        var staged = ""
        try await appendDiff(cached: true, to: &staged)
        if !staged.isEmpty { return AICommitResolvedInput(source: .staged, content: staged) }

        var unstaged = ""
        try await appendDiff(cached: false, to: &unstaged)
        if !unstaged.isEmpty { return AICommitResolvedInput(source: .unstaged, content: unstaged) }

        var untracked = ""
        try await appendUntracked(to: &untracked)
        if !untracked.isEmpty { return AICommitResolvedInput(source: .untracked, content: untracked) }

        return AICommitResolvedInput(source: .staged, content: "")
    }

    func aiCommitInput(scope: AICommitScope, summaryOnly: Bool, maximumBytes: Int) async throws -> String {
        try await resolveAICommitInput(scope: scope, summaryOnly: summaryOnly, maximumBytes: maximumBytes).content
    }
}
