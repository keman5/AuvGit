import SwiftUI
import AppKit

/// Neutral, adaptive surfaces keep navigation behind the work and code on a solid canvas.
enum AuvGitStyle {
    static let canvasColor = adaptive(light: 0xffffff, dark: 0x191c22)
    static let windowColor = adaptive(light: 0xeef0f4, dark: 0x111317)
    static let sidebarColor = adaptive(light: 0xf4f5f8, dark: 0x1a1d24)
    static let chromeColor = adaptive(light: 0xfafbfc, dark: 0x1d2027)
    static let toolbarColor = adaptive(light: 0xffffff, dark: 0x22262e)
    static let canvas = Color(nsColor: canvasColor)
    static let window = Color(nsColor: windowColor)
    static let sidebar = Color(nsColor: sidebarColor)
    static let chrome = Color(nsColor: chromeColor)
    static let toolbar = Color(nsColor: toolbarColor)
    static let windowCornerRadius: CGFloat = 14
    static let windowButtonsWidth: CGFloat = 78
    static let panelCornerRadius: CGFloat = 10
    static let panelSpacing: CGFloat = 7
    static let gutter = Color(nsColor: adaptive(light: 0xf6f7f9, dark: 0x15181d))
    static let border = Color.primary.opacity(0.085)
    static let controlFill = Color.primary.opacity(0.055)
    static let horizontalInset: CGFloat = 12
    static let rowHeight: CGFloat = 30
    static let blue = Color.accentColor
    static let selectionColor = adaptive(light: 0x007aff, dark: 0x2997ff)
    static let selectionInk = Color(nsColor: adaptive(light: 0x0062cc, dark: 0x6eb9ff))
    static let selectionFill = adaptive(light: 0x007aff, dark: 0x2997ff, lightAlpha: 0.12, darkAlpha: 0.18)
    static let sectionHeight: CGFloat = 36
    /// Medium caption used for toolbar labels and column headers.
    static let captionMediumFont = Font.system(size: 11, weight: .medium)

    private static func adaptive(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}

/// Limit live material to navigation chrome; editors and tables retain solid, legible surfaces.
struct AuvGitNavigationSurface: View {
    var sidebar = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        Group {
            if reduceTransparency || contrast == .increased {
                sidebar ? AuvGitStyle.sidebar : AuvGitStyle.toolbar
            } else {
                NavigationMaterial(sidebar: sidebar)
                    .overlay((sidebar ? AuvGitStyle.sidebar : AuvGitStyle.toolbar).opacity(0.73))
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private struct NavigationMaterial: NSViewRepresentable {
        let sidebar: Bool
        func makeNSView(context: Context) -> NSVisualEffectView {
            let view = NSVisualEffectView()
            view.blendingMode = .behindWindow
            view.state = .followsWindowActiveState
            return view
        }
        func updateNSView(_ view: NSVisualEffectView, context: Context) {
            view.material = sidebar ? .sidebar : .headerView
        }
    }
}

struct AuvGitSectionLabel: View {
    static let iconPointSize: CGFloat = 12
    static let iconWidth: CGFloat = 16
    let title: String
    let systemImage: String
    var body: some View {
        Label {
            Text(title).font(.system(size: 12, weight: .semibold))
        } icon: {
            Image(systemName: systemImage).font(.system(size: Self.iconPointSize, weight: .medium))
                .foregroundStyle(.secondary).frame(width: Self.iconWidth)
        }.lineLimit(1)
    }
}

extension HistoryGraphColorToken {
    var color: Color {
        switch self {
        case .blue: Color(red: 55 / 255, green: 138 / 255, blue: 221 / 255)
        case .cyan: Color(red: 29 / 255, green: 158 / 255, blue: 117 / 255)
        case .coral: Color(red: 216 / 255, green: 90 / 255, blue: 48 / 255)
        case .orange: Color(red: 240 / 255, green: 140 / 255, blue: 46 / 255)
        case .purple: Color(red: 127 / 255, green: 119 / 255, blue: 221 / 255)
        case .amber: Color(red: 186 / 255, green: 117 / 255, blue: 23 / 255)
        case .pink: Color(red: 212 / 255, green: 83 / 255, blue: 126 / 255)
        case .green: Color(red: 99 / 255, green: 153 / 255, blue: 34 / 255)
        case .gray: Color(red: 136 / 255, green: 135 / 255, blue: 128 / 255)
        }
    }
}

struct AuvGitPaneHeader: View {
    let title: String
    let systemImage: String
    var count: Int? = nil
    var body: some View {
        HStack(spacing: 7) {
            AuvGitSectionLabel(title: title, systemImage: systemImage)
            Spacer(minLength: 4)
            if let count { AuvGitBadge(String(count), tint: .secondary).accessibilityHidden(true) }
        }
        .padding(.horizontal, AuvGitStyle.horizontalInset).frame(height: AuvGitStyle.sectionHeight)
        .auvGitSectionChrome()
        .accessibilityElement(children: .combine)
    }
}

struct AuvGitBadge: View {
    let title: String
    var tint: Color
    init(_ title: String, tint: Color = .accentColor) { self.title = title; self.tint = tint }
    var body: some View {
        Text(title).font(.system(size: 10, weight: .semibold)).monospacedDigit()
            .foregroundStyle(tint).lineLimit(1)
            .padding(.horizontal, 6).frame(minHeight: 18)
            .background(tint.opacity(0.11), in: Capsule())
    }
}

struct AuvGitEmptyState: View {
    let title: String
    let systemImage: String
    var detail: String? = nil
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage).font(.system(size: 23, weight: .regular))
                .foregroundStyle(systemImage == "checkmark.circle" ? Color.green : AuvGitStyle.blue)
                .frame(width: 44, height: 44)
                .background((systemImage == "checkmark.circle" ? Color.green : AuvGitStyle.blue).opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 280) }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AuvGitStyle.canvas).accessibilityElement(children: .combine)
    }
}

extension View {
    func auvGitChrome() -> some View { background(AuvGitStyle.chrome) }
    func auvGitInputSurface() -> some View {
        background(AuvGitStyle.canvas, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AuvGitStyle.border, lineWidth: 0.5))
    }
    func auvGitSectionChrome() -> some View {
        auvGitChrome().overlay(alignment: .bottom) {
            Rectangle().fill(AuvGitStyle.border).frame(height: 0.5)
        }
    }
    func auvGitPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius)
        return frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AuvGitStyle.canvas, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(AuvGitStyle.border, lineWidth: 0.5).allowsHitTesting(false) }
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
    }
}

struct AuvGitToolbarIsland<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AuvGitStyle.panelCornerRadius)
        if #available(macOS 26, *), !reduceTransparency, contrast == .standard {
            content.glassEffect(.regular.tint(AuvGitStyle.toolbar.opacity(0.78)), in: shape)
        } else {
            content.background(AuvGitStyle.toolbar, in: shape)
                .overlay { shape.strokeBorder(AuvGitStyle.border, lineWidth: 0.5).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
        }
    }
}

struct AuvGitSidebarTitle: View {
    let title: String
    var reservesWindowButtons = false
    var alignment: Alignment = .trailing

    var body: some View {
        Label(title, systemImage: "folder")
        .font(.system(size: 12, weight: .semibold))
        .lineLimit(1).truncationMode(.middle)
        .padding(.horizontal, 8).frame(height: 24)
        .background(AuvGitStyle.controlFill, in: RoundedRectangle(cornerRadius: 8))
        .help(title)
        .frame(maxWidth: .infinity, alignment: alignment)
        .padding(.leading, reservesWindowButtons ? AuvGitStyle.windowButtonsWidth : 10)
        .padding(.trailing, 10)
        .frame(height: 46)
    }
}
