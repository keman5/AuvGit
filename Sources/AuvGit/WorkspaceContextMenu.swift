import AppKit
import GitCore
import AuvGitLocalization

func fileContextText(_ key: String) -> String { L10n.text(key, table: "FileContext") }

/// All context actions keep the clicked paths, including clean tree files.
struct WorkspaceContextEligibility {
    let paths: Set<String>
    let files: [GitFile]
    let existing: Set<String>
    var recreatableConflicts: Set<String> = []
    var rows: [GitFile] { files.filter { paths.contains($0.path) } }
    var allExisting: Bool { !paths.isEmpty && paths.isSubset(of: existing) }
    var canResolveConflicts: Bool { !paths.isEmpty && rows.count == paths.count && rows.allSatisfy(\.isConflict) }
    var canRecreateConflict: Bool { !paths.isEmpty && paths.isSubset(of: recreatableConflicts) && rows.count == paths.count && !rows.contains(where: \.isConflict) }
    var canIgnore: Bool { allExisting && rows.count == paths.count && rows.allSatisfy(\.isUntracked) }
    func canHistory(allowCleanFile: Bool) -> Bool {
        guard paths.count == 1 else { return false }
        if let row = rows.first { return (!row.isUntracked || row.isStaged) && row.indexStatus != "A" }
        return allowCleanFile && allExisting
    }
    func canGit(_ action: FileAction) -> Bool {
        !paths.isEmpty && rows.count == paths.count && WorkspaceFileActionTargets.paths(for: action, files: files, selection: paths) == paths
    }
}

@MainActor
struct WorkspaceContextMenu {
    struct Command {
        let action: FileAction
        let paths: Set<String>
        let generation: UUID
    }

    let paths: Set<String>
    let files: [GitFile]
    let repository: GitRepository?
    let isBusy: Bool
    let generation: UUID
    var recreatableConflicts: Set<String> = []
    var directories: Set<String> = []
    var readOnlyPaths: Set<String> = []
    var allowsCleanHistory = false

    func make(target: NSObject, selector: Selector) -> NSMenu {
        // attributesOfItem also succeeds for a broken symlink, whose link
        // itself can still be renamed/trashed/deleted.
        let existing = Set(paths.filter { path in
            guard let repository else { return false }
            return (try? FileManager.default.attributesOfItem(atPath: repository.url.appendingPathComponent(path).path)) != nil
        })
        let eligibility = WorkspaceContextEligibility(paths: paths, files: files, existing: existing,
            recreatableConflicts: recreatableConflicts)
        let containsDirectory = !directories.isDisjoint(with: paths)
        let isWritable = readOnlyPaths.isDisjoint(with: paths)
        let enabled = !isBusy && repository != nil

        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ key: String, _ action: FileAction, allowed: Bool = true) -> NSMenuItem {
            let entry = NSMenuItem(title: fileContextText(key), action: selector, keyEquivalent: "")
            entry.target = target
            entry.isEnabled = enabled && allowed
            entry.representedObject = Command(action: action, paths: paths, generation: generation)
            return entry
        }

        menu.addItem(item("compare", .compare, allowed: paths.count == 1 && !containsDirectory && isWritable))
        if eligibility.canResolveConflicts && !containsDirectory && isWritable {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            submenu.addItem(item("resolveOurs", .resolveOurs))
            submenu.addItem(item("resolveTheirs", .resolveTheirs))
            submenu.addItem(item("resolveBoth", .resolveBoth))
            let entry = NSMenuItem(title: fileContextText("resolveConflict"), action: nil, keyEquivalent: "")
            entry.submenu = submenu
            menu.addItem(entry)
        }
        if eligibility.canRecreateConflict && isWritable { menu.addItem(item("recreateConflict", .recreateConflict)) }
        menu.addItem(item("history", .history,
            allowed: !containsDirectory && isWritable && eligibility.canHistory(allowCleanFile: allowsCleanHistory)))
        menu.addItem(.separator())
        menu.addItem(item("stage", .stage, allowed: eligibility.canGit(.stage)))
        menu.addItem(item("unstage", .unstage, allowed: eligibility.canGit(.unstage)))
        menu.addItem(item("discard", .discard, allowed: eligibility.canGit(.discard)))
        menu.addItem(.separator())
        menu.addItem(item("rename", .rename, allowed: paths.count == 1 && eligibility.allExisting && isWritable))
        menu.addItem(item("ignore", .ignore, allowed: eligibility.canIgnore))
        menu.addItem(item("trash", .trash, allowed: eligibility.allExisting && isWritable))
        menu.addItem(.separator())
        menu.addItem(item("copyPath", .copyPath))
        menu.addItem(.separator())
        menu.addItem(item("open", .open, allowed: eligibility.allExisting))
        menu.addItem(item("reveal", .reveal))
        return menu
    }
}
