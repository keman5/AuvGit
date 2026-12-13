import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

extension NativeCompactHistoryTable.Coordinator {
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
            guard let commit = parent.commit(at: row) else { return }
            let actionRows = table.selectedRowIndexes.rowsForAction(at: row)
            let isBatch = actionRows.count > 1
            let selected = isBatch ? actionRows.compactMap { parent.commit(at: $0) } : []
            let actions: [HistoryAction] = [.viewLog, .show, .reset, .resetAdvanced, .createBranch, .createTag, .checkout, .rebase, .cherryPick, .revert, .copyHash, .copyMessage, .useCommitMessage]
            for action in actions {
                if [.reset, .copyHash].contains(action) { menu.addItem(.separator()) }
                let title: String
                switch action {
                case .viewLog: title = sidebarRefinementText("viewLog")
                case .show: title = sidebarRefinementText("commitDetails")
                case .rebase: title = designText("Interactive Rebase")
                case .useCommitMessage: title = shortcutText("Use Message for Commit")
                default: title = historyActionText(action.rawValue)
                }
                let item = NSMenuItem(title: title, action: #selector(performAction(_:)), keyEquivalent: "")
                item.target = self
                if let command = ShortcutCommand(rawValue: action.rawValue) {
                    let binding = KeyboardShortcuts.shared.binding(command)
                    if binding.isAssigned {
                        item.keyEquivalent = String(binding.character)
                        item.keyEquivalentModifierMask = binding.eventModifiers
                    }
                }
                let batchText = isBatch ? HistoryBatchCopy.text(action: action, commits: selected) : nil
                item.representedObject = MenuCommand(action: action, commit: commit, scope: menuScope(for: action), batchText: batchText)
                item.isEnabled = (!action.isMutation || !parent.isBusy) && (!isBatch || batchText != nil)
                menu.addItem(item)
            }
            if commit.parents.count > 1, parent.onToggleMerge != nil {
                menu.addItem(.separator())
                let item = NSMenuItem(title: graphFeatureText(parent.collapsedMerges.contains(commit.hash) ? "Expand merge path" : "Collapse merge path"), action: #selector(toggleMerge(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = (commit.hash, menuScope(for: .show))
                menu.addItem(item)
            }
            menu.autoenablesItems = false
        }
        @objc func toggleMerge(_ item: NSMenuItem) {
            guard let (hash, scope) = item.representedObject as? (String, MenuScope), scope == menuScope(for: .show),
                  parent.commits.contains(where: { $0.hash == hash }) else { return }
            parent.onToggleMerge?(hash)
        }
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard parent.onGraphDrop != nil, !parent.isBusy, let commit = parent.commit(at: row) else { return nil }
            let point = (tableView as? CompactHistoryTableView)?.mouseOrigin ?? .zero
            let source: HistoryGraphDragSource
            let graphRow = parent.graph.rows[row - parent.virtualRows.count]
            let widths = HistoryColumnLayout.graphMessageWidths(activeLaneCount: graphRow.laneCount, maximumLaneCount: parent.graph.laneCount,
                maximumGraphWidth: parent.graphWidth, baseMessageWidth: parent.compact ? 220 : parent.messageWidth)
            var badgeX = HistoryColumnLayout.leadingInset + widths.graph + 4
            var hitReference: String?
            for badge in parent.referenceBadges(commit) {
                if point.x >= badgeX && point.x < badgeX + badge.width { hitReference = badge.reference; break }
                badgeX += badge.width + 5
            }
            if point.x < widths.graph + 4, parent.styles.isCurrentCommit(commit.hash) { source = .head }
            else if let ref = hitReference {
                guard !parent.styles.isRemoteReference(ref), !parent.styles.isTagReference(ref), !ref.hasSuffix("~") else { return nil }
                let raw = HistoryGraphStylePlan.canonicalReference(ref).replacingOccurrences(of: "HEAD -> ", with: "")
                source = raw == "HEAD" || parent.styles.isCurrentReference(ref) ? .head : .localBranch(raw.hasPrefix("refs/heads/") ? raw : "refs/heads/" + raw)
            } else {
                let ids = tableView.selectedRowIndexes.rowsForAction(at: row).compactMap { parent.commit(at: $0)?.hash }
                source = .commits(ids)
            }
            let item = NSPasteboardItem()
            guard let data = try? JSONEncoder().encode(HistoryGraphDragPayload(source: source, generation: parent.navigationGeneration)) else { return nil }
            item.setData(data, forType: HistoryGraphDragPayload.pasteboardType)
            return item
        }
        func dropPayload(_ info: NSDraggingInfo, row: Int) -> HistoryGraphDragPayload? {
            guard parent.onGraphDrop != nil, !parent.isBusy, let commit = parent.commit(at: row),
                  let data = info.draggingPasteboard.data(forType: HistoryGraphDragPayload.pasteboardType),
                  let payload = try? JSONDecoder().decode(HistoryGraphDragPayload.self, from: data),
                  payload.generation == parent.navigationGeneration else { return nil }
            if case .commits(let ids) = payload.source, ids.contains(commit.hash) || ids.isEmpty { return nil }
            return payload
        }
        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard dropPayload(info, row: row) != nil else { return [] }
            tableView.setDropRow(row, dropOperation: .on)
            return .move
        }
        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let payload = dropPayload(info, row: row), let commit = parent.commit(at: row), let operation = payload.source.operations.first else { return false }
            parent.onGraphDrop?(HistoryGraphDropRequest(source: payload.source, targetCommitID: commit.hash, operation: operation))
            return true
        }
        func menuScope(for action: HistoryAction) -> MenuScope {
            // Refresh can rebuild history while a reset menu is open. The
            // confirmation still checks the current branch and HEAD before writing.
            let isReset = action == .reset || action == .resetAdvanced
            return MenuScope(repository: parent.repositoryIdentity,
                navigation: isReset && parent.repositoryIdentity != nil ? nil : parent.navigationGeneration)
        }

        @objc func performAction(_ item: NSMenuItem) {
            guard item.isEnabled,
                  let command = item.representedObject as? MenuCommand,
                  command.scope == menuScope(for: command.action),
                  ((command.action == .reset || command.action == .resetAdvanced) && command.scope.repository != nil ||
                   parent.commits.contains(where: { $0.hash == command.commit.hash })),
                  !command.action.isMutation || !parent.isBusy else { return }
            if let batchText = command.batchText {
                pasteboard.clearContents()
                pasteboard.setString(batchText, forType: .string)
                return
            }
            parent.onAction(command.action, command.commit)
        }
}
