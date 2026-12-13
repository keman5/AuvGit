import XCTest
@testable import AuvGit

/// Compatibility contract for the SettingsStore registry: historical key
/// names are unchanged, so values stored by earlier builds must read back
/// through the registry and registry writes must land on the old keys.
final class SettingsStoreTests: XCTestCase {
    private func makeDefaults() throws -> (UserDefaults, () -> Void) {
        let name = "SettingsStoreTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    func testLegacyValuesAreReadThroughRegistry() throws {
        let (defaults, cleanup) = try makeDefaults(); defer { cleanup() }
        defaults.set("dark", forKey: "preferences.theme")
        defaults.set(false, forKey: "preferences.restoreRepositories")
        defaults.set(500, forKey: "preferences.historyPageSize")
        defaults.set(45.0, forKey: "preferences.pollInterval")
        defaults.set("zh-Hans", forKey: "appLanguage")
        defaults.set(false, forKey: "editor.syntaxHighlight")
        defaults.set(16.0, forKey: "editor.fontSize")
        defaults.set(8, forKey: "editor.tabWidth")
        defaults.set(["/a", "/b"], forKey: "recentRepositories")
        defaults.set(["items": ["pull"], "showsText": true], forKey: "window.borderlessToolbar.v1")
        defaults.set(Data([1, 2, 3]), forKey: "repositorySession.v1")
        defaults.set("swift", forKey: "comparison.language./repo/src/main.swift")
        defaults.set(Data([9]), forKey: "bookmark:/repo")
        defaults.set(Data([7]), forKey: "AuvGit.TrashRecords./repo")
        defaults.set("alice", forKey: "remoteCredential.preferred.https|example.com|443")

        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesTheme), "dark")
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesRestoreRepositories), false)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesHistoryPageSize), 500)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesPollInterval), 45.0)
        XCTAssertEqual(settings.value(for: SettingsKeys.languagePreference), "zh-Hans")
        XCTAssertEqual(settings.value(for: SettingsKeys.editorSyntaxHighlight), false)
        XCTAssertEqual(settings.value(for: SettingsKeys.editorFontSize), 16.0)
        XCTAssertEqual(settings.value(for: SettingsKeys.editorTabWidth), 8)
        XCTAssertEqual(settings.value(for: SettingsKeys.recentRepositories), ["/a", "/b"])
        XCTAssertEqual(settings.value(for: SettingsKeys.windowBorderlessToolbar)["items"] as? [String], ["pull"])
        XCTAssertEqual(settings.optionalData(for: SettingsKeys.repositorySession), Data([1, 2, 3]))
        XCTAssertEqual(settings.value(for: SettingsKeys.comparisonLanguage(repositoryPath: "/repo", path: "src/main.swift")), "swift")
        XCTAssertEqual(settings.optionalData(for: SettingsKeys.repositoryBookmark(path: "/repo")), Data([9]))
        XCTAssertEqual(settings.optionalData(for: SettingsKeys.trashRecords(repositoryPath: "/repo")), Data([7]))
        XCTAssertEqual(settings.optionalValue(for: SettingsKeys.remoteCredentialPreferred(transport: "https", host: "example.com", port: 443)), "alice")
    }

    func testRegistryWritesLandOnLegacyKeys() throws {
        let (defaults, cleanup) = try makeDefaults(); defer { cleanup() }
        let settings = SettingsStore(defaults: defaults)
        settings.set("light", for: SettingsKeys.preferencesTheme)
        settings.set(true, for: SettingsKeys.workspaceShowHiddenFiles)
        settings.set(250, for: SettingsKeys.aiCommitMaximumPatchKB)
        settings.set(14.0, for: SettingsKeys.editorFontSize)
        settings.set(["/x"], for: SettingsKeys.ordinaryProjects)
        settings.set(["items": ["push"]], for: SettingsKeys.windowBorderlessToolbar)
        settings.set(Data([4]), for: SettingsKeys.repositoryCreationDraft)
        settings.set("python", for: SettingsKeys.comparisonLanguage(repositoryPath: "/r", path: "a.py"))
        settings.set(Data([5]), for: SettingsKeys.shortcutBinding(command: "refresh"))
        settings.set("o", for: SettingsKeys.shortcutLegacy(command: "open"))
        settings.set("/keys/id", for: SettingsKeys.remoteCredentialSSHPath(identity: "git@example.com"))
        settings.set(Data([6]), for: SettingsKeys.remoteCredentialSSHBookmark(identity: "git@example.com"))

        XCTAssertEqual(defaults.string(forKey: "preferences.theme"), "light")
        XCTAssertEqual(defaults.bool(forKey: "workspace.showHiddenFiles"), true)
        XCTAssertEqual(defaults.integer(forKey: "aiCommit.maximumPatchKB"), 250)
        XCTAssertEqual(defaults.double(forKey: "editor.fontSize"), 14.0)
        XCTAssertEqual(defaults.stringArray(forKey: "ordinaryProjects"), ["/x"])
        XCTAssertEqual(defaults.dictionary(forKey: "window.borderlessToolbar.v1")?["items"] as? [String], ["push"])
        XCTAssertEqual(defaults.data(forKey: "repository.creationDraft.v1"), Data([4]))
        XCTAssertEqual(defaults.string(forKey: "comparison.language./r/a.py"), "python")
        XCTAssertEqual(defaults.data(forKey: "shortcut.binding.refresh"), Data([5]))
        XCTAssertEqual(defaults.string(forKey: "shortcut.open"), "o")
        XCTAssertEqual(defaults.string(forKey: "remoteCredential.ssh.path.git@example.com"), "/keys/id")
        XCTAssertEqual(defaults.data(forKey: "remoteCredential.ssh.bookmark.git@example.com"), Data([6]))
    }

    func testDefaultsWhenAbsent() throws {
        let (defaults, cleanup) = try makeDefaults(); defer { cleanup() }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesRestoreRepositories), true)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesDefaultMode), "workspace")
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesTheme), "system")
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesDoubleClick), "compare")
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesFilterCase), "insensitive")
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesHistoryPageSize), 200)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesDateStyle), "datetime")
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesBackgroundRefresh), true)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesPollInterval), 30.0)
        XCTAssertEqual(settings.value(for: SettingsKeys.languagePreference), "system")
        XCTAssertEqual(settings.value(for: SettingsKeys.editorFontSize), 12.0)
        XCTAssertEqual(settings.value(for: SettingsKeys.editorTabWidth), 4)
        XCTAssertEqual(settings.value(for: SettingsKeys.editorWrapLines), false)
        XCTAssertEqual(settings.value(for: SettingsKeys.editorComparisonLayoutMode), "automatic")
        XCTAssertEqual(settings.value(for: SettingsKeys.workspaceShowHiddenFiles), true)
        XCTAssertEqual(settings.value(for: SettingsKeys.historyIdentityMode), HistoryIdentityMode.author.rawValue)
        XCTAssertEqual(settings.value(for: SettingsKeys.historyWorkspaceShowMergedCommits), false)
        XCTAssertEqual(settings.value(for: SettingsKeys.logComparisonHeight), 300.0)
        XCTAssertEqual(settings.value(for: SettingsKeys.aiCommitMaximumPatchKB), 120)
        XCTAssertEqual(settings.value(for: SettingsKeys.aiCommitMessageTemplate), #"$0: $1\n\n$2"#)
        XCTAssertEqual(settings.value(for: SettingsKeys.textPreviewForcedFormats), TextPreviewPreferences.defaultFormats)
        XCTAssertEqual(settings.value(for: SettingsKeys.recentRepositories), [])
        XCTAssertTrue(settings.value(for: SettingsKeys.commitMessageHistory).isEmpty)
        XCTAssertNil(settings.optionalValue(for: SettingsKeys.repositoryCloneParent))
        XCTAssertNil(settings.optionalData(for: SettingsKeys.repositorySession))
        XCTAssertFalse(settings.hasValue(for: SettingsKeys.preferencesTheme))
    }

    func testTypeMismatchFallsBackToDefault() throws {
        let (defaults, cleanup) = try makeDefaults(); defer { cleanup() }
        defaults.set("not-a-number", forKey: "preferences.historyPageSize")
        defaults.set("yes", forKey: "preferences.restoreRepositories")
        defaults.set("fast", forKey: "preferences.pollInterval")
        defaults.set(42, forKey: "preferences.theme")
        defaults.set("nope", forKey: "recentRepositories")
        defaults.set("nope", forKey: "commitMessageHistory.v1")
        defaults.set("nope", forKey: "repositorySession.v1")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesHistoryPageSize), 200)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesRestoreRepositories), true)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesPollInterval), 30.0)
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesTheme), "system")
        XCTAssertEqual(settings.value(for: SettingsKeys.recentRepositories), [])
        XCTAssertTrue(settings.value(for: SettingsKeys.commitMessageHistory).isEmpty)
        XCTAssertNil(settings.optionalData(for: SettingsKeys.repositorySession))
    }

    func testNumericBridgingStillApplies() throws {
        let (defaults, cleanup) = try makeDefaults(); defer { cleanup() }
        // Values written by older builds (or @AppStorage) may land as a
        // sibling numeric type; the historical `as?` reads bridged them.
        defaults.set(12, forKey: "editor.fontSize")
        defaults.set(1, forKey: "workspace.showHiddenFiles")
        defaults.set(true, forKey: "editor.tabWidth")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.value(for: SettingsKeys.editorFontSize), 12.0)
        XCTAssertEqual(settings.value(for: SettingsKeys.workspaceShowHiddenFiles), true)
        XCTAssertEqual(settings.value(for: SettingsKeys.editorTabWidth), 1)
    }

    func testRemoveAndHasValue() throws {
        let (defaults, cleanup) = try makeDefaults(); defer { cleanup() }
        let settings = SettingsStore(defaults: defaults)
        settings.set("dark", for: SettingsKeys.preferencesTheme)
        XCTAssertTrue(settings.hasValue(for: SettingsKeys.preferencesTheme))
        settings.remove(SettingsKeys.preferencesTheme)
        XCTAssertFalse(settings.hasValue(for: SettingsKeys.preferencesTheme))
        XCTAssertNil(defaults.object(forKey: "preferences.theme"))
        XCTAssertEqual(settings.value(for: SettingsKeys.preferencesTheme), "system")
    }

    func testEditorResetWritesHistoricalKeysAndDefaults() throws {
        let (defaults, cleanup) = try makeDefaults(); defer { cleanup() }
        defaults.set(20.0, forKey: "editor.fontSize")
        defaults.set(false, forKey: "editor.syntaxHighlight")
        defaults.set("sideBySide", forKey: "editor.comparisonLayoutMode")
        SettingsStore(defaults: defaults).resetEditorPreferences()
        XCTAssertEqual(defaults.double(forKey: "editor.fontSize"), 12.0)
        XCTAssertEqual(defaults.bool(forKey: "editor.syntaxHighlight"), true)
        XCTAssertEqual(defaults.string(forKey: "editor.comparisonLayoutMode"), "automatic")
        XCTAssertEqual(defaults.integer(forKey: "editor.tabWidth"), 4)
        XCTAssertEqual(defaults.bool(forKey: "editor.wrapLines"), false)
        XCTAssertEqual(defaults.string(forKey: "editor.additionColor"), "")
    }

    /// Renaming a registered key would silently drop user settings; pin
    /// every static name so a rename has to be a deliberate migration.
    func testRegisteredKeyNamesAreStable() {
        let names: [String] = [
            SettingsKeys.preferencesRestoreRepositories.name, SettingsKeys.preferencesDefaultMode.name,
            SettingsKeys.preferencesTheme.name, SettingsKeys.preferencesDoubleClick.name,
            SettingsKeys.preferencesFilterCase.name, SettingsKeys.preferencesHistoryPageSize.name,
            SettingsKeys.preferencesDateStyle.name, SettingsKeys.preferencesBackgroundRefresh.name,
            SettingsKeys.preferencesPollInterval.name, SettingsKeys.languagePreference.name,
            SettingsKeys.updatesManifest.name,
            SettingsKeys.editorAdditionColor.name, SettingsKeys.editorDeletionColor.name,
            SettingsKeys.editorModificationColor.name, SettingsKeys.editorFontName.name,
            SettingsKeys.editorFontSize.name, SettingsKeys.editorFixedWidthOnly.name,
            SettingsKeys.editorShowLineNumbers.name, SettingsKeys.editorWrapLines.name,
            SettingsKeys.editorTabWidth.name, SettingsKeys.editorSynchronizeScroll.name,
            SettingsKeys.editorSyntaxHighlight.name, SettingsKeys.editorCharacterDiff.name,
            SettingsKeys.editorShowWhitespace.name, SettingsKeys.editorHighlightCurrentLine.name,
            SettingsKeys.editorComparisonLayoutMode.name, SettingsKeys.editorDefaultDiffSideBySide.name,
            SettingsKeys.diffCompact.name, SettingsKeys.textPreviewForcedFormats.name,
            SettingsKeys.workspaceShowHiddenFiles.name, SettingsKeys.sidebarLocalBranchesExpanded.name,
            SettingsKeys.sidebarStashesExpanded.name, SettingsKeys.recentRepositories.name,
            SettingsKeys.ordinaryProjects.name,
            SettingsKeys.historyShowAuthorAvatars.name, SettingsKeys.historyShowAuthorNames.name,
            SettingsKeys.historyShowRemoteLabels.name, SettingsKeys.historyShowTagLabels.name,
            SettingsKeys.historyIdentityMode.name, SettingsKeys.historyShowIdentityEmails.name,
            SettingsKeys.historyShowDateColumn.name, SettingsKeys.historyShowHashColumn.name,
            SettingsKeys.historyShowOverlapColumn.name, SettingsKeys.historyWorkspaceShowMergedCommits.name,
            SettingsKeys.historyCheckedRefs.name, SettingsKeys.historyCheckedRefsLegacy.name,
            SettingsKeys.logComparisonHeight.name,
            SettingsKeys.aiCommitProvider.name, SettingsKeys.aiCommitEndpoint.name,
            SettingsKeys.aiCommitModel.name, SettingsKeys.aiCommitExecutable.name,
            SettingsKeys.aiCommitRememberedScope.name, SettingsKeys.aiCommitMaximumPatchKB.name,
            SettingsKeys.aiCommitMessageLanguage.name, SettingsKeys.aiCommitMessageFormat.name,
            SettingsKeys.aiCommitMessageTemplate.name,
            SettingsKeys.externalComparisonExecutable.name, SettingsKeys.externalComparisonArguments.name,
            SettingsKeys.externalMergeArguments.name,
            SettingsKeys.windowFrameMode.name, SettingsKeys.windowFramePrototype.name,
            SettingsKeys.windowShellFrame.name, SettingsKeys.windowBorderlessToolbar.name,
            SettingsKeys.shortcutDeleteFileBackspaceMigrated.name,
            SettingsKeys.repositoryCloneParent.name, SettingsKeys.repositoryCreationDraft.name,
            SettingsKeys.commitMessageHistory.name, SettingsKeys.repositorySession.name,
            SettingsKeys.repositorySessionBackup.name, SettingsKeys.repositorySessionCorrupt.name,
            SettingsKeys.brandMigrationDone.name,
        ]
        XCTAssertEqual(names.count, Set(names).count, "registered key names must be unique")
        XCTAssertEqual(Set(names), [
            "preferences.restoreRepositories", "preferences.defaultMode", "preferences.theme",
            "preferences.doubleClick", "preferences.filterCase", "preferences.historyPageSize",
            "preferences.dateStyle", "preferences.backgroundRefresh", "preferences.pollInterval",
            "appLanguage", "updates.manifest",
            "editor.additionColor", "editor.deletionColor", "editor.modificationColor",
            "editor.fontName", "editor.fontSize", "editor.fixedWidthOnly", "editor.showLineNumbers",
            "editor.wrapLines", "editor.tabWidth", "editor.synchronizeScroll", "editor.syntaxHighlight",
            "editor.characterDiff", "editor.showWhitespace", "editor.highlightCurrentLine",
            "editor.comparisonLayoutMode", "editor.defaultDiffSideBySide", "diff.compact",
            "preview.forcedTextFormats", "workspace.showHiddenFiles",
            "sidebar.localBranchesExpanded", "sidebar.stashesExpanded",
            "recentRepositories", "ordinaryProjects",
            "history.showAuthorAvatars", "history.showAuthorNames", "history.showRemoteLabels",
            "history.showTagLabels", "history.identityMode", "history.showIdentityEmails",
            "history.showDateColumn", "history.showHashColumn", "history.showOverlapColumn",
            "history.workspaceShowMergedCommits", "history.checkedRefs.v2", "history.checkedRefs.v1",
            "log.comparisonHeight.v1",
            "aiCommit.provider", "aiCommit.endpoint", "aiCommit.model", "aiCommit.executable",
            "aiCommit.rememberedScope", "aiCommit.maximumPatchKB", "aiCommit.messageLanguage",
            "aiCommit.messageFormat", "aiCommit.messageTemplate",
            "externalComparisonExecutable", "externalComparisonArguments", "externalMergeArguments",
            "window.frameMode", "window.framePrototype", "window.shellFrame.v1",
            "window.borderlessToolbar.v1", "shortcut.deleteFile.backspaceMigrated",
            "repository.cloneParent.v1", "repository.creationDraft.v1", "commitMessageHistory.v1",
            "repositorySession.v1", "repositorySession.v1.backup", "repositorySession.v1.corrupt",
            "brand.auvgit.migrated",
        ])
    }

    func testSettingsValueWrapperReadsAndWritesThrough() {
        struct Probe {
            @SettingsValue(SettingsKeys.editorFontSize) var fontSize
        }
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "editor.fontSize")
        defer {
            if let previous { defaults.set(previous, forKey: "editor.fontSize") }
            else { defaults.removeObject(forKey: "editor.fontSize") }
        }
        let probe = Probe()
        probe.fontSize = 15.0
        XCTAssertEqual(defaults.double(forKey: "editor.fontSize"), 15.0)
        // Out-of-band write is visible to a fresh wrapper over the same
        // storage; in a view, AppStorage's own invalidation (unchanged
        // from the pre-registry @AppStorage) drives re-rendering.
        defaults.set(11.0, forKey: "editor.fontSize")
        XCTAssertEqual(Probe().fontSize, 11.0)
        probe.$fontSize.wrappedValue = 13.0
        XCTAssertEqual(defaults.double(forKey: "editor.fontSize"), 13.0)
    }
}
