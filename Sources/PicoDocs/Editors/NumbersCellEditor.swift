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
        return try Self.target(address, reader: reader, package: package, streams: &streams)?.value
    }

    /// Validates every edit against the same original workbook before writing any output.
    public func applyEdits(_ edits: [Edit], to data: Data) throws -> Data {
        try Task.checkCancellation()
        guard !edits.isEmpty else { return data }
        guard edits.count <= 256 else { throw EditError.invalidReplacement }
        let package = try IWAEditingPackage(data)
        let reader = try NumbersCellReader(package: package, editing: true)
        var streams: [String: [UInt8]] = [:]
        var updates: [String: [Range<Int>: Update]] = [:]
        var addresses = Set<Address>()
        for edit in edits {
            try Task.checkCancellation()
            guard addresses.insert(edit.address).inserted else { throw EditError.duplicateTarget }
            guard let target = try Self.target(edit.address, reader: reader, package: package, streams: &streams),
                  Self.matches(target.value, edit.expected) else { throw EditError.staleValue }
            if Self.matches(target.value, edit.replacement) { continue }
            let update: Update
            switch (target.value, edit.replacement) {
            case (.number, .number(let number)):
                guard let encoded = NumbersDecimal128.encode(number) else { throw EditError.invalidReplacement }
                update = .bytes(.init(range: target.range, bytes: encoded))
            case (.text, .text(let text)):
                guard let storage = target.text, let bytes = streams[target.path],
                      !text.isEmpty, text.utf8.count <= Self.maximumTextBytes, !text.utf8.contains(0) else {
                    throw EditError.invalidReplacement
                }
                let replacement = try IWAEditWire.replacing(storage.field, with: Array(text.utf8))
                let entry = try IWAEditWire.applying([replacement], to: bytes, in: storage.entry.value,
                                                     maximumBytes: IWAEditingPackage.maximumStreamBytes)
                update = .entry(storage.object, try IWAEditWire.replacing(storage.entry, with: entry))
            default:
                throw EditError.invalidReplacement
            }
            guard updates[target.path, default: [:]].updateValue(update, forKey: target.range) == nil else {
                throw EditError.duplicateTarget
            }
        }
        var output: [String: [UInt8]] = [:]
        for (path, patches) in updates {
            guard let bytes = streams.removeValue(forKey: path) else { throw PicoDocsError.fileCorrupted }
            var splices: [IWAEditWire.Splice] = []
            var objects: [UInt64: (object: IWAEditWire.Object, entries: [IWAEditWire.Splice])] = [:]
            for update in patches.values {
                switch update {
                case .bytes(let splice): splices.append(splice)
                case .entry(let object, let splice):
                    objects[object.identifier, default: (object, [])].entries.append(splice)
                }
            }
            for (object, entries) in objects.values {
                let payload = try IWAEditWire.applying(entries, to: bytes, in: object.payload,
                                                        maximumBytes: IWAEditingPackage.maximumStreamBytes)
                splices += try IWAEditWire.replacing(object, with: payload)
            }
            output[path] = try IWAEditWire.applying(splices, to: bytes, in: 0..<bytes.count,
                                                    maximumBytes: IWAEditingPackage.maximumStreamBytes)
        }
        return try package.replacingStreams(output)
    }

    private struct Target {
        let value: Value
        let path: String
        let range: Range<Int>
        var text: (object: IWAEditWire.Object, entry: IWAEditWire.Field, field: IWAEditWire.Field)? = nil
    }

    private enum Update {
        case bytes(IWAEditWire.Splice)
        case entry(IWAEditWire.Object, IWAEditWire.Splice)
    }

    private static func matches(_ lhs: Value, _ rhs: Value) -> Bool {
        if case .text(let left) = lhs, case .text(let right) = rhs { return left.utf8.elementsEqual(right.utf8) }
        return lhs == rhs
    }

    private static func target(
        _ address: Address, reader: NumbersCellReader, package: IWAEditingPackage, streams: inout [String: [UInt8]]
    ) throws -> Target? {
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
            return try textTarget(key: word(bytes, at: start + 12), list: table, package: package, streams: &streams)
        default:
            throw EditError.unsupportedCell
        }
    }

    private static func textTarget(
        key: UInt32, list: (id: UInt64, path: String), package: IWAEditingPackage, streams: inout [String: [UInt8]]
    ) throws -> Target {
        let bytes = try stream(at: list.path, from: package, cache: &streams)
        let record = try object(list.id, type: 6005, in: bytes)
        let listFields = try IWAEditWire.fields(in: bytes, range: record.payload)
        guard try one(1, in: listFields).scalar == 1 else { throw EditError.unsupportedCell }
        var target: Target?
        for item in listFields where item.number == 3 {
            guard item.wireType == 2 else { throw EditError.unsupportedCell }
            let entry = try IWAEditWire.fields(in: bytes, range: item.value)
            guard try one(1, in: entry).scalar == UInt64(key) else { continue }
            let field = try one(3, in: entry)
            guard target == nil, try one(2, in: entry).scalar == 1, field.wireType == 2,
                  let text = String(bytes: bytes[field.value], encoding: .utf8) else { throw EditError.unsupportedCell }
            target = Target(value: .text(text), path: list.path, range: field.value, text: (record, item, field))
        }
        guard let target else { throw EditError.unsupportedCell }
        return target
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
