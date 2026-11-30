import Foundation

/// The angle-bracket address grammar used by the renderer's OCR projection.
enum MarkdownAutolink {
    static let pattern = #"<([A-Za-z][A-Za-z0-9+.-]{1,31}:[^<> \t\r\n]+|[A-Za-z0-9.!#$%&'*+/=?^_{|}~-]+@[A-Za-z0-9.-]+)>"#
    private static let regex = try! NSRegularExpression(pattern: pattern)

    static func end(startingAt opening: String.Index, in scalars: String.UnicodeScalarView) -> String.Index? {
        // A second '<' or ASCII whitespace ends any possible match. Probe
        // only this candidate so repeated malformed openers stay bounded.
        var index = scalars.index(after: opening)
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == ">" {
                let end = scalars.index(after: index)
                let candidate = String(scalars[opening..<end])
                let range = NSRange(location: 0, length: candidate.utf16.count)
                return regex.firstMatch(in: candidate, options: .anchored, range: range) == nil ? nil : end
            }
            if "< \t\r\n".unicodeScalars.contains(scalar) { return nil }
            index = scalars.index(after: index)
        }
        return nil
    }
}
