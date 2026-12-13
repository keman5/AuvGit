import AppKit
import SwiftUI
import GitCore

extension NativeBranchTable.Coordinator {
        struct MenuAction {
            let repositoryPath: String?
            let repositoryIdentity: ObjectIdentifier?
            let row: NativeBranchTable.Row
            let action: SidebarAction?
            let renameStash: Bool
            var stash: GitStash? = nil
            var stashes: [GitStash] = []
            var copyNames: [String]? = nil
        }
        func permits(_ action: SidebarAction, row: NativeBranchTable.Row) -> Bool {
            if action == .copy || action == .stashShow || action == .history { return true }
            guard !parent.isBusy else { return false }
            let remote = row.id.hasPrefix("remote:")
            let branch = parent.branches.first { $0.name == row.target && $0.isRemote == remote }
            switch action {
            case .fetchRemoteBranches: return row.remoteRoot != nil
            case .pullRemote:
                guard let remote = row.remoteRoot,
                      let current = parent.branches.first(where: { !$0.isRemote && $0.isCurrent }),
                      let upstream = current.upstream else { return false }
                return upstream.hasPrefix(remote + "/") || upstream.hasPrefix("refs/remotes/" + remote + "/")
            case .createBranchFromLocal: return !remote && branch != nil
            case .checkout: return !remote && branch?.isCurrent == false
            case .delete: return !remote && branch?.isCurrent == false
            case .deleteRemote: return remote && branch != nil
            case .merge: return parent.branches.contains { !$0.isRemote && $0.isCurrent } && (remote || branch?.isCurrent == false)
            case .stopTracking:
                return remote ? parent.branches.contains { !$0.isRemote && ($0.upstream == row.target || $0.upstream == "refs/remotes/" + row.target) } : branch?.upstream != nil
            case .setTracking: return !remote && parent.branches.contains(where: \.isRemote)
            default: return true
            }
        }
        func menu(row: Int) -> NSMenu? {
            guard rows.indices.contains(row), !rows[row].isGroup || rows[row].remoteRoot != nil else { return nil }
            let value = rows[row]; let target = value.target
            let menu = NSMenu(); menu.autoenablesItems = false
            let actionRows = (table?.selectedRowIndexes ?? []).rowsForAction(at: row)
            let selectedRows = actionRows.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
            let selectedStashes = selectedRows.filter { $0.id.hasPrefix("stash:") }.compactMap { row in
                parent.stashes.first { $0.ref == row.target }
            }
            let stash = value.id.hasPrefix("stash:") ? parent.stashes.first { $0.ref == target } : nil
            func add(_ title: String, _ action: SidebarAction?, enabled: Bool = true, rename: Bool = false, copyNames: [String]? = nil) {
                let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
                item.target = self; item.isEnabled = enabled && (action.map { permits($0, row: value) } ?? !parent.isBusy)
                item.representedObject = MenuAction(repositoryPath: parent.repositoryPath, repositoryIdentity: parent.repositoryIdentity,
                    row: value, action: action, renameStash: rename, stash: stash, stashes: action == .stashDrop ? selectedStashes : [], copyNames: copyNames)
                menu.addItem(item)
            }
            if value.remoteRoot == nil, selectedRows.count > 1 {
                add(interactionText("Copy Name"), .copy, copyNames: names(in: selectedRows))
                guard value.id.hasPrefix("stash:") else { return menu }
                menu.addItem(.separator())
            }
            if value.remoteRoot != nil {
                add(sidebarRefinementText("Fetch…"), .fetchRemoteBranches)
                add(sidebarRefinementText("Pull…"), .pullRemote)
                menu.addItem(.separator())
                add(interactionText("Copy Name"), .copy)
            } else if value.id.hasPrefix("stash:") {
                add(interactionText("Show Changes"), .stashShow)
                add(interactionText("Apply Stash…"), .stashApply, enabled: !parent.isBusy)
                add(shortcutText("Rename Stash"), nil, enabled: !parent.isBusy, rename: true)
                add(selectedStashes.count > 1 ? interactionText("Drop %@ Stashes…", String(selectedStashes.count)) : interactionText("Drop Stash…"), .stashDrop, enabled: !parent.isBusy)
            } else {
                let remote = value.id.hasPrefix("remote:")
                if !remote { add(interactionText("Check Out…"), .checkout, enabled: !parent.isBusy) }
                if !remote { add(sidebarRefinementText("Create Branch from This Branch…"), .createBranchFromLocal) }
                if remote { add(sidebarRefinementText("Create Local Branch…"), .createLocalBranch, enabled: !parent.isBusy) }
                if remote || !value.current { add(sidebarRefinementText("Merge into Current Branch"), .merge, enabled: !parent.isBusy) }
                let tracked = remote ? parent.branches.contains { !$0.isRemote && ($0.upstream == target || $0.upstream == "refs/remotes/" + target) } : value.upstream != nil
                if tracked { add(sidebarRefinementText("Stop Tracking Remote Branch"), .stopTracking, enabled: !parent.isBusy) }
                if !remote {
                    add(sidebarRefinementText("Set Tracking Branch…"), .setTracking, enabled: !parent.isBusy)
                    menu.addItem(.separator())
                    add(interactionText("Rename Branch…"), .rename, enabled: !parent.isBusy)
                    add(interactionText("Delete Branch…"), .delete, enabled: !parent.isBusy && !value.current)
                } else {
                    menu.addItem(.separator())
                    add(sidebarRefinementText("Delete Remote Branch…"), .deleteRemote)
                }
                menu.addItem(.separator()); add(interactionText("Copy Name"), .copy)
            }
            return menu
        }
        func copySelectedNames() {
            guard let table else { return }
            let selectedRows = table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
            copy(names(in: selectedRows))
        }
        func names(in rows: [NativeBranchTable.Row]) -> [String] {
            rows.compactMap { row in
                guard !row.isGroup else { return nil }
                return row.id.hasPrefix("stash:") ? row.title : row.target
            }
        }
        func copy(_ names: [String]) {
            pasteboard.clearContents()
            pasteboard.setString(names.joined(separator: "\n"), forType: .string)
        }
        @objc func performMenuAction(_ item: NSMenuItem) {
            guard item.isEnabled, let payload = item.representedObject as? MenuAction,
                  payload.repositoryPath == parent.repositoryPath, payload.repositoryIdentity == parent.repositoryIdentity,
                  let value = rows.first(where: { $0.id == payload.row.id }) else { return }
            if payload.renameStash || payload.action == .stashApply || payload.action == .stashShow || payload.action == .stashDrop {
                guard let stash = payload.stash, parent.stashes.contains(where: { $0.ref == stash.ref && $0.hash == stash.hash }) else { return }
                if payload.renameStash || payload.action == .stashApply {
                    guard !parent.isBusy else { return }
                    if payload.renameStash { parent.onRenameStash(stash) }
                    else { parent.onApplyStash(stash, true) }
                    return
                }
            }
            guard let action = payload.action else { return }
            guard permits(action, row: value) else { return }
            if let copyNames = payload.copyNames {
                copy(copyNames)
                return
            }
            if let remote = value.remoteRoot {
                parent.onAction(action, remote)
                return
            }
            if action == .stashDrop, let onDropStashes = parent.onDropStashes {
                guard !payload.stashes.isEmpty, payload.stashes.allSatisfy({ selected in
                    parent.stashes.contains { $0.ref == selected.ref && $0.hash == selected.hash }
                }) else { return }
                onDropStashes(payload.stashes)
                return
            }
            let remote = value.id.hasPrefix("remote:")
            let target = action == .history || action == .merge ? (remote ? "refs/remotes/" : "refs/heads/") + value.target
                : (action == .stopTracking || action == .deleteRemote) && remote ? "refs/remotes/" + value.target : value.target
            parent.onAction(action, target)
        }
}
