import Foundation
import GitCore

struct CommitMessageHistory {
    static let limit = 10
    static func menuTitle(_ message: String) -> String {
        let title = message.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? message
        return title.count > 60 ? String(title.prefix(59)) + "…" : title
    }
    private let settings: SettingsStore

    init(defaults: UserDefaults = .standard) { self.settings = SettingsStore(defaults: defaults) }

    func messages(for repositoryURL: URL) -> [String] {
        let values = settings.value(for: SettingsKeys.commitMessageHistory)[RepositoryLocation.key(for: repositoryURL)] as? [String] ?? []
        var seen = Set<String>()
        return Array(values.filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted
        }.prefix(Self.limit))
    }

    func record(_ message: String, for repositoryURL: URL) {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var histories = settings.value(for: SettingsKeys.commitMessageHistory)
        let repositoryKey = RepositoryLocation.key(for: repositoryURL)
        let updated = [message] + messages(for: repositoryURL).filter { $0 != message }
        histories[repositoryKey] = Array(updated.prefix(Self.limit))
        settings.set(histories, for: SettingsKeys.commitMessageHistory)
    }

    func clear(for repositoryURL: URL) {
        var histories = settings.value(for: SettingsKeys.commitMessageHistory)
        histories.removeValue(forKey: RepositoryLocation.key(for: repositoryURL))
        if histories.isEmpty { settings.remove(SettingsKeys.commitMessageHistory) }
        else { settings.set(histories, for: SettingsKeys.commitMessageHistory) }
    }

}
