import Foundation
import ZIPFoundation

/// Cell-addressed edits to existing SpreadsheetML text and numeric literals.
public struct XLSXCellEditor: Sendable {
    /// An exact worksheet name and a single A1 address.
    public struct Address: Hashable, Sendable {
        public let sheetName: String
        public let cell: String

        public init(sheetName: String, cell: String) {
            self.sheetName = sheetName
            self.cell = cell
        }
    }

    public enum Value: Equatable, Sendable {
        case text(String)
        case number(Double)
    }

    public struct Edit: Sendable {
        public let address: Address
        public let expected: Value
        public let replacement: Value

        public init(address: Address, expected: Value, replacement: Value) {
            self.address = address
            self.expected = expected
            self.replacement = replacement
        }
    }

    public enum EditError: Error, Equatable {
        case invalidAddress
        case unknownWorksheet
        case cellNotFound
        case unsupportedCell
        case staleValue
        case duplicateTarget
        case invalidReplacement
        case unsupportedWorkbook
    }

    private typealias StringTable = (strings: [String], plain: [Bool])
    private typealias Splice = XLSXSourceXML.Splice
    private static let maximumPackageBytes = 256 * 1024 * 1024

    public init() {}

    /// Reads a supported stored literal. An absent cell returns nil.
    public func value(at address: Address, in data: Data) throws -> Value? {
        let (_, package) = try Self.open(data)
        let (path, coordinate) = try Self.resolve(address, in: package)
        let part = try package.readPart(path, maximumBytes: SpreadsheetWorksheetReader.maximumPartBytes)
        let sheet = try XLSXWorksheetSource(part, targets: [coordinate])
        guard let cell = sheet.cells[coordinate] else { return nil }
        guard !sheet.blocked.contains(coordinate) else { throw EditError.unsupportedCell }
        var strings: StringTable?
        return try Self.resolveValue(cell, in: sheet.bytes, package: package, strings: &strings)
    }

    /// Applies a batch against the original cell values. Any failure produces no workbook.
    /// Formula caches are left intact and automatic workbooks recalculate on open.
    public func applyEdits(_ edits: [Edit], to data: Data) throws -> Data {
        try Task.checkCancellation()
        guard !edits.isEmpty else { return data }
        // Bound the address work even for a sheet with many protected ranges.
        guard edits.count <= 256 else { throw EditError.invalidReplacement }
        let (archive, package) = try Self.open(data)
        guard !package.isSigned else { throw EditError.unsupportedWorkbook }
        var byPart: [String: [SpreadsheetCellAddress: Edit]] = [:]
        for edit in edits {
            let (path, address) = try Self.resolve(edit.address, in: package)
            guard byPart[path, default: [:]].updateValue(edit, forKey: address) == nil else {
                throw EditError.duplicateTarget
            }
        }

        var replacements: [String: Data] = [:]
        var strings: StringTable?
        for (path, targets) in byPart {
            let part = try package.readPart(path, maximumBytes: SpreadsheetWorksheetReader.maximumPartBytes)
            let sheet = try XLSXWorksheetSource(part, targets: Set(targets.keys))
            var splices: [Splice] = []
            for (address, edit) in targets {
                try Task.checkCancellation()
                guard let cell = sheet.cells[address] else { throw EditError.cellNotFound }
                guard !sheet.blocked.contains(address) else { throw EditError.unsupportedCell }
                let old = try Self.resolveValue(cell, in: sheet.bytes, package: package, strings: &strings)
                guard Self.valuesMatch(old, edit.expected) else { throw EditError.staleValue }
                if Self.valuesMatch(old, edit.replacement) { continue }
                splices += try Self.splices(replacing: old, with: edit.replacement, at: cell, in: sheet.bytes)
            }
            if !splices.isEmpty {
                replacements[path] = try XLSXSourceXML.applying(splices, to: sheet.bytes,
                                                               maximumBytes: SpreadsheetWorksheetReader.maximumPartBytes)
            }
        }
        guard !replacements.isEmpty else { return data }
        let workbook = try package.readPart(package.workbookPath, maximumBytes: 8 * 1024 * 1024)
        if let recalculated = try Self.requestRecalculation(in: workbook) {
            replacements[package.workbookPath] = recalculated
        }
        return try Self.rebuild(archive, original: data, replacing: replacements)
    }

    private static func open(_ data: Data) throws -> (Archive, SpreadsheetPackage) {
        guard data.count <= maximumPackageBytes else { throw EditError.unsupportedWorkbook }
        guard let archive = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else {
            throw PicoDocsError.fileCorrupted
        }
        return (archive, try SpreadsheetPackage(archive: archive))
    }

    private static func resolve(_ address: Address, in package: SpreadsheetPackage) throws -> (String, SpreadsheetCellAddress) {
        guard address.cell.utf8.count <= 10,
              let coordinate = SpreadsheetCellAddress(reference: address.cell) else { throw EditError.invalidAddress }
        let sheets = package.sheets.filter { $0.name == address.sheetName }
        guard let sheet = sheets.first else { throw EditError.unknownWorksheet }
        guard sheets.count == 1, package.sheets.lazy.filter({ $0.partPath == sheet.partPath }).count == 1 else {
            throw EditError.unsupportedWorkbook
        }
        return (sheet.partPath, coordinate)
    }

    private static func resolveValue(
        _ cell: XLSXWorksheetSource.Cell, in bytes: [UInt8], package: SpreadsheetPackage, strings: inout StringTable?
    ) throws -> Value {
        guard !cell.unsupported else { throw EditError.unsupportedCell }
        switch cell.element.attributes["t"] {
        case "inlineStr":
            guard cell.value == nil, let text = cell.inlineText, !bytes[text.body].contains(60) else {
                throw EditError.unsupportedCell
            }
            return .text(SpreadsheetMLText.decode(text.text))
        case "s":
            guard cell.inlineText == nil, let value = cell.value, value.attributes.isEmpty, !bytes[value.body].contains(60),
                  let index = Int(value.text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let path = package.sharedStringsPath else { throw EditError.unsupportedCell }
            if strings == nil {
                strings = try SpreadsheetSharedStrings.editableItems(
                    package.readPart(path, maximumBytes: SpreadsheetSharedStrings.maximumPartBytes)
                )
            }
            guard let strings, strings.plain.indices.contains(index), strings.plain[index] else {
                throw EditError.unsupportedCell
            }
            return .text(SpreadsheetMLText.decode(strings.strings[index]))
        case nil, "n":
            guard cell.inlineText == nil, let value = cell.value, value.attributes.isEmpty, !bytes[value.body].contains(60) else {
                throw EditError.unsupportedCell
            }
            let token = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.utf8.allSatisfy({ "0123456789+-.Ee".utf8.contains($0) }),
                  let number = Double(token), number.isFinite else {
                throw EditError.unsupportedCell
            }
            return .number(number)
        default:
            throw EditError.unsupportedCell
        }
    }

    private static func valuesMatch(_ first: Value, _ second: Value) -> Bool {
        if case let (.text(a), .text(b)) = (first, second) { return a.utf8.elementsEqual(b.utf8) }
        return first == second
    }

    private static func splices(
        replacing original: Value, with replacement: Value, at cell: XLSXWorksheetSource.Cell, in bytes: [UInt8]
    ) throws -> [Splice] {
        switch (original, replacement) {
        case let (.number, .number(number)) where number.isFinite:
            guard let value = cell.value else { throw EditError.unsupportedCell }
            return [Splice(range: value.body, replacement: String(number))]
        case let (.text, .text(text)) where text.utf16.count <= 32_767:
            let escaped = OOXMLPackageWriter.escape(SpreadsheetMLText.encode(text))
                .replacingOccurrences(of: "\r", with: "&#13;")
            if let inline = cell.inlineText {
                var edits: [Splice] = []
                let point = inline.opening.upperBound - (inline.selfClosing ? 2 : 1)
                var space = ""
                if inline.attributes["xml:space"] == nil {
                    space = " xml:space=\"preserve\""
                } else if inline.attributes["xml:space"] != "preserve" {
                    guard let attribute = XLSXSourceXML.attribute("xml:space", on: inline, in: bytes) else {
                        throw PicoDocsError.fileCorrupted
                    }
                    edits.append(Splice(range: attribute, replacement: "preserve"))
                }
                if inline.selfClosing {
                    edits.append(Splice(range: point..<inline.opening.upperBound,
                                        replacement: "\(space)>\(escaped)</\(inline.qualifiedName)>"))
                } else {
                    if !space.isEmpty { edits.append(Splice(range: point..<point, replacement: space)) }
                    edits.append(Splice(range: inline.body, replacement: escaped))
                }
                return edits
            }
            guard let value = cell.value, let type = XLSXSourceXML.attribute("t", on: cell.element, in: bytes) else {
                throw EditError.unsupportedCell
            }
            let inline = cell.element.qualified("is")
            let textTag = cell.element.qualified("t")
            return [
                Splice(range: type, replacement: "inlineStr"),
                Splice(range: value.range, replacement: "<\(inline)><\(textTag) xml:space=\"preserve\">\(escaped)</\(textTag)></\(inline)>"),
            ]
        default:
            throw EditError.invalidReplacement
        }
    }

    private static func requestRecalculation(in data: Data) throws -> Data? {
        let bytes = Array(data)
        var root: XLSXSourceXML.Element?
        var calculation: XLSXSourceXML.Element?
        var insertion: Int?
        let preceding: Set<String> = [
            "fileVersion", "fileSharing", "workbookPr", "workbookProtection", "bookViews", "sheets",
            "functionGroups", "externalReferences", "definedNames",
        ]
        try XLSXSourceXML.scan(data) { element, ancestors, closing in
            guard closing else { return }
            if ancestors.isEmpty, element.name == "workbook", XLSXWorksheetSource.namespaces.contains(element.namespace) {
                root = element
            } else if ancestors.count == 1, element.namespace == ancestors[0].namespace {
                if element.name == "calcPr" {
                    guard calculation == nil, bytes[element.body].allSatisfy({ [9, 10, 13, 32].contains($0) }) else {
                        throw EditError.unsupportedWorkbook
                    }
                    calculation = element
                }
                if preceding.contains(element.name) { insertion = element.range.upperBound }
            }
        }
        guard let root else { throw EditError.unsupportedWorkbook }
        let splice: Splice
        if let calculation {
            // Preserve manual calculation. The next explicit recalculation
            // refreshes the existing formula values in those workbooks.
            if ["true", "1"].contains(calculation.attributes["fullCalcOnLoad"] ?? "") { return nil }
            if let flag = XLSXSourceXML.attribute("fullCalcOnLoad", on: calculation, in: bytes) {
                splice = Splice(range: flag, replacement: "1")
            } else {
                let point = calculation.opening.upperBound - (calculation.selfClosing ? 2 : 1)
                splice = Splice(range: point..<point, replacement: " fullCalcOnLoad=\"1\"")
            }
        } else {
            guard let point = insertion else { throw EditError.unsupportedWorkbook }
            splice = Splice(range: point..<point, replacement: "<\(root.qualified("calcPr")) fullCalcOnLoad=\"1\"/>")
        }
        return try XLSXSourceXML.applying([splice], to: bytes, maximumBytes: 8 * 1024 * 1024)
    }

    private static func rebuild(_ archive: Archive, original: Data, replacing replacements: [String: Data]) throws -> Data {
        let expectedEntries = try entryCount(in: original)
        var writer = try OOXMLPackageWriter()
        var remaining = maximumPackageBytes
        var names = Set<String>()
        for entry in archive {
            try Task.checkCancellation()
            guard names.insert(PowerPointPackage.canonicalPartPath(entry.path).lowercased()).inserted,
                  names.count <= expectedEntries else { throw PicoDocsError.fileCorrupted }
            let bytes: Data
            switch entry.type {
            case .symlink:
                throw PicoDocsError.fileCorrupted
            case .directory:
                guard entry.uncompressedSize == 0 else { throw PicoDocsError.fileCorrupted }
                bytes = Data()
            case .file:
                if let replacement = replacements[entry.path] {
                    bytes = replacement
                } else {
                    guard let original = try ZIPEntryReader.read(archive, entry: entry, maxBytes: remaining),
                          UInt64(original.count) == entry.uncompressedSize,
                          original.crc32(checksum: 0) == entry.checksum else {
                        throw PicoDocsError.fileCorrupted
                    }
                    bytes = original
                }
            }
            guard bytes.count <= remaining else { throw EditError.unsupportedWorkbook }
            remaining -= bytes.count
            try writer.addData(entry.path, bytes, copying: entry)
        }
        guard names.count == expectedEntries else { throw PicoDocsError.fileCorrupted }
        return try writer.data()
    }

    /// Verify that the ZIP iterator saw every part before emitting a replacement.
    private static func entryCount(in data: Data) throws -> Int {
        let trailer = Array(data.suffix(22 + 65_535))
        guard trailer.count >= 22 else { throw PicoDocsError.fileCorrupted }
        func word(at index: Int) -> Int { Int(trailer[index]) | Int(trailer[index + 1]) << 8 }
        for index in stride(from: trailer.count - 22, through: 0, by: -1) {
            guard trailer[index..<index + 4].elementsEqual([0x50, 0x4B, 5, 6]),
                  index + 22 + word(at: index + 20) == trailer.count else { continue }
            let count = word(at: index + 10)
            guard word(at: index + 4) == 0, word(at: index + 6) == 0,
                  count != 65_535, count == word(at: index + 8) else { throw EditError.unsupportedWorkbook }
            return count
        }
        throw PicoDocsError.fileCorrupted
    }
}
