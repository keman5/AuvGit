import SwiftUI
import AppKit
import GitCore

/// What the metadata pane may claim: range files must not be paired with a
/// single commit's line stats, and a comparison shows its range title.
enum LogMetadataPresentation {
    static func showsLineStats(comparisonTitle: String?, isStash: Bool) -> Bool {
        comparisonTitle == nil && !isStash
    }
}

/// Commit identity and change summary sit at the top of the unified file inspector.
struct LogCommitMetadata: View {
    let commit: GitCommit
    let files: [GitCommitFile]
    let lineStats: GitCommitLineStats?
    var comparisonTitle: String? = nil

    private var statusCounts: [(String, Int, Color)] {
        let groups: [(String, Color)] = [("A", .green), ("M", .orange), ("D", .red), ("R", .blue)]
        return groups.compactMap { status, color in
            let count = files.filter { $0.status.hasPrefix(status) }.count
            return count > 0 ? (status, count, color) : nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let comparisonTitle {
                Text(comparisonTitle)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced)).lineLimit(1)
            }
            Text(commit.subject)
                .font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !LogCommitMessage.body(commit).isEmpty {
                Text(LogCommitMessage.body(commit)).font(.system(size: 12)).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                CommitAvatar(email: commit.authorEmail, size: 18)
                Text(commit.author).fontWeight(.medium)
                if !commit.authorEmail.isEmpty {
                    Text("<\(commit.authorEmail)>").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Text(commit.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }.font(.system(size: 11))
            HStack(spacing: 6) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commit.hash, forType: .string)
                } label: {
                    Label(commit.shortHash, systemImage: "doc.on.doc")
                        .font(.system(size: 10, design: .monospaced)).labelStyle(.titleAndIcon)
                        .padding(.horizontal, 7).frame(height: 20)
                        .background(Color.secondary.opacity(0.1), in: Capsule())
                }.buttonStyle(.plain).help(commit.hash).accessibilityLabel(historyActionText("copyHash"))
                if !commit.parents.isEmpty {
                    Text(logText("Parents") + " " + commit.parents.map { String($0.prefix(8)) }.joined(separator: ", "))
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.horizontal, 7).frame(height: 20)
                        .background(AuvGitStyle.controlFill, in: Capsule())
                }
                Spacer(minLength: 4)
                ForEach(Array(statusCounts.enumerated()), id: \.offset) { _, item in
                    let (status, count, color) = item
                    Text("\(status) \(count)").font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(color).padding(.horizontal, 6).frame(height: 18)
                        .background(color.opacity(0.12), in: Capsule())
                }
                Text("\(files.count) \(historyActionText("files"))")
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                if let lineStats {
                    Text("+\(lineStats.additions)").foregroundStyle(.green)
                    Text("−\(lineStats.deletions)").foregroundStyle(.red)
                }
            }
        }
        .font(.system(size: 11)).padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel(logText("Commit"))
    }
}
