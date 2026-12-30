import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Pairs validated XML events with ranges in the original UTF-8 part.
final class OOXMLSourceXML: NSObject, XMLParserDelegate {
    struct Element {
        let name: String
        let qualifiedName: String
        let namespace: String
        let attributes: [String: String]
        let opening: Range<Int>
        let selfClosing: Bool
        var closing: Range<Int>?
        var text = ""

        var range: Range<Int> { opening.lowerBound..<(closing?.upperBound ?? opening.upperBound) }
        var body: Range<Int> { opening.upperBound..<(closing?.lowerBound ?? opening.upperBound) }

        func qualified(_ localName: String) -> String {
            guard let colon = qualifiedName.lastIndex(of: ":") else { return localName }
            return String(qualifiedName[...colon]) + localName
        }
    }

    struct Splice {
        let range: Range<Int>
        let replacement: String
    }

    private typealias Visit = (Element, [Element], Bool) throws -> Void
    private let bytes: [UInt8]
    private let unsupported: Error
    private let textElements: Set<String>
    private let allowsHTMLDoctype: Bool
    private let visit: Visit
    private var cursor = 0
    private var elements: [Element] = []
    private var failure: Error?

    static func scan(
        _ data: Data, unsupported: Error, textElements: Set<String> = ["v", "t"],
        allowsHTMLDoctype: Bool = false, visit: @escaping (Element, [Element], Bool) throws -> Void
    ) throws {
        try Task.checkCancellation()
        guard PowerPointXML.lexicalPreflight(data, maximumAttributeBytes: data.count,
                                              allowsHTMLDoctype: allowsHTMLDoctype) else {
            try Task.checkCancellation()
            throw PicoDocsError.fileCorrupted
        }
        guard String(data: data, encoding: .utf8) != nil else {
            throw unsupported
        }
        let delegate = OOXMLSourceXML(bytes: Array(data), unsupported: unsupported, textElements: textElements,
                                       allowsHTMLDoctype: allowsHTMLDoctype, visit: visit)
        // Feed large parts incrementally. FoundationXML on Linux can otherwise
        // pass a single buffer exceeding the parser's lookahead limit.
        let parser = data.count > 8 * 1024 * 1024
            ? XMLParser(stream: InputStream(data: data)) : XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let valid = parser.parse()
        try Task.checkCancellation()
        if let failure = delegate.failure { throw failure }
        guard valid, delegate.elements.isEmpty else { throw PicoDocsError.fileCorrupted }
    }

    private init(bytes: [UInt8], unsupported: Error, textElements: Set<String>, allowsHTMLDoctype: Bool,
                 visit: @escaping Visit) {
        self.bytes = bytes
        self.unsupported = unsupported
        self.textElements = textElements
        self.allowsHTMLDoctype = allowsHTMLDoctype
        self.visit = visit
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        do {
            try Task.checkCancellation()
            guard elements.count < 128 else { throw PicoDocsError.fileCorrupted }
            let qualified = qualifiedName ?? name
            let opening = try tag(named: qualified, closing: false)
            let element = Element(name: name, qualifiedName: qualified, namespace: namespaceURI ?? "",
                                  attributes: attributes, opening: opening, selfClosing: bytes[opening.upperBound - 2] == 47)
            try visit(element, elements, false)
            elements.append(element)
        } catch {
            abort(parser, error)
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        do {
            guard var element = elements.popLast() else { throw PicoDocsError.fileCorrupted }
            if !element.selfClosing { element.closing = try tag(named: element.qualifiedName, closing: true) }
            try visit(element, elements, true)
        } catch {
            abort(parser, error)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let element = elements.last, textElements.contains(element.name) else { return }
        // Bound one editable text element, including escaped Office text.
        guard string.utf8.count <= 32_767 * 14 - element.text.utf8.count else {
            abort(parser, unsupported)
            return
        }
        elements[elements.count - 1].text.append(string)
    }

    func parser(_ parser: XMLParser, parseErrorOccurred error: Error) {
        if failure == nil { failure = PicoDocsError.fileCorrupted }
    }

    private func abort(_ parser: XMLParser, _ error: Error) {
        if failure == nil { failure = error }
        parser.abortParsing()
    }

    private func tag(named name: String, closing: Bool) throws -> Range<Int> {
        while let start = bytes[cursor...].firstIndex(of: 60) {
            let tail = bytes[start...]
            if tail.starts(with: "<!--".utf8) {
                try skip("-->", from: start + 4)
            } else if tail.starts(with: "<![CDATA[".utf8) {
                try skip("]]>", from: start + 9)
            } else if allowsHTMLDoctype, tail.starts(with: PowerPointXML.bareHTMLDoctype) {
                cursor = start + PowerPointXML.bareHTMLDoctype.count
            } else if tail.starts(with: "<?".utf8) {
                try skip("?>", from: start + 2)
                if start + 5 < bytes.count, tail.starts(with: "<?xml".utf8), bytes[start + 5].isXMLSpace,
                   let encoding = Self.attribute("encoding", from: start + 5, to: cursor - 2, in: bytes),
                   String(decoding: bytes[encoding], as: UTF8.self).lowercased() != "utf-8" {
                    throw unsupported
                }
            } else {
                let nameStart = start + (closing ? 2 : 1)
                let expected = name.utf8
                let nameEnd = nameStart + expected.count
                guard nameEnd < bytes.count, (!closing || bytes[start + 1] == 47),
                      bytes[nameStart..<nameEnd].elementsEqual(expected),
                      bytes[nameEnd].isXMLSpace || [47, 62].contains(bytes[nameEnd]) else {
                    throw PicoDocsError.fileCorrupted
                }
                var quote: UInt8?
                for index in nameEnd..<bytes.count {
                    let byte = bytes[index]
                    if let open = quote {
                        if byte == open { quote = nil }
                    } else if byte == 34 || byte == 39 {
                        quote = byte
                    } else if byte == 62 {
                        cursor = index + 1
                        return start..<cursor
                    }
                }
                throw PicoDocsError.fileCorrupted
            }
        }
        throw PicoDocsError.fileCorrupted
    }

    private func skip(_ terminator: String, from start: Int) throws {
        let pattern = Array(terminator.utf8)
        var index = start
        while index <= bytes.count - pattern.count {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            if bytes[index..<index + pattern.count].elementsEqual(pattern) {
                cursor = index + pattern.count
                return
            }
            index += 1
        }
        throw PicoDocsError.fileCorrupted
    }

    static func attribute(_ name: String, on element: Element, in bytes: [UInt8]) -> Range<Int>? {
        attribute(name, from: element.opening.lowerBound + 1 + element.qualifiedName.utf8.count,
                  to: element.opening.upperBound - 1, in: bytes)
    }

    private static func attribute(_ name: String, from start: Int, to end: Int, in bytes: [UInt8]) -> Range<Int>? {
        var i = start
        while i < end {
            while i < end, bytes[i].isXMLSpace { i += 1 }
            let key = i
            while i < end, !bytes[i].isXMLSpace, bytes[i] != 61 { i += 1 }
            let matches = bytes[key..<i].elementsEqual(name.utf8)
            while i < end, bytes[i].isXMLSpace { i += 1 }
            guard i < end, bytes[i] == 61 else { return nil }
            i += 1
            while i < end, bytes[i].isXMLSpace { i += 1 }
            guard i < end, bytes[i] == 34 || bytes[i] == 39 else { return nil }
            let quote = bytes[i]
            i += 1
            let value = i
            while i < end, bytes[i] != quote { i += 1 }
            guard i < end else { return nil }
            if matches { return value..<i }
            i += 1
        }
        return nil
    }

    static func applying(_ edits: [Splice], to bytes: [UInt8], maximumBytes: Int) throws -> Data {
        let ordered = edits.sorted { $0.range.lowerBound < $1.range.lowerBound }
        let size = ordered.reduce(bytes.count) { $0 + $1.replacement.utf8.count - $1.range.count }
        guard size <= maximumBytes else { throw PicoDocsError.parsingError }
        var result = Data(capacity: size)
        var start = 0
        for edit in ordered {
            try Task.checkCancellation()
            guard start <= edit.range.lowerBound, edit.range.upperBound <= bytes.count else {
                throw PicoDocsError.fileCorrupted
            }
            result.append(contentsOf: bytes[start..<edit.range.lowerBound])
            result.append(contentsOf: edit.replacement.utf8)
            start = edit.range.upperBound
        }
        result.append(contentsOf: bytes[start...])
        return result
    }
}

private extension UInt8 {
    var isXMLSpace: Bool { self == 32 || self == 9 || self == 10 || self == 13 }
}
