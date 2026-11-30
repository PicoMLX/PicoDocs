import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

enum SpreadsheetWorksheetReader {
    static let maximumPartBytes = 64 * 1024 * 1024

    static func read(_ data: Data, hasSharedStrings: Bool = false) throws -> [SheetRow<[SheetCell]>] {
        try Task.checkCancellation()
        guard data.count <= maximumPartBytes else { throw PicoDocsError.parsingError }
        // A large sheet can carry more coordinate attributes than a slide DOM.
        guard PowerPointXML.lexicalPreflight(data, maximumAttributeBytes: maximumPartBytes) else {
            try Task.checkCancellation()
            throw PicoDocsError.fileCorrupted
        }
        let delegate = WorksheetParser(hasSharedStrings: hasSharedStrings)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let parsed = parser.parse()
        try Task.checkCancellation()
        if let failure = delegate.failure { throw failure }
        guard parsed, !delegate.hadParseError, delegate.sawWorksheet else {
            throw PicoDocsError.fileCorrupted
        }
        return delegate.rows
    }

    private final class WorksheetParser: NSObject, XMLParserDelegate {
        private enum Element {
            case worksheet, sheetData, row, cell, value, inlineString, run, text, ignored
        }

        private static let maximumRow: UInt = 1_048_576
        private static let maximumColumns = 16_384
        private static let worksheetNamespaces: Set<String> = [
            "",
            "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
            "http://purl.oclc.org/ooxml/spreadsheetml/main",
            "http://schemas.microsoft.com/office/excel/2006/2",
        ]

        private let hasSharedStrings: Bool
        private var path: [Element] = []
        private var worksheetNamespace: String?
        private var sawSheetData = false
        private var remainingBytes = SpreadsheetWorksheetReader.maximumPartBytes
        private var rowIndex: UInt = 0
        private var column = -1
        private var rowIndices: Set<UInt> = []
        private var columns: Set<Int> = []
        private var cells: [SheetCell] = []
        private var cellType: String?
        private var rawValue: String?
        private var inlineValue: String?

        private(set) var rows: [SheetRow<[SheetCell]>] = []
        private(set) var failure: Error?
        private(set) var hadParseError = false
        var sawWorksheet: Bool { worksheetNamespace != nil }

        init(hasSharedStrings: Bool) {
            self.hasSharedStrings = hasSharedStrings
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            do {
                try Task.checkCancellation()
                guard path.count < 128 else { throw PicoDocsError.fileCorrupted }
                let element = try start(name, namespace: namespaceURI ?? "", attributes: attributes)
                path.append(element)
            } catch {
                failure = error
                parser.abortParsing()
            }
        }

        private func start(_ name: String, namespace: String, attributes: [String: String]) throws -> Element {
            guard let parent = path.last else {
                guard !sawWorksheet, name == "worksheet", Self.worksheetNamespaces.contains(namespace) else {
                    throw PicoDocsError.fileCorrupted
                }
                worksheetNamespace = namespace
                return .worksheet
            }
            guard namespace == worksheetNamespace else { return .ignored }
            switch (parent, name) {
            case (.worksheet, "sheetData"):
                guard !sawSheetData else { throw PicoDocsError.fileCorrupted }
                sawSheetData = true
                return .sheetData
            case (.sheetData, "row"):
                try beginRow(attributes["r"])
                return .row
            case (.row, "c"):
                try beginCell(reference: attributes["r"], type: attributes["t"])
                return .cell
            case (.cell, "v"):
                guard rawValue == nil else { throw PicoDocsError.fileCorrupted }
                rawValue = ""
                return .value
            case (.cell, "is"):
                guard inlineValue == nil else { throw PicoDocsError.fileCorrupted }
                inlineValue = ""
                return .inlineString
            case (.inlineString, "r"):
                return .run
            case (.inlineString, "t"), (.run, "t"):
                return .text
            default:
                return .ignored
            }
        }

        private func beginRow(_ reference: String?) throws {
            let index = reference.flatMap(UInt.init)
            guard reference == nil || index != nil else { throw PicoDocsError.fileCorrupted }
            let nextIndex = index ?? (rowIndex + 1)
            guard nextIndex > 0, nextIndex <= Self.maximumRow, !rowIndices.contains(nextIndex) else {
                throw PicoDocsError.fileCorrupted
            }
            // Include the retained model and the duplicate-detection indexes.
            try reserve(128)
            rowIndices.insert(nextIndex)
            rowIndex = nextIndex
            column = -1
            columns.removeAll(keepingCapacity: true)
        }

        private func beginCell(reference: String?, type: String?) throws {
            let nextColumn: Int
            if let reference {
                guard let address = Self.cellAddress(reference), address.row == rowIndex else {
                    throw PicoDocsError.fileCorrupted
                }
                nextColumn = address.column
            } else {
                nextColumn = column + 1
            }
            guard nextColumn < Self.maximumColumns, !columns.contains(nextColumn) else {
                throw PicoDocsError.fileCorrupted
            }
            try reserve(64)
            columns.insert(nextColumn)
            column = nextColumn
            cellType = type
            rawValue = nil
            inlineValue = nil
        }

        private static func cellAddress(_ reference: String) -> (row: UInt, column: Int)? {
            var row: UInt = 0
            var column = 0
            var hasRow = false
            for byte in reference.utf8 {
                switch byte {
                case 65...90 where !hasRow:
                    column = column * 26 + Int(byte - 64)
                case 97...122 where !hasRow:
                    column = column * 26 + Int(byte - 96)
                case 48...57 where column > 0:
                    hasRow = true
                    row = row * 10 + UInt(byte - 48)
                default:
                    return nil
                }
                // The running values stay bounded before the next multiply.
                guard row <= maximumRow, column <= maximumColumns else { return nil }
            }
            guard row > 0, column > 0 else { return nil }
            return (row, column - 1)
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard let element = path.last, element == .value || element == .text else { return }
            do {
                try Task.checkCancellation()
                try reserve(text.utf8.count)
                if element == .value { rawValue?.append(text) }
                else { inlineValue?.append(text) }
            } catch {
                failure = error
                parser.abortParsing()
            }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            guard path.last == .value || path.last == .text else { return }
            self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            switch path.popLast() {
            case .cell:
                cells.append(SheetCell(row: rowIndex, column: column, value: value()))
            case .row:
                rows.append(SheetRow(index: rowIndex, cells: cells))
                cells = []
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { hadParseError = true }

        private func value() -> SheetValue? {
            if cellType == "s", let rawValue,
               let index = Int(rawValue) ?? Int(rawValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return .sharedString(index, fallback: inlineValue ?? rawValue)
            }
            if hasSharedStrings, let rawValue { return .literal(rawValue) }
            return inlineValue.map(SheetValue.inlineString) ?? rawValue.map(SheetValue.literal)
        }

        private func reserve(_ bytes: Int) throws {
            guard bytes <= remainingBytes else { throw PicoDocsError.parsingError }
            remainingBytes -= bytes
        }
    }
}
