import SwiftUI
import GitCore
import AuvGitLocalization

struct HistoricalRecordsView: View {
    let text: String
    let repository: GitRepository?
    @State private var selected: Set<Int> = []
    @State private var error = ""
    var body: some View {
        VStack {
            List(selection: $selected) {
                ForEach(Array(text.split(separator: "\n").enumerated()), id: \.offset) { index, line in
                    Text(String(line)).font(.system(size: 12, design: .monospaced)).tag(index)
                }
            }.contextMenu(forSelectionType: Int.self) { rows in
                let lines = text.split(separator: "\n").map(String.init)
                let chosen = rows.sorted().compactMap { lines.indices.contains($0) ? lines[$0] : nil }
                if chosen.count == 1, let line = chosen.first { Button(workflowText("Open commit")) { open(line) } }
                if !chosen.isEmpty { Button(workflowText("Copy record")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(chosen.joined(separator: "\n"), forType: .string) } }
            } primaryAction: { rows in
                let lines = text.split(separator: "\n").map(String.init)
                if let row = rows.sorted().first, lines.indices.contains(row) { open(lines[row]) }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
        }
    }
    private func open(_ line: String) {
        guard let repository, let word = line.split(separator: " ").first else { return }
        let revision = String(word).trimmingCharacters(in: CharacterSet(charactersIn: "^"))
        Task { do { let hash = try await repository.workflowRevision(revision); if let commit = try await repository.log(limit: 1, ref: hash).first { CommitDetailPresenter.show(commit: commit, repository: repository) } } catch { self.error = OperationFailure.message(error) } }
    }
}
