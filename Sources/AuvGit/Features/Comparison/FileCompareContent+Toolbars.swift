import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

extension FileCompareContent {
    var controls: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                primaryToolbar
                ScrollView(.horizontal) { primaryToolbar.fixedSize(horizontal: true, vertical: false) }
                    .scrollIndicators(.hidden)
            }.frame(height: 32)
            if session.snapshot?.isConflict == true {
                Divider()
                ViewThatFits(in: .horizontal) {
                    conflictToolbar
                    ScrollView(.horizontal) { conflictToolbar.fixedSize(horizontal: true, vertical: false) }
                        .scrollIndicators(.hidden)
                }.frame(height: 32)
            }
        }.controlSize(.small).auvGitChrome()
    }
    var primaryToolbar: some View {
        HStack(spacing: 6) {
            comparisonToolbar
            if let error = session.error { FloatingNotice(message: error, guidance: noticeText("Review the file and reload the comparison before trying again. Save any draft you want to keep before reloading. The message remains available here until the next operation.")) }
            HStack(spacing: 6) {
                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(session.repository.url.appendingPathComponent(session.path).path, forType: .string) } label: { ComparisonToolbarIcon(name: "doc.on.doc") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(designCompareText("Copy path")).accessibilityLabel(designCompareText("Copy path"))
                if session.isDirty { Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.orange).help(compareText("Unsaved changes")).accessibilityLabel(compareText("Unsaved changes")) }
                Button { if session.isDirty { confirmReload = true } else { Task { await session.reload() } } } label: { ComparisonToolbarIcon(name: "arrow.clockwise") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .disabled(session.isBusy).help(compareText("Reload")).accessibilityLabel(compareText("Reload"))
                Button { editingCommands.undo() } label: { ComparisonToolbarIcon(name: "arrow.uturn.backward") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(designCompareText("Undo")).accessibilityLabel(designCompareText("Undo"))
                    .disabled(session.isBusy || layout == "patch" || !editingCommands.canUndo)
                Button { editingCommands.redo() } label: { ComparisonToolbarIcon(name: "arrow.uturn.forward") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(designCompareText("Redo")).accessibilityLabel(designCompareText("Redo"))
                    .disabled(session.isBusy || layout == "patch" || !editingCommands.canRedo)
                Menu {
                    if let snapshot = session.snapshot {
                        if session.isHistorical { versionButton(session.historySourceTitle, snapshot.head); versionButton(session.historyRevisionTitle, snapshot.worktree) }
                        else if snapshot.isConflict { versionButton("Ours", snapshot.ours); versionButton("Theirs", snapshot.theirs); versionButton("Base", snapshot.base) }
                        else { versionButton("HEAD", snapshot.head); versionButton("Index", snapshot.index) }
                    }
                } label: { ComparisonToolbarIcon(name: "doc.badge.arrow.up") }.buttonStyle(ComparisonToolbarButtonStyle()).menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().frame(width: 22, height: 24)
                    .help(compareText("Use Version")).accessibilityLabel(compareText("Use Version"))
                    .disabled(!session.canEdit || session.isBusy || layout == "patch")
                if let snapshot = session.snapshot {
                    ExternalComparisonButton(snapshot: snapshot, iconOnly: true, resultText: session.draft, resultEncoding: session.preferredEncoding, onResult: { session.pendingExternalResult = $0 })
                        .font(.system(size: 11)).fixedSize()
                }
                ComparisonExtrasMenu(session: session).frame(height: 24)
                ComparisonParityMenu(session: session)
                if session.preparingForceCompare { Button(comparisonParityText("cancelForce")) { session.cancelForceCompare() } }
                Button { Task { await session.save() } } label: { ComparisonToolbarIcon(name: "square.and.arrow.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .configuredShortcut(.compareSave, using: shortcuts).help(compareText("Save")).accessibilityLabel(compareText("Save"))
                    .fixedSize().layoutPriority(1).disabled(!session.isDirty || session.isBusy)
                if session.snapshot?.isConflict != true {
                    Button { Task { await session.stage(resolve: false) } } label: { ComparisonToolbarIcon(name: "tray.and.arrow.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                        .help(compareText("Save & Stage")).accessibilityLabel(compareText("Save & Stage"))
                        .foregroundStyle(Color.accentColor).fixedSize().layoutPriority(1).disabled(session.isBusy || !session.canEdit)
                }
            }.fixedSize()
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22)).font(.system(size: 11)).padding(.horizontal, 12).frame(height: 32)
    }
    var comparisonToolbar: some View {
        HStack(spacing: 6) {
            Picker(compareText("Layout"), selection: $layout) {
                Text(compareText("Automatic")).tag("automatic")
                Text(compareText("Two Columns")).tag("two")
                Text(compareText("Three Columns")).tag("three")
                if !session.isHistorical { Text(compareText("Patch")).tag("patch") }
            }.auvGitCompactPicker(maxWidth: 155).labelsHidden().frame(height: 24).accessibilityLabel(compareText("Layout"))
            if resolvedLayout == "two" && !session.isHistorical && session.snapshot?.isConflict != true {
                Picker(compareText("Baseline"), selection: $baseline) { Text("HEAD").tag("head"); Text(compareText("Index")).tag("index") }.auvGitCompactPicker(maxWidth: 155).labelsHidden().frame(height: 24).accessibilityLabel(compareText("Baseline"))
            }
            Button { showSearch.toggle() } label: { ComparisonToolbarIcon(name: "magnifyingglass") }.buttonStyle(ComparisonToolbarButtonStyle())
                .help(comparisonSearchText("Search and replace")).accessibilityLabel(comparisonSearchText("Search and replace"))
                .auvGitPopover(isPresented: Binding(get: { showSearch && supportsNativeComparison }, set: { showSearch = $0 }), arrowEdge: .bottom) {
                    ComparisonSearchPopover(options: $searchOptions, replacement: $replacement, matchCount: editingCommands.searchTotal, matchIndex: editingCommands.searchCurrent,
                        canReplace: session.canEdit(session.activePaneID) && !session.isBusy && layout != "patch", onNavigate: { forward in
                            compact = false
                            if session.activePaneID == "base" { baseNavigation += forward ? 1 : -1 }
                            else { navigation += forward ? 1 : -1 }
                        }, onReplace: { all in
                            compact = false
                            replacementError = editingCommands.replaceSearch(options: searchOptions, replacement: replacement, all: all)
                        }, error: searchError, onClose: {
                            showSearch = false
                            DispatchQueue.main.async { editingCommands.focusEditor() }
                        })
                }.disabled(session.snapshot == nil || !supportsTextComparison)
            Button { compact.toggle() } label: { ComparisonToolbarIcon(name: "line.3.horizontal.decrease") }.buttonStyle(ComparisonToolbarButtonStyle())
                .help(comparisonSearchText("Compact differences")).accessibilityLabel(comparisonSearchText("Compact differences"))
                .foregroundStyle(compact ? Color.accentColor : Color.primary)
                .disabled(layout == "patch" || !supportsTextComparison)
            HStack(spacing: 2) {
                Button { _ = requestChange(forward: false) } label: { ComparisonToolbarIcon(name: "arrow.up") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(compareText("Previous change")).accessibilityLabel(compareText("Previous change")).disabled(!supportsTextComparison || session.isBusy || !primaryEditingCommands.canNavigatePreviousChange)
                Button { _ = requestChange(forward: true) } label: { ComparisonToolbarIcon(name: "arrow.down") }.buttonStyle(ComparisonToolbarButtonStyle())
                    .help(compareText("Next change")).accessibilityLabel(compareText("Next change")).disabled(!supportsTextComparison || session.isBusy || !primaryEditingCommands.canNavigateNextChange)
            }
            CompareDisplayButton(title: designCompareText("Sync"), symbol: "link", enabled: $synchronize)
            CompareDisplayButton(title: designCompareText("Wrap"), symbol: "text.alignleft", enabled: $wrapLines)
            CompareDisplayButton(title: designCompareText("Lines"), symbol: "list.number", enabled: $showNumbers)
            Spacer(minLength: 0)
            if session.snapshot?.isConflict != true && !session.isHistorical {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                    .help(designCompareText("HEAD ← Index ← Working Tree"))
                    .accessibilityLabel(designCompareText("HEAD ← Index ← Working Tree"))
            }
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22)).frame(height: 32)
    }
    var conflictToolbar: some View {
        HStack(spacing: 8) {
            ConflictResolverToolbar(state: resolver, blocks: ConflictDraft.blocks(in: session.draft), enabled: session.canEdit && !session.isBusy && layout != "patch", malformed: ConflictDraft.blocks(in: session.draft).isEmpty && ConflictDraft.hasConflictMarkers(in: session.draft))
            Picker(resolverText("Resolver layout"), selection: $conflictLayout) {
                Text(resolverText("Ours + Result")).tag("left")
                Text(resolverText("All three")).tag("all")
                Text(resolverText("Result + Theirs")).tag("right")
                Text(comparisonParityText("mergeBelow")).tag("below")
            }.auvGitCompactPicker(maxWidth: 155).labelsHidden().frame(height: 24).accessibilityLabel(resolverText("Resolver layout"))
            Button(comparisonParityText("compareBase")) { if let snapshot = session.snapshot { BaseComparisonPresenter.show(snapshot: snapshot, path: session.path) } }
            Button(compareText("Auto Merge")) { if session.isDirty { confirmMerge = true } else { Task { await session.autoMerge() } } }
                .fixedSize().disabled(session.isBusy)
            Button { showConflictHelp.toggle() } label: { ComparisonToolbarIcon(name: "info.circle") }.buttonStyle(ComparisonToolbarButtonStyle())
                .foregroundStyle(.secondary)
                .help(compareText("Conflict: edit the result, save, then mark resolved")).accessibilityLabel(compareText("Conflict: edit the result, save, then mark resolved"))
                .auvGitPopover(isPresented: $showConflictHelp, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(compareText("Conflict: edit the result, save, then mark resolved")).fontWeight(.semibold)
                        Text(resolverText("Ours = Stage 2; Theirs = Stage 3. During rebase, Ours is the upstream side."))
                        Text(compareText("Choices change the draft only. Save, then mark resolved to stage it."))
                    }.font(.callout).padding(16).frame(width: 340)
                }
        }.buttonStyle(ToolbarRowButtonStyle(minimumWidth: 22)).font(.system(size: 11)).padding(.horizontal, 12).frame(height: 32)
    }
    func versionButton(_ name: String, _ version: FileRevisionContent?) -> some View {
        Button(compareText(name)) {
            let revision = session.preferredEncoding.flatMap { version?.reinterpreting(as: $0) } ?? version
            if let text = revision?.text {
                if session.isDirty("worktree") { pendingVersion = text; confirmVersion = true } else { session.edit("worktree", text: text) }
            }
        }.disabled((session.preferredEncoding.flatMap { version?.reinterpreting(as: $0) } ?? version)?.text == nil)
    }
    func column(_ id: String, _ name: String, _ revision: FileRevisionContent?, editable: Bool = true) -> ComparisonEditorColumn {
        let revision = session.preferredEncoding.flatMap { encoding in revision?.reinterpreting(as: encoding) } ?? revision
        let keepsTextSurface = editable && session.canEdit(id)
        let message = revision?.text != nil || keepsTextSurface ? nil : (revision?.unavailableReason.map { compareText($0) } ?? (revision?.exists == true ? nil : compareText("File does not exist in this version")))
        let canEdit = editable && session.canEdit(id)
        let formatSource = id == "worktree" ? session.mergeResultTextSource ?? revision : revision
        return ComparisonEditorColumn(id: id, title: URL(fileURLWithPath: session.path).lastPathComponent + " — " + compareText(name), text: editable ? session.text(in: id) : (revision?.text ?? ""), isEditable: canEdit && !session.isBusy, message: message, detail: session.isDirty(id) ? compareText("Unsaved changes") : canEdit ? compareText("Editable Copy") : revision?.objectID.map { String($0.prefix(8)) } ?? designCompareText("Read-only"), preservesUndo: canEdit, lineEnding: formatSource?.data.map { ComparisonTextDecoder.format(of: $0, encoding: session.preferredEncoding).lineEnding } ?? .lf)
    }
    var columns: [ComparisonEditorColumn] {
        guard let snapshot = session.snapshot else { return [] }
        if session.isHistorical {
            let sources = [column("head", session.historySourceTitle, snapshot.head), column("worktree", session.historyRevisionTitle, snapshot.worktree)]
            return resolvedLayout == "three" ? sources + [column("current", "Working Tree", session.historicalWorktree)] : sources
        }
        if snapshot.isConflict {
            let left = column("ours", "Ours (Stage 2)", snapshot.ours)
            let result = column("worktree", session.canEdit ? "Merge Result (Editable)" : "Merge Result (Read-only)", session.savedWorktree, editable: true)
            let right = column("theirs", "Theirs (Stage 3)", snapshot.theirs)
            if conflictLayout == "left" { return [left, result] }
            if conflictLayout == "right" { return [result, right] }
            return [left, result, right]
        }
        let title = session.canEdit ? "Working Tree (Editable)" : "Working Tree (Read-only)"
        let working = column("worktree", title, session.savedWorktree, editable: true)
        if resolvedLayout == "two" {
            let useHead = editorLayout == "automatic" ? snapshot.presentation.leftRevision == .head : baseline == "head"
            return [useHead ? column("head", "HEAD", snapshot.head) : column("index", "Index", snapshot.index), working]
        }
        return [column("head", "HEAD", snapshot.head), column("index", "Index", snapshot.index), working]
    }
}
