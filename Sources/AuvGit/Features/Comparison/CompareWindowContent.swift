import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization

struct CompareWindowContent: View {
    let title: String
    let repository: GitRepository
    let target: DiffTarget?
    let stash: String?
    @SettingsValue(SettingsKeys.languagePreference) private var language
    @State private var ignoreWhitespace = false
    @State private var text = ""
    @State private var preview: FileComparisonSnapshot?
    @State private var error: String?
    @State private var isLoading = true
    @State private var version = UUID()
    private var revisionTitles: (String?, String?) {
        switch target {
        case .commit(let hash, let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            let revision = String(hash.prefix(8))
            return (name + " — " + revision + "~1", name + " — " + revision)
        case .staged(let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return (name + " — HEAD", name + " — " + compareText("Index"))
        case .worktree(let path, _):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return (name + " — " + compareText("Index"), name + " — " + compareText("Working Tree"))
        case .between(let from, let to, _, _): return (from.revisionTitle, to.revisionTitle)
        case nil: return (nil, nil)
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let error { FloatingNotice(message: error, guidance: noticeText("Check that the repository and selected revision are still available, then use Refresh to retry. The command below reports the current repository state without changing files or the index."), command: "git status --short") }
                Text(repository.url.lastPathComponent).foregroundStyle(.secondary); Spacer()
                Toggle(interactionText("Ignore Whitespace"), isOn: $ignoreWhitespace).disabled(stash != nil)
                Button(interactionText("Refresh")) { Task { await reload() } }
            }.font(.caption).padding(10)
            DiffPane(text: text, title: title, isLoading: isLoading, preview: preview, leftRevisionTitle: revisionTitles.0, rightRevisionTitle: revisionTitles.1, standaloneShortcuts: true)
        }.background(ComparisonKeyboardRegion(standalone: true, commands: [.compareReload]) { command in
            guard command == .compareReload, !isLoading else { return false }
            Task { await reload() }; return true
        }).buttonBorderShape(.roundedRectangle(radius: 6)).environment(\.locale, L10n.locale).task { await reload() }
            .onChange(of: ignoreWhitespace) { _, _ in Task { await reload() } }.onDisappear { version = UUID() }
    }
    private func reload() async {
        let token = UUID(); version = token; isLoading = true; error = nil; preview = nil
        do {
            let output: String
            if let stash { output = try await repository.stashDiff(ref: stash) }
            else if let target {
                let result = try await repository.displayDiff(target: target, ignoreWhitespace: ignoreWhitespace)
                guard token == version else { return }
                preview = result.preview
                output = result.text
            }
            else { output = "" }
            guard token == version else { return }; text = output
        } catch { if token == version { self.error = OperationFailure.message(error, repository: repository.url) } }
        if token == version { isLoading = false }
    }
}
