import SwiftUI

struct HistoryGraphLegend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(graphFeatureText("Graph legend"), systemImage: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(spacing: 7) {
                    row("current") { lane(.blue, node: .head) }
                    row("remote") { lane(.green, dashed: true, node: .hollow) }
                    row("unpushed") { lane(.orange, dashed: true, node: .solid) }
                    row("merge") { lane(.blue, node: .merge) }
                    row("virtual") {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 3).strokeBorder(lineWidth: 1.4).frame(width: 10, height: 10)
                            Rectangle().strokeBorder(lineWidth: 1.4).frame(width: 10, height: 10)
                        }.foregroundStyle(.secondary)
                    }
                    row("signature") {
                        HStack(spacing: 5) {
                            Text("◇").foregroundStyle(.secondary)
                            Text("✓").foregroundStyle(.green)
                            Text("⚠").foregroundStyle(.orange)
                        }
                    }
                    row("upstream") { Text("= ↑ ↓").foregroundStyle(.secondary) }
                    row("projected") {
                        Text("main~").padding(.horizontal, 4).padding(.vertical, 2)
                            .foregroundStyle(AuvGitStyle.selectionInk)
                            .background(Color(nsColor: AuvGitStyle.selectionFill), in: RoundedRectangle(cornerRadius: 4))
                    }
                    row("collapse") { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                    row("drag") { Image(systemName: "hand.draw").foregroundStyle(.secondary) }
                }
            }.frame(maxHeight: 420)
        }.padding(14).frame(width: 370)
    }

    private func row(_ key: String, @ViewBuilder sample: () -> some View) -> some View {
        HStack(spacing: 10) {
            sample()
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .frame(width: 50, height: 27)
                .background(AuvGitStyle.controlFill, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            Text(graphFeatureText("legend." + key))
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private enum Node {
        case head, hollow, solid, merge
    }

    private func lane(_ color: HistoryGraphColorToken, dashed: Bool = false, node: Node) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let tint = GraphicsContext.Shading.color(color.color)
            let radius: CGFloat = node == .head || node == .merge ? 6 : 4
            let line = Path { path in
                path.move(to: CGPoint(x: center.x, y: 1))
                path.addLine(to: CGPoint(x: center.x, y: center.y - radius - 2))
                path.move(to: CGPoint(x: center.x, y: center.y + radius + 2))
                path.addLine(to: CGPoint(x: center.x, y: size.height - 1))
                if node == .merge {
                    path.move(to: CGPoint(x: center.x + 8, y: center.y))
                    path.addQuadCurve(to: CGPoint(x: center.x + 15, y: size.height - 1),
                                      control: CGPoint(x: center.x + 15, y: center.y))
                }
            }
            context.stroke(line, with: tint, style: StrokeStyle(lineWidth: 1.6, dash: dashed ? [4, 3] : []))
            func circle(_ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            }
            if node != .solid { context.stroke(circle(radius), with: tint, lineWidth: 1.4) }
            if node != .hollow { context.fill(circle(node == .solid ? radius : 2.8), with: tint) }
        }.frame(width: 40, height: 25)
    }
}
