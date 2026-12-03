import Foundation

public struct BranchDivergence: Equatable, Sendable {
    public let ahead: Int
    public let behind: Int

    init?(gitOutput: String) {
        let counts = gitOutput.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard counts.count == 2 else { return nil }
        ahead = counts[0]
        behind = counts[1]
    }
}

extension GitRepository {
    public func upstreamDivergence() async throws -> BranchDivergence? {
        BranchDivergence(gitOutput: try await upstreamDivergenceOutput())
    }

    func upstreamDivergenceOutput() async throws -> String {
        try await divergenceOutput(comparedTo: "@{upstream}")
    }

    // A caller may compare against a pinned upstream commit instead of a live ref.
    func divergenceOutput(comparedTo upstream: String) async throws -> String {
        try await workflowRead(["rev-list", "--left-right", "--count", "HEAD..." + upstream])
    }
}
