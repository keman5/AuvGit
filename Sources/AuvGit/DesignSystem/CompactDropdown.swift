import SwiftUI

extension View {
    func auvGitCompactPicker(maxWidth: CGFloat = 280) -> some View {
        CompactDropdownLayout(maxWidth: maxWidth) { self.pickerStyle(.menu) }
    }
}

private struct CompactDropdownLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let control = subviews.first else { return .zero }
        let ideal = control.sizeThatFits(.unspecified)
        let width = min(ideal.width, maxWidth, proposal.width ?? maxWidth)
        return CGSize(width: width, height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
