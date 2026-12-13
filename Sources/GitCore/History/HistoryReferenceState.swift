import Foundation

public struct HistoryReferenceState: Equatable, Sendable {
    let symbolicHead: String
    let refs: String
    let shallowBoundary: String
    let upstream: String?
    let recyclableCommits: [String]?
    let grafts: String

    public var head: String? {
        refs.split(separator: "\n").first { $0.hasSuffix(" HEAD") }?.split(separator: " ").first.map(String.init)
    }
    var identity: String { symbolicHead + refs + "\0" + shallowBoundary + "\0" + (upstream ?? "") + "\0" + grafts }
}
