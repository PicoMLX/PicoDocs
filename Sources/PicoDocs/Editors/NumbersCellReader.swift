import Foundation

/// Read-only access to stored inline-string cells in directly placed Numbers tables.
/// Identifiers belong to this workbook snapshot. Coordinates are one-based.
public struct NumbersCellReader: Sendable {
    public struct Table: Equatable, Sendable {
        public let sheetID: UInt64
        public let sheetName: String
        public let modelID: UInt64
        public let name: String
        public let rows: Int
        public let columns: Int
    }

    public enum LookupError: Error, Equatable {
        case unknownTable
        case coordinateOutOfBounds
        case unsupportedStorage
    }

    public let tables: [Table]
    private let objects: [UInt64: IWAArchive.Object]
    private let editingRecords: [UInt64: (path: String, owners: Set<UInt64>)]

    public init(data: Data) throws {
        try self.init(package: IWAEditingPackage(data), editing: false)
    }

    init(package: IWAEditingPackage, editing: Bool) throws {
        let budget = IWAObjectBudget()
        var remaining = 128 << 20
        var objects: [UInt64: IWAArchive.Object] = [:]
        var documents: [IWAArchive.Object] = []
        var ambiguous: Set<UInt64> = []
        var locations: [UInt64: String] = [:]
        var owners: [UInt64: Set<UInt64>] = [:]
        var remainingReferences = 512 * 1024
        for path in package.paths {
            let stream = try package.stream(at: path)
            guard stream.count <= remaining else { throw LookupError.unsupportedStorage }
            remaining -= stream.count
            for record in try IWAEditWire.objects(in: stream) {
                guard budget.reserveInfo(), budget.reserve(record.payload.count) else { try budget.check(); throw LookupError.unsupportedStorage }
                let object = IWAArchive.Object(identifier: record.identifier, type: record.type,
                                               payload: Array(stream[record.payload]), references: [])
                if objects.updateValue(object, forKey: object.identifier) != nil { ambiguous.insert(object.identifier) }
                if path == "Index/Document.iwa", object.type == 1 { documents.append(object) }
                if editing {
                    guard record.references.count <= remainingReferences else { throw LookupError.unsupportedStorage }
                    remainingReferences -= record.references.count
                    if [6002, 6005].contains(record.type) { locations[record.identifier] = path }
                    if record.type == 6001 || record.type == 6316 {
                        for reference in record.references { owners[reference, default: []].insert(record.identifier) }
                    }
                }
            }
            try budget.check()
        }
        for identifier in ambiguous { objects.removeValue(forKey: identifier) }
        guard documents.count == 1, objects[documents[0].identifier] != nil else { throw LookupError.unsupportedStorage }
        let document = try Message(documents[0].payload, budget)
        var result: [Table] = []
        var seenSheets: Set<UInt64> = []
        var seenModels: Set<UInt64> = []
        for sheetReference in try document.messages(1) {
            let sheetID = try sheetReference.integer(1)
            guard seenSheets.insert(sheetID).inserted, let sheet = objects[sheetID], sheet.type == 2 else {
                throw LookupError.unsupportedStorage
            }
            let fields = try Message(sheet.payload, budget)
            let name = try fields.string(1)
            for drawable in try fields.messages(2) {
                guard let info = try objects[drawable.integer(1)] else { throw LookupError.unsupportedStorage }
                guard info.type == 6000 else { continue }
                let modelID = try Message(info.payload, budget).message(2).integer(1)
                guard seenModels.insert(modelID).inserted, let model = objects[modelID], model.type == 6001 else {
                    throw LookupError.unsupportedStorage
                }
                let modelFields = try Message(model.payload, budget)
                guard let rows = try Int(exactly: modelFields.integer(6)), let columns = try Int(exactly: modelFields.integer(7)) else {
                    throw LookupError.unsupportedStorage
                }
                result.append(try Table(sheetID: sheetID, sheetName: name, modelID: modelID,
                                        name: modelFields.string(8), rows: rows, columns: columns))
            }
        }
        self.tables = result
        self.objects = objects
        self.editingRecords = Dictionary(uniqueKeysWithValues: locations.compactMap { id, path in
            guard !ambiguous.contains(id) else { return nil }
            return (id, (path, owners[id] ?? []))
        })
    }

    /// Returns the exact stored inline string, or nil for an absent cell in a decoded row.
    /// Other value types, formula records, and unknown layouts throw unsupportedStorage.
    public func text(sheetID: UInt64, modelID: UInt64, row: Int, column: Int) throws -> String? {
        let budget = IWAObjectBudget()
        let location = try locate(sheetID: sheetID, modelID: modelID, row: row, column: column, budget: budget)
        let rowFields = location.fields
        guard try rowFields.integer(5) == 5, rowFields.values[8] == nil else { throw LookupError.unsupportedStorage }
        let offsets = try rowFields.bytes(7)
        let buffer = try rowFields.bytes(6)
        guard offsets.count.isMultiple(of: 2) else { throw LookupError.unsupportedStorage }
        guard column <= offsets.count / 2 else { return nil }
        var previous = -1
        var start: Int?
        var end = buffer.count
        for i in stride(from: 0, to: offsets.count, by: 2) {
            let offset = Int(offsets[i]) | Int(offsets[i + 1]) << 8
            if offset == 65535 { continue }
            guard offset > previous, offset < buffer.count else { throw LookupError.unsupportedStorage }
            previous = offset
            if i / 2 == column - 1 { start = offset }
            if i / 2 > column - 1, end == buffer.count { end = offset }
        }
        guard let start else { return nil }
        guard end - start >= 16, buffer[start] == 5, buffer[start + 1] == 3 else { throw LookupError.unsupportedStorage }
        func word(_ index: Int) -> UInt64 {
            (0..<4).reduce(0) { $0 | UInt64(buffer[index + $1]) << (8 * $1) }
        }
        // Admit the string-key flag plus only the observed style/format flags.
        let flags = word(start + 8)
        guard flags & 8 != 0, flags & ~UInt64(0x21468) == 0 else { throw LookupError.unsupportedStorage }
        let key = word(start + 12)
        guard let list = try objects[location.store.message(4).integer(1)], list.type == 6005 else { throw LookupError.unsupportedStorage }
        let strings = try Message(list.payload, budget)
        guard try strings.integer(1) == 1 else { throw LookupError.unsupportedStorage }
        let matches = try strings.messages(3).filter { try $0.integer(1) == key }
        guard matches.count == 1 else { throw LookupError.unsupportedStorage }
        return try matches[0].string(3)
    }

    struct EditLocation {
        let tileID: UInt64
        let tilePath: String
        let localRow: UInt64
        let stringTable: (id: UInt64, path: String)?
    }

    func editLocation(sheetID: UInt64, modelID: UInt64, row: Int, column: Int) throws -> EditLocation {
        let target = try locate(sheetID: sheetID, modelID: modelID, row: row, column: column, budget: IWAObjectBudget())
        guard let tile = editingRecords[target.tileID], tile.owners == [modelID] else { throw LookupError.unsupportedStorage }
        let strings: (UInt64, String)?
        if target.store.values[4] != nil {
            let id = try target.store.message(4).integer(1)
            strings = editingRecords[id].flatMap { $0.owners == [modelID] ? (id, $0.path) : nil }
        } else {
            strings = nil
        }
        return EditLocation(tileID: target.tileID, tilePath: tile.path, localRow: target.localRow, stringTable: strings)
    }

    private func locate(sheetID: UInt64, modelID: UInt64, row: Int, column: Int, budget: IWAObjectBudget) throws
        -> (store: Message, tileID: UInt64, localRow: UInt64, fields: Message) {
        guard let table = tables.first(where: { $0.sheetID == sheetID && $0.modelID == modelID }),
              let model = objects[modelID] else { throw LookupError.unknownTable }
        guard row > 0, row <= table.rows, column > 0, column <= table.columns else { throw LookupError.coordinateOutOfBounds }
        let store = try Message(model.payload, budget).message(4)
        let storage = try store.message(3)
        let size = try storage.integer(2)
        guard size > 0 else { throw LookupError.unsupportedStorage }
        let index = UInt64(row - 1)
        let entries = try storage.messages(1).filter { try $0.integer(1) == index / size }
        guard entries.count == 1 else { throw LookupError.unsupportedStorage }
        let tileID = try entries[0].message(2).integer(1)
        guard let tile = objects[tileID], tile.type == 6002 else {
            throw LookupError.unsupportedStorage
        }
        let localRow = index % size
        let rows = try Message(tile.payload, budget).messages(5).filter { try $0.integer(1) == localRow }
        guard rows.count == 1 else { throw LookupError.unsupportedStorage }
        return (store, tileID, localRow, rows[0])
    }

    private struct Message {
        let values: [Int: [ProtobufReader.Value]]
        let budget: IWAObjectBudget

        init(_ bytes: [UInt8], _ budget: IWAObjectBudget) throws {
            self.budget = budget
            var reader = ProtobufReader(bytes, objectBudget: budget)
            var values: [Int: [ProtobufReader.Value]] = [:]
            while let field = reader.next() {
                guard budget.reserve(64) else { break }
                values[field.number, default: []].append(field.value)
            }
            try budget.check()
            guard !reader.malformed else { throw LookupError.unsupportedStorage }
            self.values = values
        }

        func integer(_ field: Int) throws -> UInt64 {
            guard let items = values[field], items.count == 1, case .varint(let value) = items[0] else { throw LookupError.unsupportedStorage }
            return value
        }

        func bytes(_ field: Int) throws -> [UInt8] {
            guard let items = values[field], items.count == 1, case .length(let bytes) = items[0] else { throw LookupError.unsupportedStorage }
            return bytes
        }

        func string(_ field: Int) throws -> String {
            guard let text = try String(bytes: bytes(field), encoding: .utf8) else { throw LookupError.unsupportedStorage }
            return text
        }

        func message(_ field: Int) throws -> Message { try Message(bytes(field), budget) }

        func messages(_ field: Int) throws -> [Message] {
            try (values[field] ?? []).map {
                guard case .length(let bytes) = $0 else { throw LookupError.unsupportedStorage }
                return try Message(bytes, budget)
            }
        }
    }
}
