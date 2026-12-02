import Foundation

/// File drafts and editor ranges depend on the stored Unicode code units.
enum FileText {
    static func matches(_ text: String?, _ expected: String?) -> Bool {
        guard let text, let expected else { return text == nil && expected == nil }
        let lhs = text.utf8, rhs = expected.utf8
        if let result = lhs.withContiguousStorageIfAvailable({ left in
            rhs.withContiguousStorageIfAvailable { right in
                guard left.count == right.count else { return false }
                guard let leftAddress = left.baseAddress, let rightAddress = right.baseAddress else { return left.isEmpty }
                return leftAddress == rightAddress || memcmp(leftAddress, rightAddress, left.count) == 0
            }
        }), let result {
            return result
        }
        return lhs.elementsEqual(rhs)
    }

    static func matches(_ texts: [String], _ expected: [String]) -> Bool {
        texts.elementsEqual(expected, by: { matches($0, $1) })
    }
}
