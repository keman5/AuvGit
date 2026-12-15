import SwiftUI
import GitCore
import AuvGitLocalization

struct OperationLogView: View {
    @ObservedObject var store: RepositoryStore
    @ObservedObject private var commandRecords: RepositoryCommandRecords
    init(store: RepositoryStore) {
        self.store = store
        commandRecords = store.commandRecords
    }
    @SheetDismiss private var dismiss
    @State private var expanded = Set<UUID>()
    @State private var rowSelection = ListSelectionState<UUID>()
    @State private var activeDetail: UUID?
    @State private var fullSnapshot: OperationLogSnapshot?
    @State private var exportError: String?
    @State private var feedback: String?
    @State private var searchText = ""
    @State private var performing = false
    @State private var outputTask: Task<Void, Never>?
    @State private var outputGeneration = UUID()
    @State private var exportToken: OperationLogExportToken?
    private func text(_ key: String) -> String { L10n.text(key, table: "OperationLog") }
    var body: some View {
        // Take the (cached) log once per render; rows share the ordered ids.
        let allRecords = store.operationLog
        let records = RepositoryCommandRecords.filter(allRecords, query: searchText)
        let orderedIDs = records.map(\.id)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(text("Operation log")).font(.headline)
                Spacer()
                TextField(text("Search operation log"), text: $searchText)
                    .textFieldStyle(.roundedBorder).frame(width: 180)
                if !rowSelection.ids.isEmpty {
                    Button(text("Copy selected")) { copySelected(from: records) }.disabled(performing)
                }
                Button(text("Clear")) {
                    store.clearOperationLog()
                    expanded = []; rowSelection = ListSelectionState(); activeDetail = nil
                }.disabled(allRecords.isEmpty)
                DialogButton(text("Close"), prominent: true, role: .cancel) { dismiss() }
            }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
            if let error = store.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if records.isEmpty { Text(text("No operations recorded")).foregroundStyle(.secondary) }
                    ForEach(records) { record in
                        DisclosureGroup(isExpanded: Binding(get: { expanded.contains(record.id) }, set: { value in
                            if value { expanded.insert(record.id); activeDetail = record.id }
                            else { expanded.remove(record.id) }
                        })) {
                            let available = fullOutputAvailable(record)
                            HStack {
                                Button(text("View full output")) { fullSnapshot = snapshot(record) }.disabled(!available).accessibilityLabel(text("View full output"))
                                Button(text("Copy full output")) { copy(record) }.disabled(!available || performing)
                                Button(text("Export output")) { export(record) }.disabled(!available || performing)
                                if performing { ProgressView().controlSize(.small) }
                            }.controlSize(.small)
                            if store.detailsEvicted(for: record), store.commands(for: record).isEmpty {
                                Text(text("Command details have expired.")).font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                            }
                            OperationLogPreviewView(snapshot: snapshot(record), focused: activeDetail == record.id,
                                onFocus: { activeDetail = record.id }).padding(.top, 8)
                        } label: {
                            rowLabel(record)
                        }.disclosureGroupStyle(OperationLogDisclosureStyle(id: record.id, selection: $rowSelection, orderedIDs: orderedIDs))
                            .accessibilityLabel(record.command.isEmpty ? record.operation : "git " + record.operation)
                        Divider()
                    }
                }
            }
            if let feedback { Text(feedback).foregroundStyle(.secondary) }
            if let exportError { Text(exportError).foregroundStyle(.red).textSelection(.enabled) }
        }.auvGitSheet(item: $fullSnapshot) { snapshot in
            FullOperationLogView(snapshot: snapshot, title: text("Full output (best-effort redaction)"), closeTitle: text("Close")) { fullSnapshot = nil }
        }.buttonBorderShape(.roundedRectangle(radius: 6)).padding(20).frame(width: 760, height: 510)
            .onChange(of: allRecords.map(\.id)) { _, ids in
                // Forget expansion/selection state for evicted records.
                let current = Set(ids)
                expanded.formIntersection(current)
                if let activeDetail, !current.contains(activeDetail) { self.activeDetail = nil }
            }
            .onDisappear {
                outputTask?.cancel(); exportToken?.cancel(); outputGeneration = UUID()
            }
    }

    @ViewBuilder
    private func rowLabel(_ record: GitCommandRecord) -> some View {
        HStack {
            switch record.status {
            case .inProgress:
                ProgressView().controlSize(.small)
            case .cancelled:
                Image(systemName: "minus.circle").foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
            case .expectedNonZeroExit:
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            case .completed:
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            }
            Text(record.date.formatted(Date.FormatStyle(date: .omitted, time: .standard).locale(L10n.locale))).monospacedDigit()
            Text(record.command.isEmpty ? record.operation : "git " + record.operation).fontWeight(.medium)
            Text(statusText(record)).lineLimit(2)
            Spacer()
            if record.inProgress {
                TimelineView(.periodic(from: record.date, by: 1)) { context in
                    Text(String(format: "%.0fs", max(0, context.date.timeIntervalSince(record.date))))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                if let progress = store.visibleProgress {
                    Text(progress.message).lineLimit(1).foregroundStyle(.secondary)
                }
            } else {
                Text(String(format: "%.2fs", record.duration)).foregroundStyle(.secondary)
            }
        }.font(.caption)
    }

    private func statusText(_ record: GitCommandRecord) -> String {
        switch record.status {
        case .inProgress: return text("Running")
        case .cancelled: return text("Cancelled")
        case .completed: return record.output.isEmpty ? text("Completed") : record.output
        case .expectedNonZeroExit: return text("Exit status") + ": \(record.exitCode ?? 0)"
        case .failed:
            return record.error.flatMap(OperationFailure.summary) ?? text("Failed")
        }
    }

    private func fullOutputAvailable(_ record: GitCommandRecord) -> Bool {
        record.fullOutputAvailable && store.commands(for: record).allSatisfy { $0.fullOutputAvailable }
    }
    private func unavailable() {
        exportError = text("Preview truncated at 32K characters. Full output cache has expired.")
    }
    private func snapshot(_ record: GitCommandRecord) -> OperationLogSnapshot {
        snapshot([record] + store.commands(for: record))
    }
    private func snapshot(_ records: [GitCommandRecord]) -> OperationLogSnapshot {
        var snapshot = OperationLogSnapshot(records: records, exitLabel: text("Exit status"),
            expiredMessage: text("Preview truncated at 32K characters. Full output cache has expired."),
            captureLimitMessage: text("Process output exceeded 32 MiB. Complete output was not captured."))
        snapshot.completedLabel = text("Completed")
        snapshot.failedLabel = text("Failed")
        snapshot.cancelledLabel = text("Cancelled")
        snapshot.runningLabel = text("Running")
        snapshot.incompleteMessage = text("Some output is missing or was truncated to fit the size limit.")
        snapshot.locale = L10n.locale
        return snapshot
    }
    private func copySelected(from records: [GitCommandRecord]) {
        let selected = records.filter { rowSelection.ids.contains($0.id) }
        perform(selected.flatMap { [$0] + store.commands(for: $0) }, destination: nil)
    }
    private func copy(_ record: GitCommandRecord) { perform([record] + store.commands(for: record), destination: nil) }
    private func export(_ record: GitCommandRecord) {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "AuvGit-operation.txt"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            perform([record] + store.commands(for: record), destination: url)
        }
    }
    /// Copy/export with supersede protection: starting a new operation
    /// cancels the previous task and its export token, so a stale load can
    /// neither overwrite the destination file nor clobber the clipboard.
    /// Copy also aborts if the clipboard changed while loading.
    private func perform(_ records: [GitCommandRecord], destination: URL?) {
        outputTask?.cancel()
        exportToken?.cancel()
        let token = OperationLogExportToken(); exportToken = token
        let generation = UUID(); outputGeneration = generation
        let captured = snapshot(records)
        let pasteboardCount = NSPasteboard.general.changeCount
        performing = true; feedback = nil
        outputTask = Task { @MainActor in
            defer { if generation == outputGeneration { performing = false } }
            do {
                if let destination {
                    let complete = try await OperationLogContentLoader.shared.export(captured, to: destination, token: token)
                    guard generation == outputGeneration, !token.isCancelled else { return }
                    if complete { exportError = nil; feedback = text("Exported") } else { unavailable() }
                } else {
                    let contents = try await OperationLogContentLoader.shared.load(captured, includePages: false)
                    try Task.checkCancellation()
                    guard generation == outputGeneration, !token.isCancelled else { return }
                    guard contents.complete else { unavailable(); return }
                    guard NSPasteboard.general.changeCount == pasteboardCount else {
                        exportError = text("Clipboard changed while loading; copy cancelled.")
                        return
                    }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(contents.text, forType: .string)
                    exportError = nil; feedback = text("Copied")
                }
            } catch is CancellationError { }
            catch {
                guard generation == outputGeneration else { return }
                exportError = OperationFailure.message(error, repository: store.repositoryURL, recordInLog: false)
            }
        }
    }
}

extension OperationLogSnapshot: Identifiable {
    var id: [UUID] { identity }
}

private struct OperationLogPreviewView: View {
    let snapshot: OperationLogSnapshot
    let focused: Bool
    let onFocus: () -> Void
    @State private var preview: OperationLogPreview?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let preview {
                if preview.truncated {
                    Text(L10n.text(preview.fullOutputAvailable ? "Preview truncated at 32K characters. Full output is available; redaction is best-effort." : "Preview truncated at 32K characters. Full output cache has expired.", table: "OperationLog"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                OperationLogTextView(content: preview.text, focused: focused, onFocus: onFocus)
                    .frame(height: min(240, max(60, CGFloat(preview.text.filter { $0 == "\n" }.count + 1) * 15 + 12)))
            } else { ProgressView().controlSize(.small).frame(height: 60) }
        }.task(id: snapshot.identity) {
            // Bounded synchronous assembly off the loader actor, so previews
            // never queue behind a large load/export.
            let loaded = try? OperationLogContentLoader.makePreview(snapshot)
            guard !Task.isCancelled else { return }
            preview = loaded
        }
    }
}

private struct FullOperationLogView: View {
    let snapshot: OperationLogSnapshot
    let title: String
    let closeTitle: String
    let close: () -> Void
    private enum LoadState { case loading, loaded(OperationLogContent), failed }
    @State private var state: LoadState = .loading
    @State private var page = 0
    @State private var reloadToken = UUID()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text(title).font(.headline); DialogButton(closeTitle, prominent: true, role: .cancel, action: close) }
                .buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
            switch state {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                VStack(spacing: 10) {
                    Text(L10n.text("Could not load the full output.", table: "OperationLog")).foregroundStyle(.red)
                    Button(L10n.text("Retry", table: "OperationLog")) { reloadToken = UUID() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let content):
                if !content.complete {
                    Label(L10n.text("Some output is missing or was truncated to fit the size limit.", table: "OperationLog"),
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.caption)
                }
                if content.pages.count > 1 {
                    HStack {
                        Button { page = max(0, page - 1) } label: { Image(systemName: "chevron.left") }.disabled(page == 0)
                        Text("\(page + 1) / \(content.pages.count)").monospacedDigit()
                        Button { page = min(content.pages.count - 1, page + 1) } label: { Image(systemName: "chevron.right") }.disabled(page == content.pages.count - 1)
                    }
                }
                OperationLogTextView(content: content.pages[min(page, content.pages.count - 1)], focused: false, onFocus: {})
            }
        }.padding(20).frame(width: 900, height: 600)
            .task(id: reloadToken) {
                // The snapshot was captured when the sheet opened; later
                // child commands do not reload or re-page this view.
                state = .loading; page = 0
                do {
                    let loaded = try await OperationLogContentLoader.shared.load(snapshot)
                    guard !Task.isCancelled else { return }
                    state = .loaded(loaded)
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled else { return }
                    state = .failed
                }
            }
    }
}

private struct OperationLogDisclosureStyle: DisclosureGroupStyle {
    let id: UUID
    @Binding var selection: ListSelectionState<UUID>
    let orderedIDs: [UUID]
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let flags = NSEvent.modifierFlags
                selection.click(id, shift: flags.contains(.shift), command: flags.contains(.command), orderedIDs: orderedIDs)
                if !flags.contains(.shift), !flags.contains(.command) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0)).frame(width: 12)
                    configuration.label
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: AuvGitDialogButtonStyle.height).contentShape(Rectangle())
            }.buttonStyle(.plain).background(selection.ids.contains(id) ? Color.accentColor.opacity(0.15) : .clear)
                .accessibilityValue(historyRefinementText(configuration.isExpanded ? "Expanded" : "Collapsed"))
            if configuration.isExpanded { configuration.content.padding(.leading, 18) }
        }
    }
}
