import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

enum SpreadsheetSharedStrings {
    static let maximumPartBytes = 64 * 1024 * 1024

    static func read(
        _ data: Data, maximumItems: Int = 1_000_000, maximumTextBytes: Int = maximumPartBytes
    ) throws -> [String] {
        try parse(data, maximumItems: maximumItems, maximumTextBytes: maximumTextBytes, tracksPlainItems: false).strings
    }

    static func editableItems(_ data: Data) throws -> (strings: [String], plain: [Bool]) {
        let table = try parse(data, maximumItems: 1_000_000, maximumTextBytes: maximumPartBytes, tracksPlainItems: true)
        return (table.strings, table.plainItems)
    }

    private static func parse(
        _ data: Data, maximumItems: Int, maximumTextBytes: Int, tracksPlainItems: Bool
    ) throws -> StringTableParser {
        try Task.checkCancellation()
        guard data.count <= maximumPartBytes, maximumItems >= 0, maximumTextBytes >= 0 else {
            throw PicoDocsError.parsingError
        }
        guard PowerPointXML.lexicalPreflight(data, maximumAttributeBytes: maximumPartBytes) else {
            try Task.checkCancellation()
            throw PicoDocsError.fileCorrupted
        }
        let delegate = StringTableParser(maximumItems: maximumItems, maximumTextBytes: maximumTextBytes, tracksPlainItems: tracksPlainItems)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let parsed = parser.parse()
        try Task.checkCancellation()
        if let failure = delegate.failure { throw failure }
        guard parsed, !delegate.hadParseError, delegate.sawTable else { throw PicoDocsError.fileCorrupted }
        return delegate
    }

    private final class StringTableParser: NSObject, XMLParserDelegate {
        private enum Element {
            case table, item, run, text, ignored
        }

        private static let namespaces: Set<String> = [
            "",
            "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
            "http://purl.oclc.org/ooxml/spreadsheetml/main",
        ]
        private static let betaNamespace = "http://schemas.microsoft.com/office/excel/2006/2"
        // Excel permits 32,767 characters per cell. Allow for two seven-byte
        // SpreadsheetML escapes per character before that text is decoded.
        private static let maximumItemBytes = 32_767 * 14

        private let maximumItems: Int
        private let tracksPlainItems: Bool
        private var remainingTextBytes: Int
        private var remainingItemBytes = maximumItemBytes
        private var path: [Element] = []
        private var tableNamespace: String?
        private var item = ""
        private var directTexts = 0
        private var simpleItem = true
        private(set) var strings: [String] = []
        private(set) var plainItems: [Bool] = []
        private(set) var failure: Error?
        private(set) var hadParseError = false
        var sawTable: Bool { tableNamespace != nil }

        init(maximumItems: Int, maximumTextBytes: Int, tracksPlainItems: Bool) {
            self.maximumItems = maximumItems
            self.remainingTextBytes = maximumTextBytes
            self.tracksPlainItems = tracksPlainItems
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            do {
                try Task.checkCancellation()
                guard path.count < 128 else { throw PicoDocsError.fileCorrupted }
                let namespace = namespaceURI ?? ""
                if tracksPlainItems {
                    if path.last == .item {
                        directTexts += 1
                        simpleItem = simpleItem && name == "t" && namespace == tableNamespace
                            && attributes.keys.allSatisfy { $0 == "xml:space" }
                    } else if path.last == .text {
                        simpleItem = false
                    }
                }
                let element = try start(name, namespace: namespace)
                path.append(element)
            } catch {
                failure = error
                parser.abortParsing()
            }
        }

        private func start(_ name: String, namespace: String) throws -> Element {
            guard let parent = path.last else {
                let isBeta = namespace == Self.betaNamespace
                guard !sawTable, name == "sst", isBeta || Self.namespaces.contains(namespace) else {
                    throw PicoDocsError.fileCorrupted
                }
                tableNamespace = namespace
                // Office 2007 beta used sstItem, which has no supported index.
                return isBeta ? .ignored : .table
            }
            guard namespace == tableNamespace else { return .ignored }
            switch (parent, name) {
            case (.table, "si"):
                // count and uniqueCount are advisory; bound the actual items.
                guard strings.count < maximumItems else { throw PicoDocsError.parsingError }
                item = ""
                directTexts = 0
                simpleItem = true
                remainingItemBytes = Self.maximumItemBytes
                return .item
            case (.item, "r"):
                return .run
            case (.item, "t"), (.run, "t"):
                return .text
            default:
                return .ignored
            }
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard path.last == .text else { return }
            do {
                try Task.checkCancellation()
                let bytes = text.utf8.count
                guard bytes <= remainingItemBytes else { throw PicoDocsError.fileCorrupted }
                guard bytes <= remainingTextBytes else { throw PicoDocsError.parsingError }
                remainingItemBytes -= bytes
                remainingTextBytes -= bytes
                item.append(text)
            } catch {
                failure = error
                parser.abortParsing()
            }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            guard path.last == .text else { return }
            self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            if path.popLast() == .item {
                strings.append(item)
                if tracksPlainItems { plainItems.append(simpleItem && directTexts == 1) }
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { hadParseError = true }
    }
}
