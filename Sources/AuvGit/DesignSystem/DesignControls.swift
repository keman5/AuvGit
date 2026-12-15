import SwiftUI
import AppKit
import AuvGitLocalization

func designText(_ key: String) -> String { L10n.text(key, table: "DesignWorkflows") }

/// A row owns the control height; native button padding must not add another
/// bezel-sized region around a label that already has its toolbar dimensions.
struct ToolbarRowButtonStyle: ButtonStyle {
    var height: CGFloat = 24
    var minimumWidth: CGFloat = 24
    var drawsKeyboardFocus = true
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(minWidth: minimumWidth).frame(height: height)
            .contentShape(Rectangle())
            .modifier(AuvGitControlFeedback(pressed: configuration.isPressed))
            .modifier(AuvGitButtonFocus(drawsOutline: drawsKeyboardFocus))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// Comparison icons own an exact hit region, including the button style.
/// A minimum width can still accept an expanded toolbar layout proposal.
struct ComparisonToolbarButtonStyle: ButtonStyle {
    var height: CGFloat = 24
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(width: 22, height: height).fixedSize()
            .contentShape(Rectangle())
            .modifier(AuvGitControlFeedback(pressed: configuration.isPressed))
            .modifier(AuvGitButtonFocus())
            .opacity(isEnabled ? 1 : 0.45)
    }
}

struct AuvGitButtonFocus: ViewModifier {
    var drawsOutline = true
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.nativeFocusScope) private var scope

    func body(content: Content) -> some View {
        content.focusEffectDisabled()
            .auvGitButtonFocusOutline(drawsOutline && enabled && focused && scope?.showsKeyboardFocus == true)
    }
}

extension View {
    func auvGitButtonFocusOutline(_ visible: Bool) -> some View {
        overlay {
            if visible {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 1.5)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

/// Hover reveals the hit area, while press feedback is immediate and never delays an action.
private struct AuvGitControlFeedback: ViewModifier {
    let pressed: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .background(Color.primary.opacity(enabled ? (pressed ? 0.12 : hovered ? 0.055 : 0) : 0),
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Color.primary.opacity(enabled && (pressed || hovered) && contrast == .increased ? 0.45 : 0), lineWidth: 0.5))
            .onHover { hovered = $0 }
    }
}

struct AuvGitCommitButtonStyle: ButtonStyle {
    var minimumWidth: CGFloat = 72
    var height: CGFloat = 28
    var horizontalPadding: CGFloat = 14
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, horizontalPadding).frame(minWidth: minimumWidth, minHeight: height)
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .background(enabled ? Color.accentColor : Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(enabled && configuration.isPressed ? 0.14 : 0)))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .modifier(AuvGitButtonFocus())
    }
}

struct DesignPageHeading: View {
    let title: String
    let subtitle: String
    var icon: String? = nil
    var body: some View {
        HStack(spacing: 13) {
            if let icon { Image(systemName: icon).font(.system(size: 25, weight: .medium)).foregroundStyle(Color.accentColor) }
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 24, weight: .bold))
                Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 6)
    }
}

struct DesignCard<Content: View>: View {
    private let title: String?
    private let content: Content
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title).font(.system(size: 14, weight: .semibold)).padding(14)
                Divider()
            }
            content.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 1))
    }
}

struct DesignSettingRow<Control: View>: View {
    let title: String
    var detail: String = ""
    private let control: Control
    init(_ title: String, detail: String = "", @ViewBuilder control: () -> Control) { self.title = title; self.detail = detail; self.control = control() }
    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium))
                if !detail.isEmpty { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 14)
            control
        }.padding(.vertical, 7)
    }
}

struct DesignActionChip: View {
    let title: String
    var color: Color = .accentColor
    var body: some View {
        Text(title).font(.system(size: 12, weight: .medium)).padding(.horizontal, 10).padding(.vertical, 5)
            .foregroundStyle(color).background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

extension NSScrollView {
    /// Tables whose content fits the viewport have no horizontal scroller,
    /// and `.automatic` elasticity then means none: a horizontal wheel
    /// gesture offsets the clip view and sticks there. Explicitly allowing
    /// elasticity rubber-bands back to the origin on release (and bounces
    /// at the edges when content is genuinely wider than the viewport).
    func allowHorizontalRubberBand() { horizontalScrollElasticity = .allowed }
}
