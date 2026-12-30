import Foundation

/// Targeted literal edits in the native ZIP form of a Numbers workbook.
public struct NumbersCellEditor: Sendable {
    public struct Address: Hashable, Sendable {
        public let sheetID: UInt64
        public let modelID: UInt64
        public let row: Int
        public let column: Int

        public init(sheetID: UInt64, modelID: UInt64, row: Int, column: Int) {
            self.sheetID = sheetID
            self.modelID = modelID
            self.row = row
            self.column = column
        }
    }

    public enum Value: Equatable, Sendable {
        case text(String)
        case number(Decimal)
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
        case staleValue
        case unsupportedCell
        case duplicateTarget
        case invalidReplacement
    }

    private static let maximumTextBytes = 32_768

    public init() {}

    /// Lists native sheet and table identifiers. Coordinates are one-based.
    public func tables(in data: Data) throws -> [NumbersCellReader.Table] {
        try NumbersCellReader(data: data).tables
    }

    /// Returns an editable literal, or nil for an absent slot in a supported row.
    public func value(at address: Address, in data: Data) throws -> Value? {
        let package = try IWAEditingPackage(data)
        let reader = try NumbersCellReader(package: package, editing: true)
        var streams: [String: [UInt8]] = [:]
        var tables: [UInt64: NumbersPlainTextTable] = [:]
        return try Self.target(address, reader: reader, package: package, streams: &streams, tables: &tables)?.value
    }

    /// Validates every edit against the same original workbook before writing any output.
    public func applyEdits(_ edits: [Edit], to data: Data) throws -> Data {
        try Task.checkCancellation()
        guard !edits.isEmpty else { return data }
        guard edits.count <= 256 else { throw EditError.invalidReplacement }
        let package = try IWAEditingPackage(data)
        let reader = try NumbersCellReader(package: package, editing: true)
        var streams: [String: [UInt8]] = [:]
        var tables: [UInt64: NumbersPlainTextTable] = [:]
        var pendingText: [UInt64: [PendingText]] = [:]
        var updates: [String: [IWAEditWire.Splice]] = [:]
        var addresses = Set<Address>()
        var ranges: [String: Set<Range<Int>>] = [:]
        for edit in edits {
            try Task.checkCancellation()
            guard addresses.insert(edit.address).inserted else { throw EditError.duplicateTarget }
            guard let target = try Self.target(edit.address, reader: reader, package: package,
                                               streams: &streams, tables: &tables),
                  Self.matches(target.value, edit.expected) else { throw EditError.staleValue }
            guard ranges[target.path, default: []].insert(target.range).inserted else { throw EditError.duplicateTarget }
            if Self.matches(target.value, edit.replacement) { continue }
            switch (target.value, edit.replacement) {
            case (.number, .number(let number)):
                guard let encoded = NumbersDecimal128.encode(number) else { throw EditError.invalidReplacement }
                updates[target.path, default: []].append(.init(range: target.range, bytes: encoded))
            case (.text, .text(let text)):
                guard let storage = target.text, !text.isEmpty,
                      text.utf8.count <= Self.maximumTextBytes, !text.utf8.contains(0) else {
                    throw EditError.invalidReplacement
                }
                pendingText[storage.tableID, default: []].append(
                    PendingText(key: storage.key, replacement: text, path: target.path, range: target.range)
                )
            default:
                throw EditError.invalidReplacement
            }
        }

        for (id, edits) in pendingText {
            guard var table = tables.removeValue(forKey: id), let bytes = streams[table.path] else {
                throw PicoDocsError.fileCorrupted
            }
            for edit in edits {
                try Task.checkCancellation()
                let key = try table.replace(edit.key, with: edit.replacement)
                if key != edit.key {
                    let encoded = (0..<4).map { UInt8(truncatingIfNeeded: key >> (8 * $0)) }
                    updates[edit.path, default: []].append(.init(range: edit.range, bytes: encoded))
                }
            }
            let splices = try table.splices(in: bytes)
            if !splices.isEmpty { updates[table.path, default: []].append(contentsOf: splices) }
        }

        var output: [String: [UInt8]] = [:]
        for (path, splices) in updates {
            guard let bytes = streams.removeValue(forKey: path) else { throw PicoDocsError.fileCorrupted }
            output[path] = try IWAEditWire.applying(splices, to: bytes, in: bytes.indices,
                                                    maximumBytes: IWAEditingPackage.maximumStreamBytes)
        }
        return try package.replacingStreams(output)
    }

    private struct Target {
        let value: Value
        let path: String
        let range: Range<Int>
        var text: (tableID: UInt64, key: UInt32)? = nil
    }

    private struct PendingText {
        let key: UInt32
        let replacement: String
        let path: String
        let range: Range<Int>
    }

    private static func matches(_ lhs: Value, _ rhs: Value) -> Bool {
        if case .text(let left) = lhs, case .text(let right) = rhs { return left.utf8.elementsEqual(right.utf8) }
        return lhs == rhs
    }

    /// Experimental fixed-width literal storage. Formula caches and controls
    /// are deliberately excluded. Dates use the native 2001 epoch.
    public enum Scalar: Sendable, Equatable, Codable {
        case date(Date)
        case boolean(Bool)
    }

    public func replacingScalar(at address: Address, expected: Scalar, with value: Scalar, in data: Data) throws -> Data {
        let package = try IWAEditingPackage(data)
        let reader = try NumbersCellReader(package: package, editing: true)
        var streams: [String: [UInt8]] = [:]
        guard let (bytes, cell) = try Self.rawCell(address, reader: reader, package: package, streams: &streams),
              cell.count >= 20 else { throw EditError.unsupportedCell }
        let start = cell.lowerBound
        let flags = Self.word(bytes, at: start + 8)
        let range = (start + 12)..<(start + 20)
        let old = Double(bitPattern: bytes[range].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
        let replacement: Double
        switch (bytes[start + 1], expected, value) {
        case (5, .date(let date), .date(let updated)):
            guard flags & 4 != 0, flags & ~0x8064 == 0 else { throw EditError.unsupportedCell }
            guard old == date.timeIntervalSinceReferenceDate else { throw EditError.staleValue }
            replacement = updated.timeIntervalSinceReferenceDate
            guard replacement.isFinite, abs(replacement) < 253_402_300_800 else { throw EditError.invalidReplacement }
        case (6, .boolean(let flag), .boolean(let updated)):
            guard flags & 2 != 0, flags & ~0x62 == 0 else { throw EditError.unsupportedCell }
            guard old == (flag ? 1 : 0) else { throw EditError.staleValue }
            replacement = updated ? 1 : 0
        default:
            throw EditError.unsupportedCell
        }
        guard cell.count == 20 + (flags.nonzeroBitCount - 1) * 4 else { throw EditError.unsupportedCell }
        let path = try reader.editLocation(sheetID: address.sheetID, modelID: address.modelID,
                                           row: address.row, column: address.column).tilePath
        var output = bytes
        output.replaceSubrange(range, with: withUnsafeBytes(of: replacement.bitPattern.littleEndian) { Array($0) })
        return try package.replacingStreams([path: output])
    }

    private static func rawCell(
        _ address: Address, reader: NumbersCellReader, package: IWAEditingPackage,
        streams: inout [String: [UInt8]]
    ) throws -> ([UInt8], Range<Int>)? {
        let location = try reader.editLocation(sheetID: address.sheetID, modelID: address.modelID,
                                               row: address.row, column: address.column)
        let bytes = try stream(at: location.tilePath, from: package, cache: &streams)
        let tile = try object(location.tileID, type: 6002, in: bytes)
        let rows = try IWAEditWire.fields(in: bytes, range: tile.payload).filter { $0.number == 5 }
        var match: [IWAEditWire.Field]?
        for row in rows {
            guard row.wireType == 2 else { throw EditError.unsupportedCell }
            let fields = try IWAEditWire.fields(in: bytes, range: row.value)
            if try one(1, in: fields).scalar == location.localRow {
                guard match == nil else { throw EditError.unsupportedCell }
                match = fields
            }
        }
        guard let row = match, try one(5, in: row).scalar == 5, !row.contains(where: { $0.number == 8 }) else {
            throw EditError.unsupportedCell
        }
        guard let cell = try cellRange(column: address.column, offsets: one(7, in: row), buffer: one(6, in: row),
                                       bytes: bytes) else { return nil }
        let legacy = try cellRange(column: address.column, offsets: one(4, in: row), buffer: one(3, in: row), bytes: bytes)
        // Contemporary files carry a v4 placeholder beside the actual v5 cell.
        guard let legacy, legacy.count == 12, bytes[legacy.lowerBound] == 4,
              bytes[(legacy.lowerBound + 1)..<legacy.upperBound].allSatisfy({ $0 == 0 }),
              cell.count >= 12, bytes[cell.lowerBound] == 5 else { throw EditError.unsupportedCell }
        return (bytes, cell)
    }

    private static func target(
        _ address: Address, reader: NumbersCellReader, package: IWAEditingPackage,
        streams: inout [String: [UInt8]], tables: inout [UInt64: NumbersPlainTextTable]
    ) throws -> Target? {
        guard let (bytes, cell) = try rawCell(address, reader: reader, package: package, streams: &streams) else { return nil }
        let location = try reader.editLocation(sheetID: address.sheetID, modelID: address.modelID,
                                               row: address.row, column: address.column)
        let start = cell.lowerBound
        let flags = word(bytes, at: start + 8)
        switch bytes[start + 1] {
        case 2, 10:
            // Decimal128, cell and text styles, suggested format, number/currency format.
            guard flags & 1 != 0, flags & ~0x7061 == 0,
                  cell.count == 28 + (flags & ~1).nonzeroBitCount * 4,
                  let number = NumbersDecimal128.value(in: bytes, at: start + 12) else { throw EditError.unsupportedCell }
            return Target(value: .number(number), path: location.tilePath, range: (start + 12)..<(start + 28))
        case 3:
            // Plain string key and display metadata. Formula, controls and rich text have distinct flags.
            guard flags & 8 != 0, flags & ~0x21068 == 0,
                  cell.count == 16 + (flags & ~8).nonzeroBitCount * 4,
                  let table = location.stringTable else { throw EditError.unsupportedCell }
            let key = word(bytes, at: start + 12)
            if tables[table.id] == nil {
                let list = try stream(at: table.path, from: package, cache: &streams)
                let record = try object(table.id, type: 6005, in: list)
                tables[table.id] = try NumbersPlainTextTable(object: record, path: table.path, bytes: list)
            }
            guard let list = tables[table.id], list.path == table.path else { throw EditError.unsupportedCell }
            return try Target(value: .text(list.text(for: key)), path: location.tilePath,
                              range: (start + 12)..<(start + 16), text: (table.id, key))
        default:
            throw EditError.unsupportedCell
        }
    }

    private static func stream(
        at path: String, from package: IWAEditingPackage, cache: inout [String: [UInt8]]
    ) throws -> [UInt8] {
        if let existing = cache[path] { return existing }
        let bytes = try package.stream(at: path)
        cache[path] = bytes
        return bytes
    }

    private static func object(_ id: UInt64, type: UInt64, in bytes: [UInt8]) throws -> IWAEditWire.Object {
        let records = try IWAEditWire.objects(in: bytes).filter { $0.identifier == id }
        guard records.count == 1, let record = records.first, record.type == type else { throw EditError.unsupportedCell }
        return record
    }

    private static func one(_ number: Int, in fields: [IWAEditWire.Field]) throws -> IWAEditWire.Field {
        let matches = fields.filter { $0.number == number }
        guard matches.count == 1, let field = matches.first else { throw EditError.unsupportedCell }
        return field
    }

    private static func cellRange(
        column: Int, offsets: IWAEditWire.Field, buffer: IWAEditWire.Field, bytes: [UInt8]
    ) throws -> Range<Int>? {
        guard offsets.wireType == 2, buffer.wireType == 2, offsets.value.count.isMultiple(of: 2) else {
            throw EditError.unsupportedCell
        }
        guard column <= offsets.value.count / 2 else { return nil }
        var prior = -1
        var start: Int?
        var end = buffer.value.count
        for position in stride(from: offsets.value.lowerBound, to: offsets.value.upperBound, by: 2) {
            let offset = Int(bytes[position]) | (Int(bytes[position + 1]) << 8)
            if offset == 65535 { continue }
            guard offset > prior, offset < buffer.value.count else { throw EditError.unsupportedCell }
            prior = offset
            let current = (position - offsets.value.lowerBound) / 2 + 1
            if current == column { start = offset }
            if current > column, end == buffer.value.count { end = offset }
        }
        guard let start else { return nil }
        return (buffer.value.lowerBound + start)..<(buffer.value.lowerBound + end)
    }

    private static func word(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | (UInt32(bytes[offset + $1]) << (8 * $1)) }
    }
}
