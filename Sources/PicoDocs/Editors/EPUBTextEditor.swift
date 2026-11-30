import Foundation

/// Replaces literal XHTML passages in the primary reading order of an existing EPUB.
public struct EPUBTextEditor: Sendable {
    /// The position and package identity of a supported XHTML spine item.
    public struct Chapter: Equatable, Hashable, Sendable {
        public let spineNumber: Int
        public let idref: String
        public let path: String

        public static func == (lhs: Chapter, rhs: Chapter) -> Bool {
            lhs.spineNumber == rhs.spineNumber && lhs.idref.utf8.elementsEqual(rhs.idref.utf8)
                && lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }
    }

    /// One independently editable literal text span and its original text.
    public struct TextSpan: Equatable, Sendable {
        public let chapter: Chapter
        public let number: Int
        public let elementName: String
        public let text: String
        let body: Range<Int>
    }

    public struct Edit: Sendable {
        public let span: TextSpan
        public let textEdit: TextEdit

        public init(span: TextSpan, textEdit: TextEdit) {
            self.span = span
            self.textEdit = textEdit
        }
    }

    public enum EditError: Error, Equatable {
        case staleChapter
        case staleSpan
        case duplicateSpan
        case unsupportedReplacement
        case unsupportedPublication
    }

    private static let maximumTextBytes = 64 * 1024

    public init() {}

    /// Lists supported XHTML chapters in spine order. Spine positions are one-based.
    public func chapters(in data: Data) throws -> [Chapter] {
        try EPUBEditingPackage(data).chapters
    }

    /// Reads supported literal spans in the selected chapter, in XHTML source order.
    public func textSpans(in chapter: Chapter, of data: Data) throws -> [TextSpan] {
        let book = try EPUBEditingPackage(data)
        guard book.chapters.contains(chapter) else { throw EditError.staleChapter }
        return try Self.spans(in: book.read(chapter.path), chapter: chapter)
    }

    /// Applies up to 256 edits against the original spans. Any failure rejects the entire batch.
    public func applyEdits(_ edits: [Edit], to data: Data) throws -> EditResult {
        try Task.checkCancellation()
        guard !edits.isEmpty else { return EditResult(data: data, applied: []) }
        guard edits.count <= 256 else { throw EditError.unsupportedReplacement }
        let book = try EPUBEditingPackage(data)
        let chapters = Set(book.chapters)
        var grouped: [Chapter: [Int]] = [:]
        for (index, edit) in edits.enumerated() {
            guard chapters.contains(edit.span.chapter) else { throw EditError.staleChapter }
            grouped[edit.span.chapter, default: []].append(index)
        }

        var parts: [String: Data] = [:]
        var applied = Array(repeating: 0, count: edits.count)
        for (chapter, indices) in grouped {
            let part = try book.read(chapter.path)
            let spans = try Self.spans(in: part, chapter: chapter)
            var seen = Set<Int>()
            var splices: [OOXMLSourceXML.Splice] = []
            for index in indices {
                try Task.checkCancellation()
                let edit = edits[index]
                let position = edit.span.number - 1
                guard spans.indices.contains(position), spans[position] == edit.span,
                      spans[position].text.utf8.elementsEqual(edit.span.text.utf8) else { throw EditError.staleSpan }
                guard seen.insert(position).inserted else { throw EditError.duplicateSpan }
                let (text, count) = try Self.replacing(edit.textEdit, in: spans[position].text)
                applied[index] = count
                if !spans[position].text.utf8.elementsEqual(text.utf8) {
                    let escaped = OOXMLPackageWriter.escape(text).replacingOccurrences(of: "\r", with: "&#13;")
                    splices.append(.init(range: edit.span.body, replacement: escaped))
                }
            }
            if !splices.isEmpty {
                parts[chapter.path] = try OOXMLSourceXML.applying(splices, to: Array(part),
                                                                  maximumBytes: EPUBEditingPackage.maximumPartBytes)
            }
        }
        let output = try OOXMLPackageEditor.replacing(
            parts, in: book.archive, original: data, maximumPackageBytes: EPUBEditingPackage.maximumPackageBytes,
            unsupported: EditError.unsupportedPublication, entryIdentity: { $0 }
        )
        guard output.count <= EPUBEditingPackage.maximumPackageBytes else { throw EditError.unsupportedPublication }
        guard EPUBEditingPackage.hasMimetypeHeader(output) else { throw PicoDocsError.fileCorrupted }
        return EditResult(data: output, applied: applied)
    }

    private static func replacing(_ edit: TextEdit, in original: String) throws -> (String, Int) {
        guard edit.find.utf8.count <= maximumTextBytes, edit.replace.utf8.count <= maximumTextBytes,
              edit.replace.unicodeScalars.allSatisfy(OOXMLPackageWriter.isValidXMLScalar) else {
            throw EditError.unsupportedReplacement
        }
        let matches = try TextEditMatcher.resolve([edit], in: original)[0]
        let size = original.utf8.count + matches.count * (edit.replace.utf8.count - edit.find.utf8.count)
        guard (0...maximumTextBytes).contains(size) else { throw EditError.unsupportedReplacement }
        var result = ""
        result.reserveCapacity(size)
        var start = original.startIndex
        var offset = 0
        for match in matches {
            try Task.checkCancellation()
            let lower = original.utf16.index(start, offsetBy: match.lowerBound - offset)
            let upper = original.utf16.index(lower, offsetBy: match.count)
            result += original[start..<lower]
            result += edit.replace
            start = upper
            offset = match.upperBound
        }
        result += original[start...]
        return (result, matches.count)
    }

    private static let xhtml = "http://www.w3.org/1999/xhtml"
    private static let textElements: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "dl", "dt", "dd", "caption", "figcaption",
        "td", "th", "blockquote", "abbr", "b", "bdi", "bdo", "cite", "em", "i", "mark", "q",
        "s", "small", "span", "strong", "sub", "sup", "u",
    ]
    private static let containers: Set<String> = textElements.union([
        "html", "body", "main", "section", "article", "aside", "header", "footer", "div", "figure",
        "ul", "ol", "table", "thead", "tbody", "tfoot", "tr",
    ])

    private static func spans(in data: Data, chapter: Chapter) throws -> [TextSpan] {
        let bytes = Array(data)
        var result: [TextSpan] = []
        var bodies = 0
        var remaining = 16 * 1024 * 1024
        try OOXMLSourceXML.scan(data, unsupported: EditError.unsupportedPublication, textElements: textElements,
                               allowsHTMLDoctype: true) { element, ancestors, closing in
            if ancestors.isEmpty, !closing {
                guard element.name == "html", element.namespace == xhtml else { throw EditError.unsupportedPublication }
            }
            if !closing, ancestors.count == 1, element.name == "body", element.namespace == xhtml {
                bodies += 1
            }
            guard closing, ancestors.count >= 2, ancestors[1].name == "body",
                  element.namespace == xhtml, textElements.contains(element.name),
                  !element.selfClosing, !bytes[element.body].contains(60),
                  !element.text.isEmpty, element.text.utf8.count <= maximumTextBytes,
                  !element.text.allSatisfy(\.isWhitespace), !isHidden(element),
                  ancestors.allSatisfy({ $0.namespace == xhtml && containers.contains($0.name) && !isHidden($0) }) else {
                return
            }
            let cost = element.text.utf8.count + 128
            guard cost <= remaining else { throw EditError.unsupportedPublication }
            remaining -= cost
            result.append(TextSpan(chapter: chapter, number: result.count + 1,
                                   elementName: element.name, text: element.text, body: element.body))
        }
        guard bodies == 1 else { throw PicoDocsError.fileCorrupted }
        return result
    }

    private static func isHidden(_ element: OOXMLSourceXML.Element) -> Bool {
        element.attributes["hidden"] != nil
            || element.attributes["aria-hidden"]?.lowercased() == "true"
            || element.attributes["contenteditable"]?.lowercased() == "false"
    }
}
