import Foundation

/// Recognizes TeX's same-line literal arguments. Backslashes inside the
/// argument are ordinary text, including when the delimiter is a backslash.
enum TeXVerbatim {
    private static let command = #"\verb"#.unicodeScalars

    static func openingDelimiter(at start: String.Index, in scalars: String.UnicodeScalarView,
                                 escapedTablePipes: Bool = false) -> String.Index? {
        guard scalars[start...].starts(with: command) else { return nil }
        var index = scalars.index(start, offsetBy: command.count)
        if index < scalars.endIndex, scalars[index] == "*" { index = scalars.index(after: index) }
        guard index < scalars.endIndex, isDelimiter(scalars[index]) else { return nil }
        if escapedTablePipes, scalars[index] == "\\" {
            let next = scalars.index(after: index)
            if next < scalars.endIndex, scalars[next] == "|" { return next }
        }
        return index
    }

    /// One reverse pass covers subsequent lookups even when failed math
    /// candidates revisit the same line or use distinct Unicode delimiters.
    static func closingDelimiters(in scalars: String.UnicodeScalarView,
                                  escapedTablePipes: Bool) -> [String.Index: String.Index] {
        var nearest: [Unicode.Scalar: String.Index] = [:]
        var closers: [String.Index: String.Index] = [:]
        for index in scalars.indices.reversed() {
            let scalar = scalars[index]
            if CharacterSet.newlines.contains(scalar) { nearest.removeAll(); continue }
            guard isDelimiter(scalar) else { continue }
            if let close = nearest[scalar], index > scalars.startIndex {
                var prefixEnd = scalars.index(before: index)
                if escapedTablePipes, scalar == "|", scalars[prefixEnd] == "\\", prefixEnd > scalars.startIndex {
                    prefixEnd = scalars.index(before: prefixEnd)
                }
                if scalars[prefixEnd] == "*", prefixEnd > scalars.startIndex {
                    prefixEnd = scalars.index(before: prefixEnd)
                }
                if let start = scalars.index(prefixEnd, offsetBy: 1 - command.count, limitedBy: scalars.startIndex),
                   openingDelimiter(at: start, in: scalars, escapedTablePipes: escapedTablePipes) == index {
                    closers[index] = close
                }
            }
            nearest[scalar] = index
        }
        return closers
    }

    private static func isDelimiter(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.properties.isAlphabetic && !scalar.properties.isWhitespace
    }
}
