import AppKit
import SwiftUI
import AuvGitLocalization

private func shellToolbarText(_ key: String) -> String { L10n.text(key, table: "ShellToolbar") }

struct ShellToolbarCommand: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let enabled: Bool
    let action: () -> Void
    var help: String? = nil
}

/// NSToolbar owns configuration only; the shell owns every visible control.
@MainActor
final class BorderlessToolbarModel: NSObject, ObservableObject, NSToolbarDelegate {
    private static let previousDefaults = ["pull", "push", "flexibleSpace", "stage", "unstage", "discard", "stash", "applyStash", "flexibleSpace", "refresh", "create", "tools"]
    private static let tahoeDefaults = ["pull", "push", "stage", "unstage", "discard", "stash", "applyStash", "flexibleSpace", "search", "refresh", "create", "tools"]
    static let defaults = ["pull", "push", "flexibleSpace", "stage", "unstage", "discard", "stash", "applyStash", "flexibleSpace", "search", "refresh", "create", "tools"]
    static let commandIDs = ["pull", "push", "stage", "unstage", "discard", "stash", "applyStash", "refresh", "create", "tools", "open", "fetch", "commit", "newBranch", "network", "tags", "search", "language"]
    @Published private(set) var identifiers: [String] = []
    @Published var showsText = true { didSet { toolbar.displayMode = showsText ? .iconAndLabel : .iconOnly; persist() } }
    @Published var commands: [ShellToolbarCommand] = []
    let toolbar = NSToolbar(identifier: "AuvGit.borderlessToolbar.v1")
    init(original: NSToolbar?) {
        super.init()
        toolbar.delegate = self
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        let saved = SettingsStore.shared.value(for: SettingsKeys.windowBorderlessToolbar)
        let seed = original?.items.compactMap { item -> String? in
            if item.itemIdentifier == .space { return "space" }
            if item.itemIdentifier == .flexibleSpace { return "flexibleSpace" }
            let raw = item.itemIdentifier.rawValue
            return Self.commandIDs.first { raw == $0 || raw.hasSuffix("." + $0) || raw.hasSuffix("-" + $0) || raw.hasSuffix("/" + $0) }
        } ?? []
        let stored = saved["items"] as? [String]
        if stored == Self.previousDefaults || stored == Self.previousDefaults + ["search"] || stored == Self.tahoeDefaults {
            identifiers = Self.defaults
            showsText = saved["showsText"] as? Bool ?? true
        } else {
            identifiers = stored ?? (seed.isEmpty ? Self.defaults : seed)
            showsText = saved["showsText"] as? Bool ?? (seed.isEmpty || original?.displayMode == .iconAndLabel)
        }
        synchronize()
    }
    private func identifier(_ value: String) -> NSToolbarItem.Identifier {
        value == "space" ? .space : value == "flexibleSpace" ? .flexibleSpace : NSToolbarItem.Identifier(value)
    }
    func setCommands(_ values: [ShellToolbarCommand]) { commands = values }
    func insert(_ id: String) { guard id == "space" || id == "flexibleSpace" || !identifiers.contains(id) else { return }; identifiers.append(id); synchronize() }
    func remove(at index: Int) { guard identifiers.indices.contains(index) else { return }; identifiers.remove(at: index); synchronize() }
    func move(_ index: Int, by distance: Int) { let target = index + distance; guard identifiers.indices.contains(index), identifiers.indices.contains(target) else { return }; identifiers.swapAt(index, target); synchronize() }
    func reset() { identifiers = Self.defaults; showsText = true; synchronize() }
    private func synchronize() {
        while !toolbar.items.isEmpty { toolbar.removeItem(at: 0) }
        for (index, id) in identifiers.enumerated() { toolbar.insertItem(withItemIdentifier: identifier(id), at: index) }
        toolbar.displayMode = showsText ? .iconAndLabel : .iconOnly
        persist()
    }
    private func persist() { SettingsStore.shared.set(["items": identifiers, "showsText": showsText], for: SettingsKeys.windowBorderlessToolbar) }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.commandIDs.map(identifier) + [.space, .flexibleSpace] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.defaults.map(identifier) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = commands.first { $0.id == id.rawValue }?.title ?? id.rawValue
        return item
    }
}

struct BorderlessToolbarView<CommandContent: View>: View {
    @ObservedObject var model: BorderlessToolbarModel
    let commands: [ShellToolbarCommand]
    @ViewBuilder let commandContent: (ShellToolbarCommand, Bool) -> CommandContent
    @State private var customizing = false
    @State private var selectedPaletteRows: Set<Int> = []
    private let customizationWidth: CGFloat = 32
    private let spacing: CGFloat = 7
    private static var actionGroups: [[String]] {
        [["pull", "push", "fetch"], ["stage", "unstage", "discard"], ["stash", "applyStash"],
         ["refresh", "create", "tools", "open", "network", "tags", "language", "commit", "newBranch"]]
    }
    private var islands: [[String]] {
        var groups: [[String]] = []
        for id in model.identifiers {
            if let group = Self.actionGroups.first(where: { $0.contains(id) }),
               let last = groups.last?.last, group.contains(last) {
                groups[groups.count - 1].append(id)
            } else {
                groups.append([id])
            }
        }
        return groups
    }
    var body: some View {
        HStack(spacing: spacing) {
            GeometryReader { geometry in
                ScrollView(.horizontal, showsIndicators: false) {
                    ShellToolbarLayout(viewportWidth: geometry.size.width, trailingWidth: customizationWidth + 6 + spacing, spacing: spacing) {
                        ForEach(Array(islands.enumerated()), id: \.offset) { _, ids in
                            if ids == ["flexibleSpace"] {
                                Color.clear.frame(width: 12, height: 24)
                                    .allowsHitTesting(false)
                                    .layoutValue(key: ShellToolbarFlexibleSpace.self, value: true)
                            } else if ids == ["space"] {
                                Color.clear.frame(width: 18, height: 24)
                                    .allowsHitTesting(false)
                            } else {
                                island(ids)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                    .frame(minHeight: geometry.size.height)
                    .background(WindowDragHandle())
                }
            }
            AuvGitToolbarIsland {
                Button { customizing = true } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: customizationWidth, height: 28).contentShape(Rectangle())
                }.buttonStyle(ToolbarRowButtonStyle(height: 28, minimumWidth: customizationWidth))
                    .help(shellToolbarText("customize")).accessibilityLabel(shellToolbarText("customize"))
                    .padding(.horizontal, 3)
            }
        }.padding(.horizontal, 2).frame(height: 36)
            .contextMenu { Button(shellToolbarText("customize")) { customizing = true }; Toggle(shellToolbarText("iconAndText"), isOn: $model.showsText) }
            .auvGitSheet(isPresented: $customizing) { palette }
            .onAppear { model.setCommands(commands) }
    }
    private func island(_ ids: [String]) -> some View {
        AuvGitToolbarIsland {
            HStack(spacing: 2) {
                ForEach(ids, id: \.self) { id in
                    if let command = commands.first(where: { $0.id == id }) {
                        commandContent(command, model.showsText)
                            .help(command.help ?? command.title).accessibilityLabel(command.help ?? command.title)
                            .disabled(!command.enabled)
                    }
                }
            }.padding(.horizontal, 3)
        }
    }
    private var palette: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(shellToolbarText("customize")).font(.headline)
            Toggle(shellToolbarText("iconAndText"), isOn: $model.showsText)
            List(selection: $selectedPaletteRows) {
                ForEach(Array(model.identifiers.enumerated()), id: \.offset) { index, id in
                    HStack {
                        Text(commands.first(where: { $0.id == id })?.title ?? shellToolbarText(id))
                        Spacer()
                        Button { model.move(index, by: -1) } label: { Image(systemName: "arrow.up") }.disabled(index == 0)
                        Button { model.move(index, by: 1) } label: { Image(systemName: "arrow.down") }.disabled(index == model.identifiers.count - 1)
                        Button { model.remove(at: index) } label: { Image(systemName: "minus.circle") }
                    }
                    .tag(index)
                    .buttonStyle(ToolbarRowButtonStyle(height: AuvGitDialogButtonStyle.height))
                }
            }.frame(height: 280).onChange(of: model.identifiers) { _, _ in selectedPaletteRows = [] }
            Menu(shellToolbarText("addItem")) {
                ForEach(commands) { command in Button(command.title) { model.insert(command.id) }.disabled(model.identifiers.contains(command.id)) }
                Divider()
                Button(shellToolbarText("space")) { model.insert("space") }
                Button(shellToolbarText("flexibleSpace")) { model.insert("flexibleSpace") }
            }
            HStack { DialogButton(shellToolbarText("restoreDefaults")) { model.reset() }; DialogButton(shellToolbarText("done"), prominent: true, role: .cancel) { customizing = false } }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.padding(20).frame(width: 360)
    }
}

private struct ShellToolbarFlexibleSpace: LayoutValueKey {
    static let defaultValue = false
}

private struct ShellToolbarLayout: Layout {
    let viewportWidth: CGFloat
    let trailingWidth: CGFloat
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: max(viewportWidth, width(of: sizes)), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let flexible = subviews.indices.filter { subviews[$0][ShellToolbarFlexibleSpace.self] }
        let extra = max(0, bounds.width - width(of: sizes))
        var additions = flexible.isEmpty ? [] : Array(repeating: extra / CGFloat(flexible.count), count: flexible.count)
        if flexible.count == 2 {
            let first = flexible[0], second = flexible[1]
            let leadingWidth = width(of: sizes[...first]) + spacing
            let middleWidth = width(of: sizes[(first + 1)..<second])
            let centeredOrigin = (bounds.width + trailingWidth - middleWidth) / 2
            additions[0] = min(extra, max(0, centeredOrigin - leadingWidth))
            additions[1] = extra - additions[0]
        }
        var x = bounds.minX
        var nextSpace = 0
        for (index, subview) in subviews.enumerated() {
            let size = sizes[index]
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            if subview[ShellToolbarFlexibleSpace.self] {
                x += additions[nextSpace]
                nextSpace += 1
            }
        }
    }

    private func width(of sizes: some Collection<CGSize>) -> CGFloat {
        sizes.reduce(0) { $0 + $1.width } + CGFloat(max(0, sizes.count - 1)) * spacing
    }
}
