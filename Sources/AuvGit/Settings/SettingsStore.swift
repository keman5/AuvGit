import Foundation

/// Typed settings storage for the AuvGit target. Every persisted key is
/// declared once in `SettingsKeys` (SettingsKeys.swift); call sites read and
/// write through `SettingsStore` — or `@SettingsValue(SettingsKeys.<key>)`
/// in views — instead of scattering raw defaults key strings. Stored key
/// names, types and defaults are unchanged from the pre-registry call
/// sites, so existing user preferences carry over without a data migration:
/// a value written under a historical key is read back through the registry,
/// and a registry write is visible under the historical key.
///
/// Scope notes:
/// - Draft-like data (commit drafts/history, trash records, session
///   checkpoints, bookmarks) is routed through here for key ownership only.
///   It stays plain defaults storage, exactly as before, and must never
///   enter a cache-eviction path.
/// - The lower modules keep their own single-file registries because they
///   cannot depend on this target: GitCore's `GitRuntimePreferences`
///   (auvgit.git.* / auvgit.network.*) and AuvGitLocalization's
///   `L10n.preferenceKey` (also registered here as `languagePreference`).
/// - `defaults:` parameters on domain APIs remain as the test-injection
///   seam; they wrap the injected suite in a `SettingsStore` immediately.
struct SettingsKey<Value> {
    let name: String
    let defaultValue: Value

    init(_ name: String, default defaultValue: Value) {
        self.name = name
        self.defaultValue = defaultValue
    }
}

// A key is an immutable name/default pair, safe to share as static state
// whenever its value type is. The [String: Any] keys in SettingsKeys are
// computed properties instead, so no non-Sendable default is ever shared.
extension SettingsKey: Sendable where Value: Sendable {}

// Immutable wrapper around UserDefaults. UserDefaults is documented as
// thread-safe but is not Sendable in the SDK, hence the unchecked conformance.
final class SettingsStore: @unchecked Sendable {
    static let shared = SettingsStore()

    /// Bump when a stored representation changes; `migrateIfNeeded`
    /// applies the steps between the stored and current versions.
    static let currentSchemaVersion = 1
    static let schemaVersionKey = "settings.schemaVersion"

    /// Posted by the underlying defaults whenever any key changes; views
    /// that must react to out-of-band writes observe this instead of
    /// reaching for the defaults center directly.
    static var didChangeNotification: Notification.Name { UserDefaults.didChangeNotification }

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        migrateIfNeeded()
    }

    private func migrateIfNeeded() {
        let stored = defaults.integer(forKey: Self.schemaVersionKey)
        guard stored < Self.currentSchemaVersion else { return }
        // Schema 1 is the baseline: every key kept its historical name
        // and representation, so there is nothing to transform yet.
        // Future steps run here in order, oldest first, and must be
        // idempotent so an interrupted migration can simply rerun.
        defaults.set(Self.currentSchemaVersion, forKey: Self.schemaVersionKey)
    }

    // MARK: Typed accessors
    //
    // A stored value of a mismatched type (corrupt or hand-edited defaults)
    // falls back to the key's declared default. Numeric bridging still
    // applies: a value stored as Int reads back as Double/Bool and a Bool
    // reads back as Int, matching the historical `as?` call sites.

    func value(for key: SettingsKey<String>) -> String {
        // Strict cast, not string(forKey:): the latter coerces a stored
        // number to its description instead of falling back.
        defaults.object(forKey: key.name) as? String ?? key.defaultValue
    }

    func value(for key: SettingsKey<Bool>) -> Bool {
        defaults.object(forKey: key.name) as? Bool ?? key.defaultValue
    }

    func value(for key: SettingsKey<Int>) -> Int {
        defaults.object(forKey: key.name) as? Int ?? key.defaultValue
    }

    func value(for key: SettingsKey<Double>) -> Double {
        defaults.object(forKey: key.name) as? Double ?? key.defaultValue
    }

    func value(for key: SettingsKey<[String]>) -> [String] {
        defaults.stringArray(forKey: key.name) ?? key.defaultValue
    }

    func value(for key: SettingsKey<[String: Any]>) -> [String: Any] {
        defaults.dictionary(forKey: key.name) ?? key.defaultValue
    }

    func set(_ value: String, for key: SettingsKey<String>) {
        defaults.set(value, forKey: key.name)
    }

    func set(_ value: Bool, for key: SettingsKey<Bool>) {
        defaults.set(value, forKey: key.name)
    }

    func set(_ value: Int, for key: SettingsKey<Int>) {
        defaults.set(value, forKey: key.name)
    }

    func set(_ value: Double, for key: SettingsKey<Double>) {
        defaults.set(value, forKey: key.name)
    }

    func set(_ value: [String], for key: SettingsKey<[String]>) {
        defaults.set(value, forKey: key.name)
    }

    func set(_ value: [String: Any], for key: SettingsKey<[String: Any]>) {
        defaults.set(value, forKey: key.name)
    }

    func set(_ value: Data, for key: SettingsKey<Data>) {
        defaults.set(value, forKey: key.name)
    }

    func remove<Value>(_ key: SettingsKey<Value>) {
        defaults.removeObject(forKey: key.name)
    }

    func hasValue<Value>(for key: SettingsKey<Value>) -> Bool {
        defaults.object(forKey: key.name) != nil
    }

    /// Optional string without a meaningful default (e.g. a remembered
    /// choice the user may not have made yet). The key's declared default
    /// documents the fallback callers apply when this returns nil.
    func optionalValue(for key: SettingsKey<String>) -> String? {
        defaults.object(forKey: key.name) as? String
    }

    /// Optional data payload (drafts, bookmarks, encoded records); nil
    /// when absent or stored under a mismatched type.
    func optionalData(for key: SettingsKey<Data>) -> Data? {
        defaults.data(forKey: key.name)
    }

    // MARK: Raw access (migration only)
    //
    // Brand migration copies arbitrary historical keys whose names are not
    // known at compile time, so it cannot go through typed keys. These are
    // the only raw-key entry points; new call sites must register a key.

    func hasRawValue(forKey name: String) -> Bool {
        defaults.object(forKey: name) != nil
    }

    func setRawValue(_ value: Any, forKey name: String) {
        defaults.set(value, forKey: name)
    }

    static func persistentDomain(forName name: String) -> [String: Any]? {
        UserDefaults.standard.persistentDomain(forName: name)
    }
}
