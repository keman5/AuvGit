import Foundation

/// Gives each active read a generation. An obsolete read may neither publish
/// results nor release a slot already acquired by its replacement.
struct RepositoryRefreshGate {
    enum Origin { case explicit, automatic }

    private var active: (repository: URL, origin: Origin)?
    private(set) var generation = UUID()

    func hasRead(for repository: URL) -> Bool {
        active?.repository == repository
    }

    mutating func begin(for repository: URL, origin: Origin = .explicit) -> UUID? {
        guard !hasRead(for: repository) else { return nil }
        active = (repository, origin)
        generation = UUID()
        return generation
    }

    mutating func finish(_ completed: UUID) {
        if generation == completed { active = nil }
    }

    mutating func invalidateAutomaticRead() {
        if active?.origin == .automatic { invalidate() }
    }

    mutating func invalidate() {
        generation = UUID()
        active = nil
    }
}
