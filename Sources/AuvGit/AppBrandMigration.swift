import Foundation

enum AppBrandMigration {
    // Keep the old domain only as an upgrade source; all new writes use AuvGit.
    static func migrate(defaults: UserDefaults = .standard,
                        legacy: [String: Any]? = SettingsStore.persistentDomain(forName: SettingsKeys.brandLegacyDomain)) {
        let settings = SettingsStore(defaults: defaults)
        guard !settings.value(for: SettingsKeys.brandMigrationDone) else { return }
        for (key, value) in legacy ?? [:] {
            let migratedKey = key.replacingOccurrences(of: "RayGit", with: "AuvGit")
                .replacingOccurrences(of: "raygit", with: "auvgit")
                .replacingOccurrences(of: "rayGit", with: "auvGit")
            // Arbitrary historical key names: raw access is migration-only.
            if !settings.hasRawValue(forKey: migratedKey) { settings.setRawValue(value, forKey: migratedKey) }
        }
        settings.set(true, for: SettingsKeys.brandMigrationDone)
    }
}
