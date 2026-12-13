import SwiftUI
import AppKit
import GitCore
import AuvGitLocalization

enum ComparisonEditorMetrics {
    static let textInset = NSSize(width: 3, height: 4)
    static let lineFragmentPadding: CGFloat = 2
    static var minimumTextViewportWidth: CGFloat { 2 * (textInset.width + lineFragmentPadding) }
    static let headerHeight: CGFloat = 28
    static let actionButtonWidth: CGFloat = 20
    static let actionRailWidth = actionButtonWidth * 2 + 4
    static func signWidth(codeFont: NSFont) -> CGFloat {
        max(12, ceil(codeFont.pointSize * 0.65) + 4)
    }
    static func signPath(addition: Bool, center: NSPoint, codeSize: CGFloat) -> NSBezierPath {
        // Avoid CoreText's system-font fallback for U+2212 while drawing the gutter.
        let half = max(3, codeSize * 0.25)
        let path = NSBezierPath()
        path.lineWidth = max(1, codeSize / 10)
        path.move(to: NSPoint(x: center.x - half, y: center.y))
        path.line(to: NSPoint(x: center.x + half, y: center.y))
        if addition {
            path.move(to: NSPoint(x: center.x, y: center.y - half))
            path.line(to: NSPoint(x: center.x, y: center.y + half))
        }
        return path
    }
    static func gutterWidth(firstLine: Int, lineCount: Int, codeFont: NSFont, showsNumbers: Bool) -> CGFloat {
        let sign = signWidth(codeFont: codeFont)
        guard showsNumbers else { return sign + 6 }
        let digits = max(3, String(max(firstLine, firstLine + max(0, lineCount - 1))).count)
        let numberFont = DiffVisualStyle.lineNumberFont(codeSize: codeFont.pointSize)
        let numbers = (String(repeating: "8", count: digits) as NSString).size(withAttributes: [.font: numberFont]).width
        return ceil(numbers) + sign + 6
    }
}

enum DiffVisualStyle {
    static let actionBackgroundColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(white: dark ? 0.16 : 0.93, alpha: 1)
    }
    static let actionColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(white: dark ? 0.72 : 0.40, alpha: 1)
    }
    static func lineNumberFont(codeSize: CGFloat) -> NSFont {
        .monospacedDigitSystemFont(ofSize: max(8, codeSize - 2), weight: .regular)
    }
    static var lineNumberColor: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor.labelColor.withAlphaComponent(dark ? 0.48 : 0.40)
        }
    }
    static func lineBackground(_ color: NSColor, dark: Bool) -> NSColor {
        color.withAlphaComponent(dark ? 0.18 : 0.10)
    }
    static func characterBackground(_ color: NSColor, dark: Bool) -> NSColor {
        color.withAlphaComponent(dark ? 0.48 : 0.43)
    }
}

struct ComparisonEditorColumn: Identifiable, Equatable {
    let id: String
    let title: String
    let text: String
    let isEditable: Bool
    let message: String?
    var firstLine: Int = 1
    var detail: String = ""
    var preservesUndo: Bool = false
    var lineEnding: ComparisonLineEnding = .lf

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.isEditable == rhs.isEditable &&
            lhs.message == rhs.message && lhs.firstLine == rhs.firstLine && lhs.detail == rhs.detail &&
            lhs.preservesUndo == rhs.preservesUndo && lhs.lineEnding == rhs.lineEnding &&
            FileText.matches(lhs.text, rhs.text)
    }
}

struct ComparisonCursorStatus {
    let line: Int
    let column: Int
    let selectedCharacters: Int
}
