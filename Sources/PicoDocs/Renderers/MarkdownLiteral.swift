import Foundation

/// Protect literal source text from being reinterpreted as nested Markdown blocks.
enum MarkdownLiteral {
    /// An HTML comment records a native list restart. It also
    /// separates lists in ordinary Markdown renderers without adding visible text.
    static let listRestartBoundary = "<!-- PicoDocs:list-restart -->"

    static func codeFence(_ text: String, minimum: Int, checkCancellation: () throws -> Void) rethrows -> String {
        var longest = 0, run = 0
        for (index, character) in text.enumerated() {
            if index.isMultiple(of: 4096) { try checkCancellation() }
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        return String(repeating: "`", count: max(minimum, longest + 1))
    }

    /// CommonMark removes one surrounding space from nonblank code spans.
    static func inlineCode(_ text: String) -> String {
        let fence = codeFence(text, minimum: 1, checkCancellation: {})
        let paddedContent = text.hasPrefix(" ") && text.hasSuffix(" ") && text.contains { $0 != " " }
        let padding = text.hasPrefix("`") || text.hasSuffix("`") || paddedContent ? " " : ""
        return fence + padding + text + padding + fence
    }

    static func escapePunctuation(_ text: String, characters: String) -> String {
        var output = ""
        for scalar in text.unicodeScalars {
            if characters.unicodeScalars.contains(scalar) { output.append("\\") }
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    /// Verbatim converters predate canonical Markdown escaping. Protect their
    /// literal backslashes before the renderer decodes generated escapes.
    static func escapeBackslashes(_ text: String, paragraphEndLines: Set<Int> = [], structuralText: String? = nil) -> String {
        transformVerbatim(text, paragraphEndLines: paragraphEndLines, structuralText: structuralText,
                          plain: escapeProseBackslashes, tableCode: { MarkdownTableCell.codePipes($0, encoding: true) })
    }

    /// Native text may contain dollar pairs. Keep recognized math-like text
    /// literal after projecting styles and backslashes into Markdown.
    static func escapeLiteralMath(_ text: String) -> String {
        guard text.utf8.contains(0x24) else { return text }
        return transformVerbatim(text, paragraphEndLines: [], structuralText: nil,
                                 plain: { $0 }, tableCode: { $0 }, math: { escapeStructural($0, characters: "$") })
    }

    private static func transformVerbatim(_ text: String, paragraphEndLines: Set<Int>, structuralText: String?,
                                          plain: (String) -> String, tableCode: (String) -> String,
                                          math: ((String) -> String)? = nil) -> String {
        var openingFence: (character: Character, length: Int)?
        var inFence: Bool { openingFence != nil }
        var fenceList: (base: Int, content: Int)?
        var inNote = false
        var lists: [(base: Int, content: Int)] = []
        var followsBlank = false
        var prose = ""
        var output = ""
        func flushProse() {
            output += MarkdownTableCell.mapCodeSpans(prose, code: { $0 }, math: math, plain: plain)
            prose = ""
        }
        let lines = text.components(separatedBy: "\n")
        let renderedLines = structuralText?.components(separatedBy: "\n") ?? lines
        let structuralLines = renderedLines.count == lines.count ? renderedLines : lines
        var followedByNoteContinuation = Array(repeating: false, count: lines.count)
        var nextIsIndented = false
        for index in lines.indices.reversed() {
            followedByNoteContinuation[index] = nextIsIndented
            if !structuralLines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                nextIsIndented = structuralLines[index].hasPrefix("    ") || structuralLines[index].hasPrefix("\t")
            }
        }
        var displayMath = math == nil ? nil : MarkdownBlockParser.DisplayMathBlocks(text)
        var nextDisplayLine = 0
        for (index, line) in lines.enumerated() {
            if index < nextDisplayLine { continue }
            let structure = structuralLines[index]
            let blank = structure.trimmingCharacters(in: .whitespaces).isEmpty
            if inFence, let container = fenceList, !blank,
               !MarkdownBlockParser.literalListContains(structure, base: container.base, content: container.content, afterBlank: followsBlank) {
                openingFence = nil; fenceList = nil
            }
            // Footnote extraction joins continued paragraphs into one inline value.
            if !inFence, inNote, structure.hasPrefix("    ") || structure.hasPrefix("\t") || (blank && followedByNoteContinuation[index]) {
                prose += line
                if index < lines.count - 1 { prose += "\n" }
                continue
            }
            if !inFence, !blank {
                if inNote, !structure.hasPrefix("    "), !structure.hasPrefix("\t") {
                    flushProse(); inNote = false
                }
                if MarkdownBlockParser.literalFootnoteDefinition(structure) { inNote = true }
                var exitedList = false
                while let last = lists.last, !MarkdownBlockParser.literalListContains(structure, base: last.base, content: last.content, afterBlank: followsBlank) {
                    lists.removeLast(); exitedList = true
                }
                if exitedList { flushProse() }
                if let item = MarkdownBlockParser.literalListIndent(structuralLines, index: index) { lists.append(item) }
            }
            followsBlank = blank
            if let candidate = MarkdownBlockParser.fence(structure.trimmingCharacters(in: .whitespaces)) ?? (!inFence ? MarkdownBlockParser.listFence(structure) : nil) {
                flushProse()
                if let opening = openingFence {
                    if MarkdownBlockParser.closesFence(structure, opening: opening) { openingFence = nil }
                } else { openingFence = candidate }
                fenceList = inFence ? lists.last : nil
                output += line
                if index < lines.count - 1 { output += "\n" }
            } else if inFence {
                output += line
                if index < lines.count - 1 { output += "\n" }
            } else if let math, let end = displayMath?.end(startingAt: index, lines: lines) {
                // The block parser recognizes display TeX across blank lines.
                flushProse()
                output += math(lines[index..<end].joined(separator: "\n"))
                if end < lines.count { output += "\n" }
                nextDisplayLine = end
            } else if line.trimmingCharacters(in: .whitespaces) == listRestartBoundary {
                // Literal imports must not accidentally create an internal block boundary.
                flushProse()
                let content = line.drop { $0 == " " || $0 == "\t" }
                output += String(line[..<content.startIndex]) + "\\" + content
                if index < lines.count - 1 { output += "\n" }
            } else if structure.trimmingCharacters(in: .whitespaces).isEmpty {
                // Inline spans stop at paragraph boundaries; fences retain state.
                flushProse()
                output += line
                if index < lines.count - 1 { output += "\n" }
            } else if structure.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                flushProse()
                var cell = "", escaped = false
                func flushCell() {
                    output += MarkdownTableCell.mapCodeSpans(cell, code: tableCode, math: math, plain: plain)
                    cell = ""
                }
                for character in line {
                    if character == "|", !escaped { flushCell(); output.append(character) }
                    else { cell.append(character) }
                    escaped = character == "\\" && !escaped
                }
                flushCell()
                if index < lines.count - 1 { output += "\n" }
            } else {
                let boundary = MarkdownBlockParser.literalBlockBoundary(structure)
                if boundary.starts || MarkdownBlockParser.literalListIndent(structuralLines, index: index) != nil { flushProse() }
                prose += line
                if index < lines.count - 1 { prose += "\n" }
                if boundary.ends || paragraphEndLines.contains(index) { flushProse() }
            }
        }
        flushProse()
        return output
    }

    private static func escapeProseBackslashes(_ text: String) -> String {
        var output = "", slashes = 0
        for character in text.unicodeScalars {
            if character == "\\" { slashes += 1; continue }
            let keepsEscape = slashes % 2 == 1 && #"`*_{}[]<>()#+-.!|~"#.unicodeScalars.contains(character)
            output += String(repeating: "\\", count: slashes * 2 + (keepsEscape ? 1 : 0))
            output.unicodeScalars.append(character); slashes = 0
        }
        return output + String(repeating: "\\", count: slashes * 2)
    }

    /// Add only missing escapes to already canonical inline Markdown.
    static func escapeStructural(_ text: String, characters: String) -> String {
        var output = "", slashes = 0
        for character in text.unicodeScalars {
            if characters.unicodeScalars.contains(character), slashes.isMultiple(of: 2) { output += "\\" }
            output.unicodeScalars.append(character)
            slashes = character == "\\" ? slashes + 1 : 0
        }
        return output
    }

    /// Count added backslashes while retaining source
    /// UTF-16 indices, so styled runs can share whole-document code context.
    static func backslashEscapeCounts(_ text: String, paragraphSeparators: Set<UInt16> = [], softSeparators: Set<UInt16> = [], structuralText: String? = nil) -> [Int] {
        escapeProjection(text, boundaries: [], paragraphSeparators: paragraphSeparators, softSeparators: softSeparators, structuralText: structuralText).after
    }

    /// Keep inserted escapes beside their source character across style and link runs.
    static func escapeProjection(_ text: String, boundaries: Set<Int>, paragraphSeparators: Set<UInt16> = [], softSeparators: Set<UInt16> = [], structuralText: String? = nil, literalMath: Bool = false) -> (after: [Int], before: Set<Int>) {
        let source = Array(text.utf16)
        // Replacing each separator with one LF preserves UTF-16 source offsets.
        let separators = paragraphSeparators.union(softSeparators)
        var paragraphEndLines: Set<Int> = [], line = 0
        for unit in source where unit == 0x0A || separators.contains(unit) {
            if paragraphSeparators.contains(unit) { paragraphEndLines.insert(line) }
            line += 1
        }
        let context = String(decoding: source.map { separators.contains($0) ? 0x0A : $0 }, as: UTF16.self)
        let projected = escapeBackslashes(context, paragraphEndLines: paragraphEndLines, structuralText: structuralText)
        let escaped = Array((literalMath ? escapeLiteralMath(projected) : projected).utf16)
        var counts = Array(repeating: 0, count: source.count)
        var i = 0, j = 0
        var before: Set<Int> = []
        while i < source.count {
            if source[i] != 0x5C, j < escaped.count, escaped[j] == 0x5C {
                before.insert(i); j += 1
            }
            if source[i] == 0x5C {
                let start = i, escapedStart = j
                while i < source.count, source[i] == 0x5C { i += 1 }
                while j < escaped.count, escaped[j] == 0x5C { j += 1 }
                let added = j - escapedStart - (i - start)
                if added > 0 {
                    // Keep each source slash paired with its own escape copy, so
                    // generated style/link delimiters cannot split the pair.
                    for index in start..<i { counts[index] = 1 }
                    counts[i - 1] += added - (i - start)
                }
            } else { i += 1; j += 1 }
        }
        var after = counts
        for offset in boundaries where offset > 0 && offset < source.count {
            if source[offset - 1] == 0x5C, after[offset - 1] >= 2 {
                after[offset - 1] -= 1
                before.insert(offset)
            }
        }
        return (after, before)
    }

    /// Escape the same joined stream that ConverterResult renders, retaining
    /// section provenance and already-generated table/image Markdown.
    static func escapeSectionBackslashes(_ sections: [DocumentSection]) -> [DocumentSection] {
        var result = sections
        let projection = escapeProjection(sections.filter { $0.kind != .image }.map(\.markdown).joined(separator: "\n\n"), boundaries: [], literalMath: true)
        var offset = 0
        for index in result.indices where result[index].kind != .image {
            let source = Array(result[index].markdown.utf16)
            if result[index].kind != .table {
                var units: [UInt16] = []
                for (local, unit) in source.enumerated() {
                    if projection.before.contains(offset + local) { units.append(0x5C) }
                    units.append(unit)
                    units += Array(repeating: 0x5C, count: projection.after[offset + local])
                }
                result[index].markdown = String(decoding: units, as: UTF16.self)
            }
            offset += source.count + 2
        }
        return result
    }

    /// Structured pages are already Markdown. Process neighboring plain-text
    /// pages together so a fence can still extend across those page boundaries.
    static func escapeSectionBackslashes(_ sections: [DocumentSection], preservingMarkdownAt structuredIndices: Set<Int>) -> [DocumentSection] {
        guard !structuredIndices.isEmpty else { return escapeSectionBackslashes(sections) }
        var result = sections
        var start = sections.startIndex
        for end in structuredIndices.sorted() + [sections.endIndex] {
            if start < end {
                let range = start..<end
                result.replaceSubrange(range, with: escapeSectionBackslashes(Array(sections[range])))
            }
            start = end + 1
        }
        return result
    }

    static func escapeBlockStart(_ line: String) -> String {
        let content = line.drop { $0 == " " || $0 == "\t" }
        let lead = String(line[..<content.startIndex])
        if MarkdownBlockParser.literalFootnoteDefinition(String(content)) || content == listRestartBoundary { return lead + "\\" + content }
        if content.hasPrefix("```") {
            return lead + content.replacingOccurrences(of: "`", with: "\\`")
        }
        if content.hasPrefix("~~~") { return lead + "\\" + content }
        if let first = content.first, "#>|".contains(first) { return lead + "\\" + content }
        let compact = content.filter { !$0.isWhitespace }
        if compact.count >= 3, let first = compact.first, "-*_".contains(first), compact.allSatisfy({ $0 == first }) {
            return lead + content.map { $0 == first ? "\\" + String($0) : String($0) }.joined()
        }
        func endsMarker(_ rest: Substring) -> Bool { rest.isEmpty || rest.first == " " || rest.first == "\t" }
        if let first = content.first, "-*+".contains(first), endsMarker(content.dropFirst()) {
            return lead + "\\" + String(content)
        }
        let digits = content.prefix { $0.isASCII && $0.isNumber }
        let rest = content.dropFirst(digits.count)
        if (1...9).contains(digits.count), let delimiter = rest.first, delimiter == "." || delimiter == ")",
           endsMarker(rest.dropFirst()) {
            return lead + String(digits) + "\\" + String(rest)
        }
        return line
    }
}
