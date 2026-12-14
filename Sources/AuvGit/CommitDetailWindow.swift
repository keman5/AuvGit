import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

@MainActor
enum CommitDetailPresenter {
    private static var controllers: [UUID: CommitDetailWindowController] = [:]
    static func show(commit: GitCommit, repository: GitRepository) {
        let id = UUID()
        let controller = CommitDetailWindowController(commit: commit, repository: repository) {
            controllers.removeValue(forKey: id)
        }
        controllers[id] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class CommitDetailWindowController: NSWindowController, NSWindowDelegate {
    private let onClose: () -> Void
    init(commit: GitCommit, repository: GitRepository, onClose: @escaping () -> Void) {
        self.onClose = onClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = commit.shortHash + " — " + commit.subject
        window.minSize = NSSize(width: 700, height: 480)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CommitDetailView(commit: commit, repository: repository).nativeFocusRoot().background(WindowFrameStyle()))
        WindowFrameAppearance.clip(window)
        super.init(window: window)
        window.delegate = self
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func windowWillClose(_ notification: Notification) { onClose() }
}

private struct CommitDetailView: View {
    @SettingsValue(SettingsKeys.preferencesDateStyle) private var dateStyle
    let commit: GitCommit
    let repository: GitRepository
    @SettingsValue(SettingsKeys.languagePreference) private var language
    @State private var files: [GitCommitFile] = []
    @State private var selection: String?
    @State private var rangeSelection = ListSelectionState<String>()
    @State private var diff = ""
    @State private var loadingFiles = true
    @State private var loadingDiff = false
    @State private var filesError: String?
    @State private var diffError: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(commit.subject).font(.system(size: 13, weight: .semibold)).lineLimit(1).help(commit.subject)
                    Spacer()
                    Button(historyActionText("copyHash")) { copy(commit.hash) }
                    Button(historyActionText("copyMessage")) { copy(commit.body.isEmpty ? commit.subject : commit.body) }
                }
                Label(commit.hash, systemImage: "number").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                HStack(spacing: 8) {
                    Label(commit.author, systemImage: "person.crop.circle").lineLimit(1).textSelection(.enabled)
                    Spacer()
                    Text(preferencesDate(commit.date, style: dateStyle)).foregroundStyle(.secondary)
                }.font(.caption)
                if !messageBody.isEmpty { CommitMessageBody(text: messageBody) }
            }.controlSize(.small).padding(12).auvGitChrome()
            Divider()
            AuvGitSplit(surface: AuvGitStyle.canvas) {
                VStack(alignment: .leading, spacing: 0) {
                    AuvGitPaneHeader(title: historyActionText("files"), systemImage: "doc.on.doc", count: files.count)
                    if loadingFiles { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else if let filesError { Text(filesError).foregroundStyle(.red).textSelection(.enabled).padding() }
                    else if files.isEmpty { AuvGitEmptyState(title: historyActionText("noFiles"), systemImage: "doc.on.doc") }
                    else {
                        List(files, selection: ListSelectionState.binding($rangeSelection, primary: $selection, orderedIDs: files.map(\.path))) { file in
                            HStack(spacing: 8) {
                                Text(file.status).font(.system(.caption, design: .monospaced))
                                Text(file.logFileName).font(.system(size: 12)).lineLimit(2).truncationMode(.middle)
                                    .help(file.logFileName)
                            }.tag(file.path).help(file.logPathHelp)
                        }.listStyle(.plain).scrollContentBackground(.hidden)
                    }
                }.frame(minWidth: 180, idealWidth: 210, maxWidth: 260)
            } second: {
                VStack(spacing: 0) {
                    if let diffError { Text(diffError).foregroundStyle(.red).textSelection(.enabled).padding() }
                    DiffPane(text: diff, title: selection ?? historyActionText("show"), isLoading: loadingDiff)
                }.frame(minWidth: 420)
            }
        }.background(AuvGitStyle.canvas).environment(\.locale, L10n.locale).id(language)
            .task {
                loadingFiles = true
                do {
                    let result = try await repository.commitFiles(hash: commit.hash)
                    guard !Task.isCancelled else { return }
                    files = result; selection = result.first?.path; filesError = nil
                } catch { if !Task.isCancelled { filesError = OperationFailure.message(error, repository: repository.url) } }
                loadingFiles = false
            }
            .task(id: selection) {
                diff = ""; diffError = nil; loadingDiff = false
                guard let path = selection else { return }
                loadingDiff = true
                do {
                    let result = try await repository.diff(target: .commit(hash: commit.hash, path: path))
                    guard !Task.isCancelled, selection == path else { return }
                    diff = result
                } catch {
                    guard !Task.isCancelled, selection == path else { return }
                    diffError = OperationFailure.message(error, repository: repository.url)
                }
                loadingDiff = false
            }
    }
    private var messageBody: String {
        let message = commit.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if message == commit.subject { return "" }
        if message.hasPrefix(commit.subject + "\n") {
            return String(message.dropFirst(commit.subject.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message
    }
    private func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
}

private struct CommitMessageBody: View {
    let text: String
    @State private var contentHeight: CGFloat = 16
    var body: some View {
        ScrollView {
            Text(text).font(.system(size: 12)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: CommitMessageHeight.self, value: geometry.size.height)
                })
        }.frame(height: min(100, max(16, contentHeight)))
            .onPreferenceChange(CommitMessageHeight.self) { contentHeight = $0 }
    }
}

private struct CommitMessageHeight: PreferenceKey {
    static let defaultValue: CGFloat = 16
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
