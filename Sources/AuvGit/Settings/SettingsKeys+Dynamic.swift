import Foundation

/// Dynamic registry keys: one stored entry per repository, file, command
/// or remote endpoint. The composed names are byte-identical to the
/// historical string concatenations at the old call sites.
extension SettingsKeys {
    /// Per-file comparison language override.
    static func comparisonLanguage(repositoryPath: String, path: String) -> SettingsKey<String> {
        SettingsKey("comparison.language." + repositoryPath + "/" + path, default: "automatic")
    }

    /// Security-scoped bookmark for an opened repository folder.
    static func repositoryBookmark(path: String) -> SettingsKey<Data> {
        SettingsKey("bookmark:" + path, default: Data())
    }

    /// Trashed-file records for one repository working tree.
    static func trashRecords(repositoryPath: String) -> SettingsKey<Data> {
        SettingsKey("AuvGit.TrashRecords." + repositoryPath, default: Data())
    }

    /// Encoded ShortcutBinding for one command.
    static func shortcutBinding(command: String) -> SettingsKey<Data> {
        SettingsKey("shortcut.binding." + command, default: Data())
    }

    /// Legacy single-key shortcut (open/refresh/stage/commit), still read
    /// as the seed for bindings and rewritten by restoreDefaults.
    static func shortcutLegacy(command: String) -> SettingsKey<String> {
        SettingsKey("shortcut." + command, default: "")
    }

    /// Remembered username for one remote endpoint.
    static func remoteCredentialPreferred(transport: String, host: String, port: Int) -> SettingsKey<String> {
        SettingsKey("remoteCredential.preferred." + transport + "|" + host + "|" + String(port), default: "")
    }

    /// SSH private-key path for one credential identity.
    static func remoteCredentialSSHPath(identity: String) -> SettingsKey<String> {
        SettingsKey("remoteCredential.ssh.path." + identity, default: "")
    }

    /// Security-scoped bookmark for the SSH private key.
    static func remoteCredentialSSHBookmark(identity: String) -> SettingsKey<Data> {
        SettingsKey("remoteCredential.ssh.bookmark." + identity, default: Data())
    }
}

extension SettingsStore {
    /// Editor reset: writes every editor key's declared default back,
    /// exactly the set the historical EditorPreferences.reset() wrote.
    func resetEditorPreferences() {
        set(SettingsKeys.editorAdditionColor.defaultValue, for: SettingsKeys.editorAdditionColor)
        set(SettingsKeys.editorDeletionColor.defaultValue, for: SettingsKeys.editorDeletionColor)
        set(SettingsKeys.editorModificationColor.defaultValue, for: SettingsKeys.editorModificationColor)
        set(SettingsKeys.editorFontName.defaultValue, for: SettingsKeys.editorFontName)
        set(SettingsKeys.editorFontSize.defaultValue, for: SettingsKeys.editorFontSize)
        set(SettingsKeys.editorFixedWidthOnly.defaultValue, for: SettingsKeys.editorFixedWidthOnly)
        set(SettingsKeys.editorShowLineNumbers.defaultValue, for: SettingsKeys.editorShowLineNumbers)
        set(SettingsKeys.editorWrapLines.defaultValue, for: SettingsKeys.editorWrapLines)
        set(SettingsKeys.editorTabWidth.defaultValue, for: SettingsKeys.editorTabWidth)
        set(SettingsKeys.editorSynchronizeScroll.defaultValue, for: SettingsKeys.editorSynchronizeScroll)
        set(SettingsKeys.editorSyntaxHighlight.defaultValue, for: SettingsKeys.editorSyntaxHighlight)
        set(SettingsKeys.editorCharacterDiff.defaultValue, for: SettingsKeys.editorCharacterDiff)
        set(SettingsKeys.editorShowWhitespace.defaultValue, for: SettingsKeys.editorShowWhitespace)
        set(SettingsKeys.editorHighlightCurrentLine.defaultValue, for: SettingsKeys.editorHighlightCurrentLine)
        set(SettingsKeys.editorComparisonLayoutMode.defaultValue, for: SettingsKeys.editorComparisonLayoutMode)
        set(SettingsKeys.editorDefaultDiffSideBySide.defaultValue, for: SettingsKeys.editorDefaultDiffSideBySide)
    }
}
