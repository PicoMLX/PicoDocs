//
//  MarkdownTableCell.swift
//  PicoDocs
//
//  Escaping/unescaping for pipe-table cell values, shared by the converters that
//  produce Markdown tables (Word, spreadsheet, CSV, HTML) and the renderer that
//  re-parses them, so cell values round-trip. Both the backslash and the pipe
//  delimiter are structural, so backslash is escaped first and the pipe second
//  (and unescaped in the same order), letting a literal `\` or `|` survive.
//

import Foundation

enum MarkdownTableCell {
    static func escapeCanonicalPipes(_ text: String) -> String {
        MarkdownLiteral.escapeStructural(text, characters: "|")
    }

    static func decodeBreaks(_ text: String, breakText: String = "\n") -> String {
        var brackets = 0, destinationDepth = 0, angleDestination = false
        return mapCodeSpans(text, code: { codePipes($0, encoding: false) }, math: { codePipes($0, encoding: false) },
                            escapedTablePipes: true, plain: { plain in
            var output = "", index = plain.startIndex
            while index < plain.endIndex {
                let character = plain[index]
                let next = plain.index(after: index)
                if character == "\\" {
                    output.append(character); index = next
                    if index < plain.endIndex { output.append(plain[index]); index = plain.index(after: index) }
                    continue
                }
                if destinationDepth > 0 {
                    if angleDestination {
                        if character == ">" { angleDestination = false }
                    } else {
                        if character == "<", destinationDepth == 1 { angleDestination = true }
                        else if character == "(" { destinationDepth += 1 }
                        else if character == ")" { destinationDepth -= 1 }
                    }
                } else if character == "[" { brackets += 1 }
                else if character == "]", brackets > 0 {
                    brackets -= 1
                    if next < plain.endIndex, plain[next] == "(" {
                        destinationDepth = 1; output += "]("; index = plain.index(after: next); continue
                    }
                } else if plain[index...].hasPrefix("<br>") {
                    output += breakText; index = plain.index(index, offsetBy: 4); continue
                }
                output.append(character); index = next
            }
            return output
        })
    }

    static func inlineText(_ text: String, breakText: String = "\n", inline: (String) throws -> String) rethrows -> String {
        let protected = protectBreakSentinels(text)
        return restoreBreakSentinels(try inline(decodeBreaks(protected, breakText: breakToken)), breakText: breakText, html: breakText == "<br>")
    }

    static func protectBreakSentinels(_ text: String) -> String {
        var output = ""
        for scalar in text.unicodeScalars {
            output.unicodeScalars.append(scalar)
            if scalar == "\u{E042}" { output.unicodeScalars.append(scalar) }
        }
        return output
    }

    static func restoreBreakSentinels(_ text: String, breakText: String, html: Bool = false) -> String {
        let scalars = text.unicodeScalars
        var output = "", index = scalars.startIndex, inTag = false
        while index < scalars.endIndex {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            if scalar == "\u{E042}", index < scalars.endIndex {
                let next = scalars[index]
                if next == "\u{E042}" || next == "\u{E044}" {
                    if next == "\u{E042}" { output.unicodeScalars.append(scalar) }
                    else { output += html && inTag ? "&#10;" : breakText }
                    index = scalars.index(after: index)
                    continue
                }
            }
            if html {
                if scalar == "<" { inTag = true }
                else if scalar == ">" { inTag = false }
            }
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    static let breakToken = "\u{E042}\u{E044}"

    static func escapeLiteral(_ text: String, punctuation: String) -> String {
        MarkdownLiteral.escapePunctuation(text, characters: punctuation)
    }

    /// Transform literal inline spans separately from ordinary Markdown. A math
    /// transform receives the complete expression, including its delimiters.
    static func mapCodeSpans(_ text: String, keepDelimiters: Bool = true, code: (String) -> String,
                             math: ((String) -> String)? = nil, escapedTablePipes: Bool = false,
                             scanMetrics: ScanMetrics? = nil, plain: (String) -> String) -> String {
        let scalars = text.unicodeScalars
        let canContainMath = math != nil && scalars.contains("$")
        guard canContainMath || scalars.contains("`") else { return plain(text) }
        var index = scalars.startIndex, plainStart = index
        var destinationEnd = index
        var nestedMathEnd = index
        var displayCommentEnd = index
        var labelDepth = 0
        var lookahead = InlineLookahead(scalars: scalars, escapedTablePipes: escapedTablePipes, metrics: scanMetrics)
        var output = ""
        // Only the last run of each distinct length is needed to rule out
        // unmatched openers. Successful searches then consume disjoint spans,
        // keeping both passes linear without retaining every character/run.
        var lastRun: [Int: String.Index] = [:]
        var scan = scalars.startIndex
        while scan < scalars.endIndex {
            guard scalars[scan] == "`" else { scan = scalars.index(after: scan); continue }
            let start = scan
            var length = 0
            while scan < scalars.endIndex, scalars[scan] == "`" { length += 1; scan = scalars.index(after: scan) }
            lastRun[length] = start
        }
        while index < scalars.endIndex {
            if canContainMath, index >= destinationEnd {
                if scalars[index] == "[" { labelDepth += 1 }
                if scalars[index] == "]", labelDepth > 0 {
                    labelDepth -= 1
                    destinationEnd = inlineDestinationEnd(after: index, in: scalars, lookahead: &lookahead) ?? index
                }
            }
            if scalars[index] == "\\" {
                if let end = lookahead.afterVisitedVerbatim(at: index) {
                    index = end
                    continue
                }
                index = scalars.index(after: index)
                if index < scalars.endIndex { index = scalars.index(after: index) }
                continue
            }
            if canContainMath, index >= destinationEnd, scalars[index] == "<",
               let end = MarkdownAutolink.end(startingAt: index, in: scalars) {
                index = end
                continue
            }
            if canContainMath, scalars[index] == "{", let end = lookahead.afterVisitedGroup(at: index) {
                nestedMathEnd = max(nestedMathEnd, end)
            }
            if canContainMath, scalars[index] == "%", let end = lookahead.afterVisitedDisplayComment(at: index) {
                displayCommentEnd = max(displayCommentEnd, end)
            }
            if let math, canContainMath, scalars[index] == "$", index >= destinationEnd, index >= nestedMathEnd {
                let opener = index
                repeat { index = scalars.index(after: index) } while index < scalars.endIndex && scalars[index] == "$"
                let width = scalars.distance(from: opener, to: index)
                if width <= 2, width != 2 || opener >= displayCommentEnd, let end = mathSpanEnd(
                    contentStart: index, width: width, in: scalars, enclosingLabel: labelDepth > 0, lookahead: &lookahead
                ) {
                    output += plain(String(text[plainStart..<opener])) + math(String(text[opener..<end]))
                    index = end
                    plainStart = index
                }
                continue
            }
            guard scalars[index] == "`" else { index = scalars.index(after: index); continue }
            let opener = index
            var length = 0
            while index < scalars.endIndex, scalars[index] == "`" { length += 1; index = scalars.index(after: index) }
            let contentStart = index
            guard let last = lastRun[length], last > opener else { continue }
            var search = index, closing: (String.Index, String.Index)?
            while search < scalars.endIndex {
                guard scalars[search] == "`" else { search = scalars.index(after: search); continue }
                let start = search
                var count = 0
                while search < scalars.endIndex, scalars[search] == "`" { count += 1; search = scalars.index(after: search) }
                if count == length { closing = (start, search); break }
            }
            guard let (close, afterClose) = closing else { continue }
            output += plain(String(text[plainStart..<opener]))
            let delimiter = keepDelimiters ? String(text[opener..<contentStart]) : ""
            output += delimiter + code(String(text[contentStart..<close])) + delimiter
            index = afterClose; plainStart = index
        }
        return output + plain(String(text[plainStart...]))
    }

    static func mathSpanEnd(
        contentStart: String.Index, width: Int, in scalars: String.UnicodeScalarView, enclosingLabel: Bool, lookahead: inout InlineLookahead
    ) -> String.Index? {
        guard contentStart < scalars.endIndex else { return nil }
        let first = scalars[contentStart]
        let display = width == 2
        guard !first.properties.isWhitespace || (display && CharacterSet.newlines.contains(first)) else { return nil }
        var index = contentStart
        var bracketDepth = 0
        var destinationEnd = contentStart
        var argumentEnd = contentStart
        var commentEnd = contentStart
        while index < scalars.endIndex {
            lookahead.metrics?.mathScalars += 1
            let scalar = scalars[index]
            let next = scalars.index(after: index)
            if !display, CharacterSet.newlines.contains(scalar) { return nil }
            if index < commentEnd {
                // A surrounding Markdown link still owns its closing bracket.
                if bracketDepth == 0, scalar == "]", next < commentEnd, scalars[next] == "(" { return nil }
                index = next
                continue
            }
            if display, scalar == "%" {
                commentEnd = lookahead.consumeDisplayComment(at: index)
                if !enclosingLabel { index = commentEnd; continue }
                index = next
                continue
            }
            if scalar == "\\", let end = lookahead.consumeVerbatim(at: index) {
                index = end
                continue
            }
            if display, scalar == "\\", next < scalars.endIndex, scalars[next] == "%" {
                index = scalars.index(after: next)
                continue
            }
            if scalar == "\\", next < scalars.endIndex, "$\\[]{}`".unicodeScalars.contains(scalars[next]) {
                index = scalars.index(after: next)
                continue
            }
            if scalar == "{", index >= argumentEnd, let end = lookahead.consumeTeXGroup(at: index, allowsNewlines: display) {
                argumentEnd = end
                // Inside a link label, honor its actual closing bracket.
                if !enclosingLabel { index = end; continue }
            }
            if scalar == "<", index >= argumentEnd, MarkdownAutolink.end(startingAt: index, in: scalars) != nil {
                // A would-be equation cannot use a dollar inside a real link as its closer.
                return nil
            }
            if scalar == "`", index >= argumentEnd { return nil }
            if index >= destinationEnd {
                if scalar == "[" { bracketDepth += 1 }
                if scalar == "]" {
                    if bracketDepth > 0 {
                        bracketDepth -= 1
                        destinationEnd = inlineDestinationEnd(after: index, in: scalars, lookahead: &lookahead) ?? index
                    } else if enclosingLabel, next < scalars.endIndex, scalars[next] == "(" {
                        return nil
                    }
                }
            }
            guard scalar == "$", index >= argumentEnd else { index = next; continue }
            let close = index
            repeat { index = scalars.index(after: index) } while index < scalars.endIndex && scalars[index] == "$"
            guard scalars.distance(from: close, to: index) == width else { continue }
            // Brackets opened inside the equation are literal. Only reject a
            // would-be math closer buried in a possible link destination.
            guard close >= destinationEnd else { return nil }
            // Stop at the next matching run even when it opens another span.
            // This avoids searching through repeated malformed spans and prices.
            let beforeClose = scalars[scalars.index(before: close)]
            if display, CharacterSet.newlines.contains(beforeClose) {
                // A delimiter on its own line must not be the next block's opener.
                var tail = index
                while tail < scalars.endIndex, scalars[tail] == " " || scalars[tail] == "\t" { tail = scalars.index(after: tail) }
                guard tail == scalars.endIndex || CharacterSet.newlines.contains(scalars[tail]),
                      scalars[contentStart..<close].contains(where: { !$0.properties.isWhitespace }) else { return nil }
            } else if beforeClose.properties.isWhitespace {
                return nil
            }
            guard index == scalars.endIndex || !CharacterSet.decimalDigits.contains(scalars[index]) else { return nil }
            return index
        }
        return nil
    }

    static func isTeXControlLetter(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && CharacterSet.letters.contains(scalar)
    }

    static func followsTeXControlWord(_ boundary: String.Index, from start: String.Index, in scalars: String.UnicodeScalarView) -> Bool {
        var index = boundary
        while index > start {
            let previous = scalars.index(before: index)
            guard isTeXControlLetter(scalars[previous]) else { break }
            index = previous
        }
        guard index < boundary else { return false }
        var escaped = false
        while index > start {
            index = scalars.index(before: index)
            guard scalars[index] == "\\" else { break }
            escaped.toggle()
        }
        return escaped
    }

    private static func inlineDestinationEnd(after label: String.Index, in scalars: String.UnicodeScalarView, lookahead: inout InlineLookahead) -> String.Index? {
        var index = scalars.index(after: label)
        guard index < scalars.endIndex, scalars[index] == "(" else { return nil }
        index = scalars.index(after: index)
        while index < scalars.endIndex, scalars[index].properties.isWhitespace { index = scalars.index(after: index) }
        guard index < scalars.endIndex else { return nil }
        let angle = scalars[index] == "<"
        if angle { index = scalars.index(after: index) }
        var depth = 1
        while index < scalars.endIndex {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            if CharacterSet.newlines.contains(scalar) { return nil }
            if scalar == "\\", index < scalars.endIndex {
                index = scalars.index(after: index)
                continue
            }
            if angle {
                if scalar == ">" { return inlineDestinationTail(from: index, in: scalars, lookahead: &lookahead) }
                if scalar == "<" { return nil }
                continue
            }
            if scalar.properties.isWhitespace {
                guard depth == 1 else { return nil }
                return inlineDestinationTail(from: index, in: scalars, lookahead: &lookahead)
            }
            switch scalar {
            case "(": depth += 1
            case ")":
                depth -= 1
                if depth == 0 { return index }
            case "]":
                if index < scalars.endIndex, scalars[index] == "(" { return nil }
            default: break
            }
        }
        return nil
    }

    private static func inlineDestinationTail(from start: String.Index, in scalars: String.UnicodeScalarView, lookahead: inout InlineLookahead) -> String.Index? {
        var index = start
        while index < scalars.endIndex, scalars[index].properties.isWhitespace { index = scalars.index(after: index) }
        guard index < scalars.endIndex else { return nil }
        if scalars[index] == ")" { return index }
        let title = scalars[index]
        guard "\"'(".unicodeScalars.contains(title) else { return nil }
        let closing: Unicode.Scalar = title == "(" ? ")" : title
        guard let close = lookahead.titleClose(from: scalars.index(after: index), delimiter: closing) else { return nil }
        let tail = lookahead.afterWhitespace(from: scalars.index(after: close))
        return tail < scalars.endIndex && scalars[tail] == ")" ? tail : nil
    }

    final class ScanMetrics {
        fileprivate(set) var inspectedScalars = 0
        fileprivate(set) var mathScalars = 0
    }

    struct InlineLookahead {
        private struct TeXGroup {
            let end: String.Index
            let multiline: Bool
        }

        private struct Checkpoint {
            var doubleQuote: String.Index?
            var singleQuote: String.Index?
            var parenthesis: String.Index?
            var nextNonWhitespace: String.Index?

            func close(_ delimiter: Unicode.Scalar) -> String.Index? {
                switch delimiter {
                case "\"": return doubleQuote
                case "'": return singleQuote
                default: return parenthesis
                }
            }
        }

        let scalars: String.UnicodeScalarView
        let metrics: ScanMetrics?
        private let escapedTablePipes: Bool
        private var checkpoints: [String.Index: Checkpoint]?
        private var verbatimClosers: [String.Index: String.Index]?
        private var visitedVerbatim: [String.Index: String.Index] = [:]
        private var visitedDisplayComments: [String.Index: String.Index] = [:]
        private var inlineTeXGroups: [String.Index: TeXGroup]?
        private var displayTeXGroups: [String.Index: TeXGroup]?
        private var visitedGroups: [String.Index: String.Index] = [:]
        private(set) var furthestVisitedGroupEnd: String.Index?

        init(scalars: String.UnicodeScalarView, escapedTablePipes: Bool = false, metrics: ScanMetrics? = nil) {
            self.scalars = scalars
            self.escapedTablePipes = escapedTablePipes
            self.metrics = metrics
        }

        mutating func consumeVerbatim(at command: String.Index) -> String.Index? {
            if let end = visitedVerbatim[command] { return end }
            guard let end = verbatimEnd(at: command) else { return nil }
            visitedVerbatim[command] = end
            return end
        }

        private mutating func verbatimEnd(at command: String.Index) -> String.Index? {
            guard let delimiter = TeXVerbatim.openingDelimiter(at: command, in: scalars,
                                                               escapedTablePipes: escapedTablePipes) else { return nil }
            if verbatimClosers == nil {
                verbatimClosers = TeXVerbatim.closingDelimiters(in: scalars, escapedTablePipes: escapedTablePipes)
            }
            guard let close = verbatimClosers?[delimiter] else { return nil }
            return scalars.index(after: close)
        }

        /// A failed equation must not restart at dollars in verbatim tokens
        /// it already recognized, then traverse their suffix for each one.
        func afterVisitedVerbatim(at command: String.Index) -> String.Index? {
            visitedVerbatim[command]
        }

        mutating func consumeDisplayComment(at marker: String.Index) -> String.Index {
            if let end = visitedDisplayComments[marker] { return end }
            let end = commentEnd(at: marker)
            visitedDisplayComments[marker] = end
            return end
        }

        func afterVisitedDisplayComment(at marker: String.Index) -> String.Index? {
            visitedDisplayComments[marker]
        }

        private func commentEnd(at marker: String.Index) -> String.Index {
            var index = scalars.index(after: marker)
            while index < scalars.endIndex, !CharacterSet.newlines.contains(scalars[index]) {
                metrics?.mathScalars += 1
                index = scalars.index(after: index)
            }
            return index
        }

        mutating func consumeTeXGroup(at open: String.Index, allowsNewlines: Bool) -> String.Index? {
            if (allowsNewlines ? displayTeXGroups : inlineTeXGroups) == nil {
                guard MarkdownTableCell.followsTeXControlWord(open, from: scalars.startIndex, in: scalars) else { return nil }
                let groups = makeTeXGroups(ignoresComments: allowsNewlines)
                if allowsNewlines { displayTeXGroups = groups }
                else { inlineTeXGroups = groups }
            }
            guard let group = (allowsNewlines ? displayTeXGroups : inlineTeXGroups)?[open],
                  allowsNewlines || !group.multiline else { return nil }
            visitedGroups[open] = group.end
            furthestVisitedGroupEnd = max(furthestVisitedGroupEnd ?? group.end, group.end)
            return group.end
        }

        /// After a failed math candidate, suppress only nested math openers.
        /// The outer walker still recognizes ordinary code and links here.
        func afterVisitedGroup(at open: String.Index) -> String.Index? {
            visitedGroups[open]
        }

        /// Pair command arguments once. An unmatched brace cannot cause every
        /// apparent dollar opener to rescan the rest of the document.
        private mutating func makeTeXGroups(ignoresComments: Bool) -> [String.Index: TeXGroup] {
            var groups: [String.Index: TeXGroup] = [:]
            var commandOpens: [(index: String.Index, depth: Int, line: Int)] = []
            var index = scalars.startIndex, depth = 0, line = 0
            while index < scalars.endIndex {
                metrics?.mathScalars += 1
                let scalar = scalars[index]
                let next = scalars.index(after: index)
                switch scalar {
                case "\\":
                    if let end = verbatimEnd(at: index) { index = end; continue }
                    if next < scalars.endIndex, "\\{}%".unicodeScalars.contains(scalars[next]) {
                        index = scalars.index(after: next)
                        continue
                    }
                case "%" where ignoresComments && !commandOpens.isEmpty:
                    index = commentEnd(at: index)
                    continue
                case "{":
                    depth += 1
                    if MarkdownTableCell.followsTeXControlWord(index, from: scalars.startIndex, in: scalars) {
                        commandOpens.append((index, depth, line))
                    }
                case "}" where depth > 0:
                    if let open = commandOpens.last, open.depth == depth {
                        groups[open.index] = TeXGroup(end: next, multiline: open.line != line)
                        commandOpens.removeLast()
                    }
                    depth -= 1
                default:
                    if CharacterSet.newlines.contains(scalar) { line += 1 }
                }
                index = next
            }
            return groups
        }

        /// Every title lookup crosses at most one sparse checkpoint interval,
        /// even if failed links share a closer or trailing whitespace.
        mutating func titleClose(from start: String.Index, delimiter: Unicode.Scalar) -> String.Index? {
            if checkpoints == nil { checkpoints = makeCheckpoints() }
            let newlines = CharacterSet.newlines
            var escaped = false
            var index = start
            while index < scalars.endIndex {
                // The title starts after its opening delimiter, so global
                // backslash parity agrees with this local scan.
                if let checkpoint = checkpoints?[index] { return checkpoint.close(delimiter) }
                metrics?.inspectedScalars += 1
                let scalar = scalars[index]
                if !escaped {
                    if newlines.contains(scalar) { return nil }
                    if scalar == delimiter { return index }
                }
                escaped = !escaped && scalar == "\\"
                index = scalars.index(after: index)
            }
            return nil
        }

        func afterWhitespace(from start: String.Index) -> String.Index {
            var index = start
            while index < scalars.endIndex {
                if let checkpoint = checkpoints?[index] { return checkpoint.nextNonWhitespace ?? scalars.endIndex }
                metrics?.inspectedScalars += 1
                if !scalars[index].properties.isWhitespace { return index }
                index = scalars.index(after: index)
            }
            return index
        }

        private func makeCheckpoints() -> [String.Index: Checkpoint] {
            let newlines = CharacterSet.newlines
            let delimiters = "\"')".unicodeScalars
            var result: [String.Index: Checkpoint] = [:]
            var next = Checkpoint()
            for (offset, index) in scalars.indices.reversed().enumerated() {
                metrics?.inspectedScalars += 1
                let scalar = scalars[index]
                if !scalar.properties.isWhitespace { next.nextNonWhitespace = index }
                let newline = newlines.contains(scalar)
                if newline || delimiters.contains(scalar) {
                    var escaped = false
                    var prior = index
                    while prior > scalars.startIndex {
                        prior = scalars.index(before: prior)
                        metrics?.inspectedScalars += 1
                        guard scalars[prior] == "\\" else { break }
                        escaped.toggle()
                    }
                    if !escaped {
                        switch scalar {
                        case "\"": next.doubleQuote = index
                        case "'": next.singleQuote = index
                        case ")": next.parenthesis = index
                        default:
                            next = Checkpoint(nextNonWhitespace: next.nextNonWhitespace)
                        }
                    }
                }
                if offset.isMultiple(of: 256) { result[index] = next }
            }
            return result
        }
    }

    /// Add table structure to already canonical inline Markdown without doubling
    /// prose escapes or changing literal backslashes inside code.
    static func escapeCanonicalDelimiters(_ text: String) -> String {
        mapCodeSpans(text, code: { codePipes($0, encoding: true) }, math: { codePipes($0, encoding: true) }, plain: { MarkdownLiteral.escapeStructural($0, characters: "|") })
    }

    /// Only runs immediately before pipes need a table layer inside code.
    /// Backslashes elsewhere are source text and must remain untouched.
    static func codePipes(_ text: String, encoding: Bool) -> String {
        var output = "", slashes = 0
        for character in text.unicodeScalars {
            if character == "\\" { slashes += 1; continue }
            let count: Int
            if character == "|" {
                count = encoding ? slashes * 2 + 1 : (slashes.isMultiple(of: 2) ? slashes : (slashes - 1) / 2)
            } else { count = slashes }
            output += String(repeating: "\\", count: count)
            output.unicodeScalars.append(character); slashes = 0
        }
        return output + String(repeating: "\\", count: slashes)
    }

    static func decodeCodePipes(_ text: String) -> String {
        mapCodeSpans(text, code: { codePipes($0, encoding: false) }, math: { codePipes($0, encoding: false) },
                     escapedTablePipes: true, plain: { $0 })
    }


    /// Escapes the characters that are structural in a pipe-table cell: a literal
    /// backslash (`\` -> `\\`, done first) and the pipe delimiter (`|` -> `\|`).
    /// Newlines are handled separately by callers (some join with spaces, some
    /// with `<br>`).
    static func escapeDelimiters(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "|", with: "\\|")
    }

    /// Inverse of `escapeDelimiters`: turns `\\` back into `\` and `\|` into `|`,
    /// leaving any other backslash sequence untouched (so a stray `\x` from a
    /// non-escaping source isn't corrupted).
    static func unescape(_ value: String) -> String {
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(after: index)
            if value[index] == "\\", next < value.endIndex, value[next] == "\\" || value[next] == "|" {
                result.append(value[next])
                index = value.index(after: next)
            } else {
                result.append(value[index])
                index = next
            }
        }
        return result
    }
}
