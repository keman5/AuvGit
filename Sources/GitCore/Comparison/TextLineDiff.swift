import Foundation

/// An order-sensitive comparison of logical lines, including the final empty line after LF.
public struct TextLineDiff: Equatable, Sendable {
    public let sourceChangedLines: Set<Int>
    public let targetChangedLines: Set<Int>
    public let sourceToTarget: [Int]
    public let targetToSource: [Int]
    public let usedConservativeFallback: Bool

    private init(sourceChangedLines: Set<Int>, targetChangedLines: Set<Int>,
                 sourceToTarget: [Int], targetToSource: [Int], usedConservativeFallback: Bool) {
        self.sourceChangedLines = sourceChangedLines
        self.targetChangedLines = targetChangedLines
        self.sourceToTarget = sourceToTarget
        self.targetToSource = targetToSource
        self.usedConservativeFallback = usedConservativeFallback
    }

    /// The diff of a text against itself: no changed lines, identity mapping.
    public static func identity(lineCount: Int) -> TextLineDiff {
        let count = max(1, lineCount)
        return TextLineDiff(sourceChangedLines: [], targetChangedLines: [],
                            sourceToTarget: Array(0..<count), targetToSource: Array(0..<count),
                            usedConservativeFallback: false)
    }

    public init(source: String, target: String, maximumDetailedLines: Int = 4_000, maximumDetailedProduct: Int = 4_000_000, rules: ComparisonRules = .init()) {
        // Identical texts have identical line keys under every rule set, so
        // the general path below would only trim the whole document as a
        // common prefix. Keep the exact result without splitting either side.
        if source == target {
            self = .identity(lineCount: Self.lineCount(of: source))
            return
        }
        // With identity rules the keys are the lines themselves; slicing the
        // original storage avoids copying every line out of a large document.
        // Non-contiguous (bridged) storage keeps the NSString split, whose
        // per-line substrings share the bridged buffer.
        if !rules.ignoreWhitespace && !rules.ignoreCase && !rules.ignoreLineEndings,
           let a = Self.lineSlices(of: source), let b = Self.lineSlices(of: target) {
            self.init(a: a, b: b, maximumDetailedLines: maximumDetailedLines,
                      maximumDetailedProduct: maximumDetailedProduct, bounded: rules.boundedComparison)
            return
        }
        let a = source.components(separatedBy: "\n").map { rules.key(for: $0) }
        let b = target.components(separatedBy: "\n").map { rules.key(for: $0) }
        self.init(a: a, b: b, maximumDetailedLines: maximumDetailedLines,
                  maximumDetailedProduct: maximumDetailedProduct, bounded: rules.boundedComparison)
    }

    /// Number of `components(separatedBy: "\n")` pieces, counted on UTF-8
    /// bytes: 0x0A never occurs inside a multi-byte sequence.
    static func lineCount(of text: String) -> Int {
        var count = 1
        for byte in text.utf8 where byte == 10 { count += 1 }
        return count
    }

    /// Lines split at LF bytes (so a CR stays at the end of its line, exactly
    /// as `components(separatedBy: "\n")`), or nil for bridged storage.
    private static func lineSlices(of text: String) -> [Substring]? {
        text.utf8.withContiguousStorageIfAvailable { buffer in
            var lines: [Substring] = []
            var start = text.startIndex
            var index = text.startIndex
            for byte in buffer {
                if byte == 10 {
                    lines.append(text[start..<index])
                    start = text.utf8.index(after: index)
                }
                index = text.utf8.index(after: index)
            }
            lines.append(text[start...])
            return lines
        }
    }

    private init<Line: Hashable>(a: [Line], b: [Line], maximumDetailedLines: Int, maximumDetailedProduct: Int, bounded: Bool) {
        var removed = Set<Int>(), inserted = Set<Int>()
        var conservative = false
        var regions = [(a.startIndex..<a.endIndex, b.startIndex..<b.endIndex)]
        while let (sourceRegion, targetRegion) = regions.popLast() {
            var aStart = sourceRegion.lowerBound, bStart = targetRegion.lowerBound
            var aEnd = sourceRegion.upperBound, bEnd = targetRegion.upperBound
            while aStart < aEnd, bStart < bEnd, a[aStart] == b[bStart] { aStart += 1; bStart += 1 }
            while aStart < aEnd, bStart < bEnd, a[aEnd - 1] == b[bEnd - 1] { aEnd -= 1; bEnd -= 1 }
            if aStart == aEnd { inserted.formUnion(bStart..<bEnd); continue }
            if bStart == bEnd { removed.formUnion(aStart..<aEnd); continue }
            let ac = aEnd - aStart, bc = bEnd - bStart
            let large = ac + bc > maximumDetailedLines || ac > max(0, maximumDetailedProduct) / bc
            if large {
                // Unique common lines form monotone anchors. Thousands of unchanged lines
                // between sparse edits become independent tiny comparisons, not one change.
                let anchors = Self.patienceAnchors(a, aStart..<aEnd, b, bStart..<bEnd)
                if !anchors.isEmpty {
                    var previousA = aStart, previousB = bStart
                    for (nextA, nextB) in anchors {
                        if previousA < nextA || previousB < nextB { regions.append((previousA..<nextA, previousB..<nextB)) }
                        previousA = nextA + 1; previousB = nextB + 1
                    }
                    if previousA < aEnd || previousB < bEnd { regions.append((previousA..<aEnd, previousB..<bEnd)) }
                    continue
                }
                if Set(a[aStart..<aEnd]).isDisjoint(with: Set(b[bStart..<bEnd])) {
                    removed.formUnion(aStart..<aEnd); inserted.formUnion(bStart..<bEnd); continue
                }
            }
            if large && bounded {
                conservative = true
                removed.formUnion(aStart..<aEnd); inserted.formUnion(bStart..<bEnd); continue
            }
            // Normal comparisons keep the exact edit path for repeated lines. Explicit
            // bounded comparisons may conservatively group an unanchored region.
            let difference = b[bStart..<bEnd].difference(from: a[aStart..<aEnd])
            for change in difference {
                switch change {
                case .remove(let offset, _, _): removed.insert(aStart + offset)
                case .insert(let offset, _, _): inserted.insert(bStart + offset)
                }
            }
        }
        sourceChangedLines = removed
        targetChangedLines = inserted
        usedConservativeFallback = conservative
        let unchangedA = a.indices.filter { !removed.contains($0) }
        let unchangedB = b.indices.filter { !inserted.contains($0) }
        let anchors = Array(zip(unchangedA, unchangedB))
        sourceToTarget = Self.mapping(count: a.count, otherCount: b.count, anchors: anchors)
        targetToSource = Self.mapping(count: b.count, otherCount: a.count, anchors: anchors.map { ($0.1, $0.0) })
    }

    private static func patienceAnchors<Line: Hashable>(_ a: [Line], _ ar: Range<Int>, _ b: [Line], _ br: Range<Int>) -> [(Int, Int)] {
        var positionsA: [Line: Int] = [:], positionsB: [Line: Int] = [:]
        for index in ar { positionsA[a[index]] = positionsA[a[index]] == nil ? index : -1 }
        for index in br { positionsB[b[index]] = positionsB[b[index]] == nil ? index : -1 }
        let pairs = ar.compactMap { index -> (Int, Int)? in
            guard positionsA[a[index]] == index, let target = positionsB[a[index]], target >= 0 else { return nil }
            return (index, target)
        }
        // Longest increasing target sequence, O(n log n), preserves source order.
        var tails: [Int] = [], previous = Array(repeating: -1, count: pairs.count)
        for index in pairs.indices {
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if pairs[tails[middle]].1 < pairs[index].1 { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        guard var index = tails.last else { return [] }
        var result: [(Int, Int)] = []
        while index >= 0 { result.append(pairs[index]); index = previous[index] }
        return result.reversed()
    }

    private static func mapping(count: Int, otherCount: Int, anchors: [(Int, Int)]) -> [Int] {
        var result = Array(repeating: 0, count: count)
        var position = 0
        var previous = (-1, -1)
        for next in anchors + [(count, otherCount)] {
            while position < next.0 {
                let fraction = Double(position - previous.0) / Double(next.0 - previous.0)
                let mapped = Double(previous.1) + fraction * Double(next.1 - previous.1)
                result[position] = min(max(Int(mapped.rounded()), 0), otherCount - 1)
                position += 1
            }
            if position < count { result[position] = next.1; position += 1 }
            previous = next
        }
        return result
    }
}
