import SwiftUI

/// View binding for a registered setting: the SettingsStore equivalent of
/// `@AppStorage`. It is backed by AppStorage itself, so storage, default
/// handling and view invalidation on out-of-band writes are identical to
/// the historical `@AppStorage("<key>")` declarations — only the key and
/// default now come from the registry instead of a call-site literal.
///
///     @SettingsValue(SettingsKeys.editorFontSize) private var fontSize
///     Toggle(..., isOn: $showHidden)   // projected Binding, as before
@propertyWrapper
struct SettingsValue<Value>: DynamicProperty {
    @AppStorage private var storage: Value

    init(storage: AppStorage<Value>) {
        _storage = storage
    }

    var wrappedValue: Value {
        get { storage }
        nonmutating set { storage = newValue }
    }

    var projectedValue: Binding<Value> { $storage }
}

extension SettingsValue where Value == String {
    init(_ key: SettingsKey<String>) {
        self.init(storage: AppStorage(wrappedValue: key.defaultValue, key.name))
    }
}

extension SettingsValue where Value == Bool {
    init(_ key: SettingsKey<Bool>) {
        self.init(storage: AppStorage(wrappedValue: key.defaultValue, key.name))
    }
}

extension SettingsValue where Value == Int {
    init(_ key: SettingsKey<Int>) {
        self.init(storage: AppStorage(wrappedValue: key.defaultValue, key.name))
    }
}

extension SettingsValue where Value == Double {
    init(_ key: SettingsKey<Double>) {
        self.init(storage: AppStorage(wrappedValue: key.defaultValue, key.name))
    }
}

extension SettingsValue {
    init<Row>(_ key: SettingsKey<TableColumnCustomization<Row>>)
    where Value == TableColumnCustomization<Row> {
        self.init(storage: AppStorage(wrappedValue: key.defaultValue, key.name))
    }
}

extension SettingsKeys {
    /// Workspace table column visibility/order. Generic over the row type,
    /// so it is a factory; the stored name is the historical key.
    static func workspaceColumns<Row>() -> SettingsKey<TableColumnCustomization<Row>> {
        SettingsKey("workspace.columns.v1", default: TableColumnCustomization<Row>())
    }
}
