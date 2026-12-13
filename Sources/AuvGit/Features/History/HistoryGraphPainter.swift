import AppKit
import SwiftUI
import GitCore
import AuvGitLocalization

enum HistoryGraphPainter {
    static func draw(row: CommitGraph.Row, styles: HistoryGraphStylePlan, rowIndex: Int, height: CGFloat, selected: Bool, inset: CGFloat = 0) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Erase only graph pixels in this layer, revealing the native row below.
        // Painting a guessed background leaves rings when List changes focus.
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer(); context.restoreGState() }
        func erase(_ path: NSBezierPath, stroke: Bool = false) {
            context.saveGState()
            context.setBlendMode(.clear)
            NSColor.black.setFill(); NSColor.black.setStroke()
            if stroke { path.stroke() } else { path.fill() }
            context.restoreGState()
        }
        let spacing = HistoryColumnLayout.laneSpacing
        for segment in row.segments {
            let start = NSPoint(x: inset + spacing / 2 + CGFloat(segment.fromLane) * spacing, y: height * segment.fromY)
            let end = NSPoint(x: inset + spacing / 2 + CGFloat(segment.toLane) * spacing, y: height * segment.toY)
            let path = NSBezierPath()
            path.move(to: start)
            path.curve(to: end, controlPoint1: .init(x: start.x, y: (start.y + end.y) / 2), controlPoint2: .init(x: end.x, y: (start.y + end.y) / 2))
            let style = styles.lineStyle(for: segment)
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.lineWidth = style.lineWidth + 2
            erase(path, stroke: true)
            path.lineWidth = style.lineWidth
            path.lineCapStyle = .round
            path.setLineDash(style.dashPattern.map { CGFloat($0) }, count: style.dashPattern.count,
                phase: CGFloat(style.dashPhase(rowIndex: rowIndex, fromY: segment.fromY, rowHeight: Double(height))))
            let tint = selected && style.color != .orange && style.color != .green ? NSColor.white.withAlphaComponent(style.color == .blue ? 1 : 0.65) : NSColor(style.color.color)
            tint.setStroke(); path.stroke()
        }
        let node = styles.nodeStyle(for: row.hash)
        let diameter = HistoryColumnLayout.nodeDiameter(for: node.kind)
        let point = NSRect(x: inset + spacing / 2 - diameter / 2 + CGFloat(row.nodeLane) * spacing, y: height / 2 - diameter / 2, width: diameter, height: diameter)
        erase(NSBezierPath(ovalIn: point.insetBy(dx: -2, dy: -2)))
        let tint = selected && node.color != .orange && node.color != .green ? NSColor.white.withAlphaComponent(node.color == .blue ? 1 : 0.65) : NSColor(node.color.color)
        tint.setFill(); tint.setStroke()
        switch node.kind {
        case .ordinary: NSBezierPath(ovalIn: point).fill()
        case .merge:
            NSBezierPath(ovalIn: point).fill()
            erase(NSBezierPath(ovalIn: point.insetBy(dx: 1.5, dy: 1.5)))
            tint.setFill(); NSBezierPath(ovalIn: point.insetBy(dx: 2.8, dy: 2.8)).fill()
        case .remoteOnly:
            let circle = NSBezierPath(ovalIn: point); circle.lineWidth = 1.2; circle.stroke()
        }
        if node.isHead {
            let inset: CGFloat = node.kind == .merge ? -1 : -2
            let ring = NSBezierPath(ovalIn: point.insetBy(dx: inset, dy: inset)); ring.lineWidth = 1.2; ring.stroke()
        }
    }
}
