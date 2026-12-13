import Foundation

public enum FileComparisonLimits { public static let previewBytes = 32 * 1024 * 1024 }
func hasUTF8TextPrefix(_ data: Data) -> Bool {
    guard !data.contains(0) else { return false }
    for trim in 0...min(3, data.count) {
        if ComparisonTextDecoder.decode(Data(data.dropLast(trim))).text != nil { return true }
    }
    return data.isEmpty
}

let comparisonLimit = 2 * 1024 * 1024
func missingContent() -> FileRevisionContent {
    FileRevisionContent(data: nil, text: nil, exists: false, isBinary: false, unavailableReason: nil)
}
func decodeComparisonContent(_ data: Data, reason: String? = nil) -> FileRevisionContent {
    let decoded = ComparisonTextDecoder.decode(data)
    let binary = decoded.isBinary
    let text = decoded.text
    var hasCRLF = false, hasLF = false, hasCR = false, previousCR = false
    if let text {
        for byte in text.utf8 {
            if previousCR { if byte == 10 { hasCRLF = true } else { hasCR = true } }
            if byte == 10 && !previousCR { hasLF = true }
            previousCR = byte == 13
        }
        if previousCR { hasCR = true }
    }
    let mixedEndings = [hasCRLF, hasLF, hasCR].filter { $0 }.count > 1
    let normalized = (hasCRLF || hasCR) ? text?.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : text
    return FileRevisionContent(data: data, text: normalized, exists: true, isBinary: binary,
        unavailableReason: reason ?? (mixedEndings ? "Files with mixed line endings are read-only." : data.count > comparisonLimit ? "Files larger than 2 MB are read-only." : decoded.readOnlyReason), byteCount: data.count)
}

extension FileRevisionContent {
    public func reinterpreting(as encoding: ComparisonEncoding) -> FileRevisionContent {
        guard let data, !isBinary, let text = ComparisonTextDecoder.decode(data, as: encoding) else { return self }
        let reason = ["Unknown text encoding is read-only.", "Invalid UTF-16 text is read-only."].contains(unavailableReason ?? "") ? nil : unavailableReason
        return FileRevisionContent(data: data, text: text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"), exists: exists, isBinary: false, unavailableReason: reason, gitMode: gitMode, objectID: objectID)
    }
}
