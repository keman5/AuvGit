import SwiftUI

/// Cover SwiftUI's divider with the surrounding surface and keep its native resize hit area.
struct AuvGitSplit<First: View, Second: View>: View {
    var axis: Axis = .horizontal
    var surface = AuvGitStyle.window
    var coversTopSafeArea = false
    @ViewBuilder var first: First
    @ViewBuilder var second: Second

    var body: some View {
        // Clear the pane anchors before passing preferences to any enclosing split.
        Group {
            if axis == .horizontal { HSplitView { panes } }
            else { VSplitView { panes } }
        }
        .overlayPreferenceValue(PaneBounds.self) { bounds in
            if let first = bounds[0], let second = bounds[1] {
                GeometryReader { geometry in
                    let gap = dividerGap(geometry[first], geometry[second], in: geometry.size)
                    if gap.width > 0, gap.height > 0 {
                        surface
                            .frame(width: gap.width, height: gap.height)
                            .position(x: gap.midX, y: gap.midY)
                    }
                }
                .ignoresSafeArea(.container, edges: coversTopSafeArea ? .top : [])
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .transformPreference(PaneBounds.self) { $0.removeAll() }
    }

    private var panes: some View {
        Group {
            first.anchorPreference(key: PaneBounds.self, value: .bounds) { [0: $0] }
            second.anchorPreference(key: PaneBounds.self, value: .bounds) { [1: $0] }
        }
    }

    private func dividerGap(_ a: CGRect, _ b: CGRect, in size: CGSize) -> CGRect {
        if axis == .horizontal {
            let near = a.midX < b.midX ? a : b
            let far = a.midX < b.midX ? b : a
            let top = coversTopSafeArea ? 0 : max(a.minY, b.minY)
            let bottom = coversTopSafeArea ? size.height : min(a.maxY, b.maxY)
            return CGRect(x: near.maxX, y: top, width: max(0, far.minX - near.maxX), height: max(0, bottom - top))
        }
        return CGRect(x: max(a.minX, b.minX), y: a.maxY,
                      width: max(0, min(a.maxX, b.maxX) - max(a.minX, b.minX)),
                      height: max(0, b.minY - a.maxY))
    }

    private enum PaneBounds: PreferenceKey {
        static var defaultValue: [Int: Anchor<CGRect>] { [:] }
        static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
            value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
        }
    }
}
