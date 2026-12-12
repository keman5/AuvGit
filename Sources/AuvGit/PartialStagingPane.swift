import SwiftUI
import GitCore

struct PartialStagingPane: View {
    @ObservedObject var session: FileCompareSession
    var changeNavigation = 0
    @State private var selectedHunk = 0
    @State private var selected: Set<Int> = []
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if session.isDirty { FloatingNotice(message: compareText("Save drafts before partial staging"), guidance: noticeText("The patch represents saved files. Save your draft first, then select the lines to stage. Saving updates the working file; staging updates the index.")) }
                if let reason = session.partial?.unavailableReason { FloatingNotice(message: compareText(reason), guidance: noticeText("Partial staging is unavailable for this file. Review it in an external editor, then use Stage File only if you intend to include the entire file. For large generated files, consider adding their repository-relative paths to .gitignore before staging."), command: "git diff --stat") }
                Picker(compareText("Changes"), selection: $session.unstagePartial) {
                    Text(compareText("Unstaged")).tag(false)
                    Text(compareText("Staged")).tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 220)
                Spacer(minLength: 8)
                Button(compareText(session.unstagePartial ? "Unstage Selected Lines" : "Stage Selected Lines")) { Task { if await session.applySelection(selected) { selected = [] } } }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty || session.isBusy || session.isDirty || session.partial?.unavailableReason != nil)
                // stage() saves a dirty worktree draft first, so this stays
                // enabled while dirty; conflict resolution is explicit.
                Button(compareText(session.unstagePartial ? "Unstage File" : session.snapshot?.isConflict == true ? "Save & Mark Resolved" : "Stage File")) { Task { if session.unstagePartial { await session.unstageFile() } else { await session.stage(resolve: session.snapshot?.isConflict == true) } } }.disabled(session.isBusy || (session.unstagePartial && session.isDirty))
            }.controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8).background(.bar)
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(session.partial?.hunks ?? []) { hunk in
                        HStack(spacing: 8) {
                            Text(hunk.header).font(.system(.caption, design: .monospaced))
                            Spacer()
                            Button(compareText(session.unstagePartial ? "Unstage Hunk" : "Stage Hunk")) { Task { if await session.applySelection(Set(hunk.lines.filter(\.isChange).map(\.id))) { selected = [] } } }
                                .disabled(session.isBusy || session.isDirty || session.partial?.unavailableReason != nil)
                        }.controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8).background(Color.accentColor.opacity(0.1)).id(hunk.id).onTapGesture { selectedHunk = hunk.id; publishChangeTargets() }
                        ForEach(hunk.lines) { line in
                            HStack(spacing: 8) {
                                if line.isChange { Toggle("", isOn: Binding(get: { selected.contains(line.id) }, set: { if $0 { selected.insert(line.id) } else { selected.remove(line.id) } })).labelsHidden().toggleStyle(.checkbox) }
                                else { Color.clear.frame(width: 16) }
                                Text(line.text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                                Spacer(minLength: 0)
                            }.padding(.horizontal, 12).padding(.vertical, 2).background(line.text.hasPrefix("+") ? Color.green.opacity(0.1) : line.text.hasPrefix("-") ? Color.red.opacity(0.1) : Color.clear).simultaneousGesture(TapGesture().onEnded { selectedHunk = hunk.id; publishChangeTargets() })
                        }
                    }
                }
            }
            .onChange(of: changeNavigation) { old, new in
                let targets = ComparisonChangeTargets(count: session.partial?.hunks.count ?? 0, selected: selectedHunk)
                if let index = targets.target(forward: new > old) { selectedHunk = index; proxy.scrollTo(index, anchor: .top) }
                publishChangeTargets()
            }
            }
        }.onAppear { publishChangeTargets() }.onChange(of: session.partial?.hunks.count) { _, _ in selectedHunk = 0; publishChangeTargets() }.onChange(of: session.partial?.file.index.data) { _, _ in selected = []; selectedHunk = 0; publishChangeTargets() }.onChange(of: session.partial?.file.worktree.data) { _, _ in selected = []; selectedHunk = 0; publishChangeTargets() }.onChange(of: session.unstagePartial) { _, _ in selected = []; Task { await session.reloadPatch() } }
    }
    private func publishChangeTargets() { session.editingCommands.updateChangeTargets(ComparisonChangeTargets(count: session.partial?.hunks.count ?? 0, selected: selectedHunk)) }
}
