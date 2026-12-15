import SwiftUI
import os
import AppKit
import ImageIO
import GitCore
import AuvGitLocalization

private func advancedText(_ key: String) -> String { L10n.text(key, table: "AdvancedDiff") }

enum StaticImagePreview {
    static let maximumPixels = 64_000_000
    // Immutable after decoding: the image is never mutated once created, only
    // drawn on the main actor, so sharing a decoded preview across the
    // detached decode task and the view is safe. NSImage itself is not
    // Sendable, hence the unchecked conformance.
    final class Preview: NSObject, @unchecked Sendable {
        let image: NSImage?
        let dimensions: (Int, Int)?
        let pages: Int?
        init(image: NSImage?, dimensions: (Int, Int)?, pages: Int?) {
            self.image = image; self.dimensions = dimensions; self.pages = pages
        }
    }
    private struct PreviewCache: Sendable {
        var entries: [Data: (preview: Preview, cost: Int)] = [:]
        var order: [Data] = []
        var totalCost = 0
        mutating func insert(_ preview: Preview, for key: Data, cost: Int) {
            if let old = entries[key] { totalCost -= old.cost; order.removeAll { $0 == key } }
            entries[key] = (preview, cost); order.append(key); totalCost += cost
            while entries.count > 12 || totalCost > 64 * 1024 * 1024, let oldest = order.first {
                order.removeFirst()
                if let evicted = entries.removeValue(forKey: oldest) { totalCost -= evicted.cost }
            }
        }
    }
    private static let previews = OSAllocatedUnfairLock(initialState: PreviewCache())
    static func dimensions(_ data: Data) -> (Int, Int)? {
        if let cached = previews.withLock({ $0.entries[data]?.preview }) { return cached.dimensions }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        return (width.intValue, height.intValue)
    }
    static func image(_ data: Data) -> NSImage? { preview(data).image }
    static func preview(_ data: Data) -> Preview {
        guard data.count <= FileComparisonLimits.previewBytes else { return Preview(image: nil, dimensions: nil, pages: nil) }
        if let cached = previews.withLock({ $0.entries[data]?.preview }) { return cached }
        let image = decode(data)
        let entry = Preview(image: image, dimensions: dimensions(data), pages: SafeStaticDocument.pdfPageCount(data))
        let pixels = image?.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        previews.withLock { $0.insert(entry, for: data, cost: data.count + pixels * 4) }
        return entry
    }
    private static func decode(_ data: Data) -> NSImage? {
        if let document = SafeStaticDocument.image(data) { return document }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif", "public.tiff", "com.microsoft.bmp", "org.webmproject.webp", "public.heic", "public.heif", "com.apple.icns"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0,
              width.doubleValue * height.doubleValue <= Double(maximumPixels),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: false] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

actor StaticPreviewWorker {
    static let shared = StaticPreviewWorker()
    private var tail: Task<StaticImagePreview.Preview, Never>?
    private var tailID: UUID?
    private struct Pending {
        let id: UUID
        let task: Task<StaticImagePreview.Preview, Never>
        var waiters: Set<UUID>
    }
    private var pending: [Data: Pending] = [:]
    func load(_ data: Data) async -> StaticImagePreview.Preview {
        let waiter = UUID()
        let entry: Pending
        if var existing = pending[data] {
            existing.waiters.insert(waiter); pending[data] = existing; entry = existing
        } else {
            let preceding = tail
            let task = Task.detached(priority: .userInitiated) {
                _ = await preceding?.value
                guard !Task.isCancelled else { return StaticImagePreview.Preview(image: nil, dimensions: nil, pages: nil) }
                return autoreleasepool { StaticImagePreview.preview(data) }
            }
            entry = Pending(id: UUID(), task: task, waiters: [waiter])
            pending[data] = entry; tail = task; tailID = entry.id
        }
        let value = await withTaskCancellationHandler { await entry.task.value } onCancel: {
            Task { await self.release(data, id: entry.id, waiter: waiter) }
        }
        release(data, id: entry.id, waiter: waiter)
        // A cancelled caller can leave a native decoder running. Retain the queue
        // dependency until that decoder actually returns, including with no waiters.
        if tailID == entry.id { tail = nil; tailID = nil }
        return value
    }
    private func release(_ data: Data, id: UUID, waiter: UUID) {
        guard var entry = pending[data], entry.id == id else { return }
        entry.waiters.remove(waiter)
        if entry.waiters.isEmpty { entry.task.cancel(); pending[data] = nil }
        else { pending[data] = entry }
    }
}

enum ComparisonFileSize {
    static func text(_ byteCount: Int, locale: Locale = L10n.locale) -> String {
        Int64(byteCount).formatted(.byteCount(style: .file, allowedUnits: byteCount < 1_000 ? .bytes : .all,
                                            spellsOutZero: false, includesActualByteCount: false).locale(locale))
    }
}

struct FileContentSummary: View {
    let content: FileRevisionContent
    private func text(_ key: String) -> String { L10n.text(key, table: "StaticPreview") }
    var body: some View {
        // The workspace preview can be only 150pt tall. Metadata must scroll inside
        // that allocation instead of increasing the hosting view's minimum height.
        ScrollView {
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: content.exists ? "doc.zipper" : "doc").font(.system(size: 30)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(text(!content.exists ? "Revision has no file" : content.exceedsPreviewLimit ? "File exceeds preview limit" : "No supported static preview"))
                        if let size = content.byteCount ?? content.data?.count { Text(ComparisonFileSize.text(size)).monospacedDigit().foregroundStyle(.secondary) }
                        if let count = content.characterCount { Text("\(count.formatted()) " + text("characters")).monospacedDigit() }
                    }
                }
                if content.characterCount == nil, content.exists { Text(text("Character count unavailable for binary or unread content")).font(.caption).foregroundStyle(.secondary) }
                if content.exceedsPreviewLimit { Text(text("Comparison skipped above 32 MiB; file content was not loaded")).font(.caption).foregroundStyle(.secondary) }
                else if content.exists { Text(text("Supported: PNG, JPEG, GIF, TIFF, BMP, WebP, HEIC, PDF first page and safe SVG")).font(.caption).foregroundStyle(.secondary) }
            }.fixedSize(horizontal: false, vertical: true).padding(16).frame(maxWidth: .infinity)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).textSelection(.enabled)
    }
}

struct StaticComparisonView: View {
    let snapshot: FileComparisonSnapshot
    var showsControls = true
    private struct Request: Equatable { let path: String; let data: [Data?] }
    @State private var loadedRequest: Request?
    @State private var previews: [String: StaticImagePreview.Preview] = [:]
    private var request: Request {
        Request(path: snapshot.path, data: [snapshot.head.data, snapshot.index.data, snapshot.worktree.data, snapshot.base?.data, snapshot.ours?.data, snapshot.theirs?.data])
    }
    private var summaries: [(String, FileRevisionContent)] {
        if snapshot.isConflict {
            return [(compareText("Ours (HEAD)"), snapshot.ours ?? snapshot.head), (advancedText("worktree"), snapshot.worktree), (advancedText("theirs"), snapshot.theirs ?? snapshot.index)]
        }
        let labels = MediaCompareView.previewLabels(snapshot)
        return [(labels.0, snapshot.previewTarget != nil || snapshot.presentation.leftRevision == .head ? snapshot.head : snapshot.index), (labels.1, snapshot.worktree)]
    }
    var body: some View {
        Group {
            if loadedRequest != request { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if previews.values.contains(where: { $0.image != nil }) { MediaCompareView(snapshot: snapshot, showsControls: showsControls, previews: previews) }
            else {
                HStack(spacing: 1) {
                    ForEach(Array(summaries.enumerated()), id: \.offset) { _, revision in
                        VStack(spacing: 0) {
                            Text(revision.0).font(.caption).lineLimit(1).padding(.vertical, 6)
                            FileContentSummary(content: revision.1)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.task(id: request) {
            let requested = request
            var loaded: [String: StaticImagePreview.Preview] = [:]
            for (id, data) in zip(["head", "index", "worktree", "base", "ours", "theirs"], requested.data) {
                guard !Task.isCancelled else { return }
                if let data { loaded[id] = await StaticPreviewWorker.shared.load(data) }
            }
            guard !Task.isCancelled else { return }
            previews = loaded; loadedRequest = requested
        }
    }
}

struct MediaCompareView: View {
    let snapshot: FileComparisonSnapshot
    var showsControls = true
    var previews: [String: StaticImagePreview.Preview] = [:]
    @State private var overlay = false
    @State private var opacity = 0.5
    @State private var left = "head"
    @State private var right = "worktree"
    static func previewLabels(_ snapshot: FileComparisonSnapshot) -> (String, String) {
        switch snapshot.previewTarget {
        case .worktree: return (advancedText("index"), advancedText("worktree"))
        case .staged: return ("HEAD", advancedText("index"))
        case .between(let from, let to, _, _): return (from.revisionTitle, to.revisionTitle)
        case .commit: return (L10n.text("Parent revision", table: "StaticPreview"), L10n.text("Commit revision", table: "StaticPreview"))
        case nil: return (L10n.text("Original", table: "StaticPreview"), L10n.text("Modified", table: "StaticPreview"))
        }
    }
    private var revisions: [(String, String, FileRevisionContent)] {
        if snapshot.previewTarget != nil {
            let labels = Self.previewLabels(snapshot)
            return [("head", labels.0, snapshot.head), ("worktree", labels.1, snapshot.worktree)]
        }
        var values = [("head", "HEAD", snapshot.head), ("index", advancedText("index"), snapshot.index), ("worktree", advancedText("worktree"), snapshot.worktree)]
        for (id, content) in [("base", snapshot.base), ("ours", snapshot.ours), ("theirs", snapshot.theirs)] { if let content { values.append((id, advancedText(id), content)) } }
        return values.filter { $0.2.exists || $0.0 == "head" || $0.0 == "worktree" }
    }
    var body: some View {
        VStack(spacing: 0) {
            if showsControls {
            HStack(spacing: 8) {
                Toggle(compareExtra("imageOverlay"), isOn: $overlay).toggleStyle(.checkbox)
                Picker(advancedText("leftRevision"), selection: $left) { ForEach(revisions, id: \.0) { Text($0.1).tag($0.0) } }.auvGitCompactPicker(maxWidth: 170)
                Picker(advancedText("rightRevision"), selection: $right) { ForEach(revisions, id: \.0) { Text($0.1).tag($0.0) } }.auvGitCompactPicker(maxWidth: 170)
                if overlay { Slider(value: $opacity, in: 0...1).frame(width: 160) }
                Spacer()
                ExternalComparisonButton(snapshot: snapshot)
            }.controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8).background(.bar)
            Divider()
            }
            if overlay {
                ZStack {
                    if let image = previews[left]?.image { Image(nsImage: image).resizable().scaledToFit() }
                    if let image = previews[right]?.image { Image(nsImage: image).resizable().scaledToFit().opacity(opacity) }
                }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(revisions.filter { $0.0 == left || $0.0 == right }, id: \.0) { revision in
                        VStack(spacing: 8) {
                            Text(revision.1).font(.system(size: 12, weight: .semibold))
                            if let data = revision.2.data, let image = previews[revision.0]?.image {
                                let dimensions = previews[revision.0]?.dimensions
                                Text("\(dimensions?.0 ?? Int(image.size.width)) × \(dimensions?.1 ?? Int(image.size.height)) · \(ComparisonFileSize.text(revision.2.byteCount ?? data.count))").font(.caption).foregroundStyle(.secondary)
                                if let pages = previews[revision.0]?.pages { Text(L10n.text("PDF page 1 of %@", table: "StaticPreview", arguments: [String(pages)])).font(.caption).foregroundStyle(.secondary) }
                                Image(nsImage: image).resizable().scaledToFit()
                            } else { FileContentSummary(content: revision.2) }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.padding(12)
            }
        }.onAppear {
            if snapshot.isConflict { left = "ours"; right = "worktree" }
            if !revisions.contains(where: { $0.0 == left }) { left = revisions.first?.0 ?? "head" }
            if !revisions.contains(where: { $0.0 == right }) { right = revisions.last?.0 ?? left }
        }
    }
}


struct ExternalComparisonButton: View {
    let snapshot: FileComparisonSnapshot
    var iconOnly = false
    var resultText: String? = nil
    var resultEncoding: ComparisonEncoding? = nil
    var onResult: (@MainActor @Sendable (String) -> Void)? = nil
    @State private var error: String?
    @State private var left = "head"
    @State private var right = "worktree"
    @State private var base = "base"
    @State private var settings = false
    @SettingsValue(SettingsKeys.externalComparisonArguments) private var argumentsJSON
    @SettingsValue(SettingsKeys.externalMergeArguments) private var mergeArgumentsJSON
    @SettingsValue(SettingsKeys.externalComparisonExecutable) private var executablePath
    private var revisions: [(String, String, FileRevisionContent)] {
        var result = [("head", "HEAD", snapshot.head), ("index", advancedText("index"), snapshot.index), ("worktree", advancedText("worktree"), snapshot.worktree)]
        if let value = snapshot.base { result.append(("base", advancedText("base"), value)) }
        if let value = snapshot.ours { result.append(("ours", advancedText("ours"), value)) }
        if let value = snapshot.theirs { result.append(("theirs", advancedText("theirs"), value)) }
        return result
    }
    var body: some View {
        Menu {
            Picker(advancedText("leftRevision"), selection: $left) { ForEach(revisions, id: \.0) { revision in Text(revision.1).tag(revision.0) } }.auvGitCompactPicker(maxWidth: 170)
            Picker(advancedText("rightRevision"), selection: $right) { ForEach(revisions, id: \.0) { revision in Text(revision.1).tag(revision.0) } }.auvGitCompactPicker(maxWidth: 170)
            Picker(compareExtra("baseVersion"), selection: $base) { ForEach(revisions, id: \.0) { Text($0.1).tag($0.0) } }.auvGitCompactPicker(maxWidth: 170)
            Button(compareExtra("toolArguments")) { settings = true }
            if !executablePath.isEmpty {
                Button(advancedText("launchExternal")) { launch(URL(fileURLWithPath: executablePath)) }
                if onResult != nil, snapshot.base != nil {
                    Button(editorPrefsText("Merge result")) { launch(URL(fileURLWithPath: executablePath), merging: true) }
                }
            }
            Button(advancedText("chooseExternal")) {
                let panel = NSOpenPanel()
                panel.title = advancedText("chooseExternal"); panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
                if !executablePath.isEmpty { panel.directoryURL = URL(fileURLWithPath: executablePath).deletingLastPathComponent() }
                guard panel.runModal() == .OK, let executable = panel.url else { return }
                executablePath = executable.path
                launch(executable)
            }
        } label: {
            if iconOnly { ComparisonToolbarIcon(name: "arrow.up.forward.square") }
            else { Text(advancedText("external")) }
        }
        .menuStyle(.borderlessButton).menuIndicator(iconOnly ? .hidden : .visible).fixedSize()
        .help(advancedText("external")).accessibilityLabel(advancedText("external"))
        .onAppear { if executablePath.isEmpty { executablePath = ExternalComparisonConfiguration.defaultExecutable }; if snapshot.isConflict { left = "ours"; right = "theirs" }; if !revisions.contains(where: { $0.0 == base }) { base = revisions.first?.0 ?? "head" } }
        .auvGitSheet(isPresented: $settings) {
            VStack {
                ExternalToolsPreferencesView()
                HStack { DialogButton(compareExtra("done"), prominent: true, role: .cancel) { settings = false } }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity).padding()
            }.frame(width: 600, height: 560)
        }
        .auvGitAlert(advancedText("external"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { AuvGitAlertButton("OK") { error = nil } } message: { Text(error ?? "") }
    }
    private func launch(_ executable: URL, merging: Bool = false) {
        guard let a = revisions.first(where: { $0.0 == left }), let b = revisions.first(where: { $0.0 == right }) else { return }
        do {
            let template = try ExternalDiffArguments.parse(merging ? mergeArgumentsJSON : argumentsJSON)
            var contents = ["left": a.2, "right": b.2]
            if let common = revisions.first(where: { $0.0 == base }) { contents["base"] = common.2 }
            contents["result"] = snapshot.worktree
            try ExternalComparison.launch(executable: ExternalComparisonConfiguration.executable(executable.path), path: snapshot.path, contents: contents, template: template, resultText: resultText, resultEncoding: resultEncoding, onResult: onResult)
        } catch { self.error = compareExtra(OperationFailure.message(error)) }
    }
}

private enum ExternalComparison {
    static func launch(executable: URL, path: String, contents: [String: FileRevisionContent], template: [String], resultText: String?, resultEncoding: ComparisonEncoding?, onResult: (@MainActor @Sendable (String) -> Void)?) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("auvgit-compare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var files: [String: String] = [:]
        do {
            let used = Set(["left", "right", "base", "result"].filter { key in template.contains(where: { $0.contains("{" + key + "}") }) })
            for key in used {
                guard let content = contents[key], !content.exists || content.data != nil else { throw GitError("Revision content is unavailable.") }
                let file = directory.appendingPathComponent(key + "-" + URL(fileURLWithPath: path).lastPathComponent)
                let data = key == "result" && resultText != nil ? try ComparisonTextDecoder.encode(resultText!, format: ComparisonTextDecoder.format(of: content.data ?? Data(), encoding: resultEncoding)) : content.data ?? Data()
                try data.write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: key == "result" ? 0o600 : 0o444], ofItemAtPath: file.path)
                files[key] = file.path
            }
            let paths = try ExternalDiffArguments.expand(template, files: files)
            let process = Process()
            if executable.pathExtension == "app" {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = ["-W", "-a", executable.path, "--args"] + paths
            } else { process.executableURL = executable; process.arguments = paths }
            let resultPath = files["result"]
            process.terminationHandler = { process in
                defer { try? FileManager.default.removeItem(at: directory) }
                if process.terminationStatus == 0, let resultPath, let attrs = try? FileManager.default.attributesOfItem(atPath: resultPath), (attrs[.size] as? NSNumber)?.intValue ?? Int.max <= 2 * 1024 * 1024, let data = try? Data(contentsOf: URL(fileURLWithPath: resultPath)), let text = ComparisonTextDecoder.decode(data).text ?? resultEncoding.flatMap({ ComparisonTextDecoder.decode(data, as: $0) }) {
                    let result = text.replacingOccurrences(of: "\r\n", with: "\n")
                    DispatchQueue.main.async { MainActor.assumeIsolated { onResult?(result) } }
                }
            }
            try process.run()
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
}
