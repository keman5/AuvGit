import Foundation

/// Gives each active read a generation. An obsolete read may neither publish
/// results nor release a slot already acquired by its replacement.
struct RepositoryRefreshGate {
    private var repository: URL?
    private(set) var generation = UUID()

    func hasRead(for repository: URL) -> Bool {
        self.repository == repository
    }

    mutating func begin(for repository: URL) -> UUID? {
        guard !hasRead(for: repository) else { return nil }
        self.repository = repository
        generation = UUID()
        return generation
    }

    mutating func finish(_ completed: UUID) {
        if generation == completed { repository = nil }
    }

    mutating func invalidate() {
        generation = UUID()
        repository = nil
    }
}
