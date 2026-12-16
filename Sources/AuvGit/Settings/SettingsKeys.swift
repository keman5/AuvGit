import Foundation
import AuvGitLocalization

/// Central key registry: the single declaration of every defaults key the
/// AuvGit target persists — name, type and default. Names are the
/// historical key strings, unchanged, so values stored by earlier builds
/// are read back as-is. Dynamic (per-repository / per-endpoint) keys are
/// factories in SettingsKeys+Dynamic.swift; the workspace table-column key
/// lives in SettingsValue.swift because its value type is a SwiftUI type.
enum SettingsKeys {
    // General preferences (PreferencesWindow / AuvGitPreferences)
    static let preferencesRestoreRepositories = SettingsKey("preferences.restoreRepositories", default: true)
    static let preferencesDefaultMode = SettingsKey("preferences.defaultMode", default: "workspace")
    static let preferencesTheme = SettingsKey("preferences.theme", default: "system")
    static let preferencesDoubleClick = SettingsKey("preferences.doubleClick", default: "compare")
    static let preferencesFilterCase = SettingsKey("preferences.filterCase", default: "insensitive")
    static let preferencesHistoryPageSize = SettingsKey("preferences.historyPageSize", default: 200)
    static let preferencesDateStyle = SettingsKey("preferences.dateStyle", default: "datetime")
    static let preferencesBackgroundRefresh = SettingsKey("preferences.backgroundRefresh", default: true)
    static let preferencesPollInterval = SettingsKey("preferences.pollInterval", default: 30.0)
    static let languagePreference = SettingsKey(L10n.preferenceKey, default: "system")
    static let updatesManifest = SettingsKey("updates.manifest", default: "")

    // Editor / diff appearance (EditorPreferencesView and consumers)
    static let editorAdditionColor = SettingsKey("editor.additionColor", default: "")
    static let editorDeletionColor = SettingsKey("editor.deletionColor", default: "")
    static let editorModificationColor = SettingsKey("editor.modificationColor", default: "")
    static let editorFontName = SettingsKey("editor.fontName", default: "")
    static let editorFontSize = SettingsKey("editor.fontSize", default: 12.0)
    static let editorFixedWidthOnly = SettingsKey("editor.fixedWidthOnly", default: true)
    static let editorShowLineNumbers = SettingsKey("editor.showLineNumbers", default: true)
    static let editorWrapLines = SettingsKey("editor.wrapLines", default: false)
    static let editorTabWidth = SettingsKey("editor.tabWidth", default: 4)
    static let editorSynchronizeScroll = SettingsKey("editor.synchronizeScroll", default: true)
    static let editorSyntaxHighlight = SettingsKey("editor.syntaxHighlight", default: true)
    static let editorCharacterDiff = SettingsKey("editor.characterDiff", default: true)
    static let editorShowWhitespace = SettingsKey("editor.showWhitespace", default: false)
    static let editorHighlightCurrentLine = SettingsKey("editor.highlightCurrentLine", default: true)
    static let editorComparisonLayoutMode = SettingsKey("editor.comparisonLayoutMode", default: "automatic")
    static let editorDefaultDiffSideBySide = SettingsKey("editor.defaultDiffSideBySide", default: true)
    static let diffCompact = SettingsKey("diff.compact", default: false)
    static let textPreviewForcedFormats = SettingsKey("preview.forcedTextFormats",
                                                      default: TextPreviewPreferences.defaultFormats)

    // Workspace / sidebar
    static let workspaceShowHiddenFiles = SettingsKey("workspace.showHiddenFiles", default: true)
    static let sidebarLocalBranchesExpanded = SettingsKey("sidebar.localBranchesExpanded", default: true)
    static let sidebarStashesExpanded = SettingsKey("sidebar.stashesExpanded", default: true)
    static let recentRepositories = SettingsKey<[String]>("recentRepositories", default: [])
    static let ordinaryProjects = SettingsKey<[String]>("ordinaryProjects", default: [])

    // History pane columns, labels and scope
    static let historyShowAuthorAvatars = SettingsKey("history.showAuthorAvatars", default: true)
    static let historyShowAuthorNames = SettingsKey("history.showAuthorNames", default: true)
    static let historyShowRemoteLabels = SettingsKey("history.showRemoteLabels", default: true)
    static let historyShowTagLabels = SettingsKey("history.showTagLabels", default: true)
    static let historyIdentityMode = SettingsKey("history.identityMode", default: HistoryIdentityMode.author.rawValue)
    static let historyShowIdentityEmails = SettingsKey("history.showIdentityEmails", default: false)
    static let historyShowDateColumn = SettingsKey("history.showDateColumn", default: true)
    static let historyShowHashColumn = SettingsKey("history.showHashColumn", default: true)
    static let historyShowOverlapColumn = SettingsKey("history.showOverlapColumn", default: false)
    static let historyWorkspaceShowMergedCommits = SettingsKey("history.workspaceShowMergedCommits", default: false)
    static var historyCheckedRefs: SettingsKey<[String: Any]> { SettingsKey<[String: Any]>("history.checkedRefs.v2", default: [:]) }
    /// Pre-v2 scope payload, read-only fallback in HistoryBranchScope.load.
    static var historyCheckedRefsLegacy: SettingsKey<[String: Any]> { SettingsKey<[String: Any]>("history.checkedRefs.v1", default: [:]) }
    static let logComparisonHeight = SettingsKey("log.comparisonHeight.v1", default: 360.0)
    static let logCommitDetailsHeight = SettingsKey("log.commitDetailsHeight.v1", default: 144.0)

    // AI commit
    static let aiCommitProvider = SettingsKey("aiCommit.provider", default: "codex")
    static let aiCommitEndpoint = SettingsKey("aiCommit.endpoint",
                                              default: "https://api.openai.com/v1/chat/completions")
    static let aiCommitModel = SettingsKey("aiCommit.model", default: "gpt-6.1-sol")
    /// No static default: the fallback is the resolved local executable,
    /// computed by `AICommitConfiguration.defaultExecutable`.
    static let aiCommitExecutable = SettingsKey("aiCommit.executable", default: "")
    static let aiCommitRememberedScope = SettingsKey("aiCommit.rememberedScope", default: "")
    static let aiCommitMaximumPatchKB = SettingsKey("aiCommit.maximumPatchKB", default: 120)
    static let aiCommitMessageLanguage = SettingsKey("aiCommit.messageLanguage", default: "automatic")
    static let aiCommitMessageFormat = SettingsKey("aiCommit.messageFormat", default: "automatic")
    static let aiCommitMessageTemplate = SettingsKey("aiCommit.messageTemplate", default: #"$0: $1\n\n$2"#)

    // External comparison/merge tool. The executable default depends on
    // whether Beyond Compare is installed right now, so it is computed on
    // each access exactly as the old view-level default was.
    static var externalComparisonExecutable: SettingsKey<String> {
        SettingsKey("externalComparisonExecutable", default: ExternalComparisonConfiguration.defaultExecutable)
    }
    static let externalComparisonArguments = SettingsKey("externalComparisonArguments",
                                                         default: ExternalComparisonConfiguration.compareArguments)
    static let externalMergeArguments = SettingsKey("externalMergeArguments",
                                                    default: ExternalComparisonConfiguration.mergeArguments)

    // Window shell / toolbar
    /// Optional: falls back to the legacy prototype key, then "borderless".
    static let windowFrameMode = SettingsKey("window.frameMode", default: "borderless")
    static let windowFramePrototype = SettingsKey("window.framePrototype", default: "borderless")
    static let windowShellFrame = SettingsKey("window.shellFrame.v1", default: "")
    static var windowBorderlessToolbar: SettingsKey<[String: Any]> { SettingsKey<[String: Any]>("window.borderlessToolbar.v1", default: [:]) }

    // Keyboard shortcuts (per-command payloads are dynamic keys)
    static let shortcutDeleteFileBackspaceMigrated = SettingsKey("shortcut.deleteFile.backspaceMigrated", default: false)

    // Repository creation / clone
    /// Optional remembered clone parent; empty means "derive from home".
    static let repositoryCloneParent = SettingsKey("repository.cloneParent.v1", default: "")
    static let repositoryCreationDraft = SettingsKey<Data>("repository.creationDraft.v1", default: Data())

    // User data kept in defaults for key ownership only (see SettingsStore)
    static var commitMessageHistory: SettingsKey<[String: Any]> { SettingsKey<[String: Any]>("commitMessageHistory.v1", default: [:]) }
    static let repositorySession = SettingsKey<Data>("repositorySession.v1", default: Data())
    static let repositorySessionBackup = SettingsKey<Data>("repositorySession.v1.backup", default: Data())
    static let repositorySessionCorrupt = SettingsKey<Data>("repositorySession.v1.corrupt", default: Data())

    // Brand migration (RayGit -> AuvGit), arbitrary legacy keys copied raw
    static let brandMigrationDone = SettingsKey("brand.auvgit.migrated", default: false)
    static let brandLegacyDomain = "dev.raygit.mac"
}
