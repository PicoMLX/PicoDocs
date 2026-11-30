import Foundation

/// A table-local plain string list. Refcounts include all forms of references to
/// the key, so changes are based on the list, not just the editor's visible cells.
struct NumbersPlainTextTable {
    private struct WireEntry {
        let entry: IWAEditWire.Field
        let count: IWAEditWire.Field
        let text: IWAEditWire.Field
    }

    private struct Entry {
        var count: UInt32
        var text: String
        let wire: WireEntry?
        let reusable: Bool
    }

    private let object: IWAEditWire.Object
    let path: String
    private var entries: [UInt32: Entry] = [:]
    private var reusableKeys: [Data: Set<UInt32>] = [:]
    private var changed = Set<UInt32>()
    private let counter: IWAEditWire.Field?
    private var nextKey: UInt32?

    init(object: IWAEditWire.Object, path: String, bytes: [UInt8]) throws {
        self.object = object
        self.path = path
        let fields = try IWAEditWire.fields(in: bytes, range: object.payload)
        guard try Self.field(1, in: fields).scalar == 1 else { throw NumbersCellEditor.EditError.unsupportedCell }
        counter = try? Self.field(2, in: fields)
        var keys = Set<UInt32>()
        for entry in fields where entry.number == 3 {
            try Task.checkCancellation()
            guard entry.wireType == 2 else { throw NumbersCellEditor.EditError.unsupportedCell }
            let parts = try IWAEditWire.fields(in: bytes, range: entry.value)
            guard let key = try Self.field(1, in: parts).scalar.flatMap(UInt32.init(exactly:)),
                  keys.insert(key).inserted else { throw NumbersCellEditor.EditError.unsupportedCell }
            // Preserve entries without an editable text/count layout and keep
            // their keys reserved when adding a new string.
            guard let count = try? Self.field(2, in: parts),
                  let refs = count.scalar.flatMap(UInt32.init(exactly:)),
                  let text = try? Self.field(3, in: parts), text.wireType == 2,
                  let value = String(bytes: bytes[text.value], encoding: .utf8) else { continue }
            let reusable = parts.count == 3
            entries[key] = Entry(count: refs, text: value, wire: .init(entry: entry, count: count, text: text),
                                 reusable: reusable)
            if reusable, refs > 0 { reusableKeys[Data(bytes[text.value]), default: []].insert(key) }
        }
        if let next = counter?.scalar.flatMap(UInt32.init(exactly:)), next > (keys.max() ?? 0) {
            nextKey = next
        }
    }

    func text(for key: UInt32) throws -> String {
        guard let entry = entries[key], entry.count > 0 else { throw NumbersCellEditor.EditError.unsupportedCell }
        return entry.text
    }

    mutating func replace(_ key: UInt32, with text: String) throws -> UInt32 {
        guard var original = entries[key], original.count > 0 else { throw NumbersCellEditor.EditError.unsupportedCell }
        let encoded = Data(text.utf8)
        if original.count == 1 {
            if original.reusable {
                let previous = Data(original.text.utf8)
                reusableKeys[previous]?.remove(key)
                if reusableKeys[previous]?.isEmpty == true { reusableKeys.removeValue(forKey: previous) }
                reusableKeys[encoded, default: []].insert(key)
            }
            original.text = text
            entries[key] = original
            changed.insert(key)
            return key
        }

        let destination: UInt32
        if let existing = reusableKeys[encoded]?.min(), var entry = entries[existing], entry.count < UInt32.max {
            destination = existing
            entry.count += 1
            entries[existing] = entry
        } else {
            guard let allocated = nextKey, allocated < UInt32.max else {
                throw NumbersCellEditor.EditError.unsupportedCell
            }
            destination = allocated
            nextKey = allocated + 1
            entries[allocated] = Entry(count: 1, text: text, wire: nil, reusable: true)
            reusableKeys[encoded, default: []].insert(allocated)
        }
        original.count -= 1
        entries[key] = original
        changed.insert(key)
        changed.insert(destination)
        return destination
    }

    func splices(in bytes: [UInt8]) throws -> [IWAEditWire.Splice] {
        var patches: [IWAEditWire.Splice] = []
        var additions: [UInt8] = []
        for key in changed.sorted() {
            try Task.checkCancellation()
            guard let entry = entries[key] else { throw PicoDocsError.fileCorrupted }
            if let wire = entry.wire {
                var fields: [IWAEditWire.Splice] = []
                if wire.count.scalar != UInt64(entry.count) {
                    fields.append(.init(range: wire.count.value, bytes: IWAEditWire.varint(Int(entry.count))))
                }
                if !bytes[wire.text.value].elementsEqual(entry.text.utf8) {
                    fields.append(try IWAEditWire.replacing(wire.text, with: Array(entry.text.utf8)))
                }
                if !fields.isEmpty {
                    let payload = try IWAEditWire.applying(fields, to: bytes, in: wire.entry.value,
                                                           maximumBytes: IWAEditingPackage.maximumStreamBytes)
                    patches.append(try IWAEditWire.replacing(wire.entry, with: payload))
                }
            } else {
                // A new plain-text entry has key, reference count and string.
                let text = Array(entry.text.utf8)
                var value: [UInt8] = [0x08]
                value += IWAEditWire.varint(Int(key))
                value.append(0x10)
                value += IWAEditWire.varint(Int(entry.count))
                value.append(0x1A)
                value += IWAEditWire.varint(text.count)
                value += text
                additions += [0x1A] + IWAEditWire.varint(value.count) + value
            }
        }
        if !additions.isEmpty {
            guard let counter, let nextKey else { throw PicoDocsError.fileCorrupted }
            patches.append(.init(range: counter.value, bytes: IWAEditWire.varint(Int(nextKey))))
            let end = object.payload.upperBound
            patches.append(.init(range: end..<end, bytes: additions))
        }
        guard !patches.isEmpty else { return [] }
        let payload = try IWAEditWire.applying(patches, to: bytes, in: object.payload,
                                              maximumBytes: IWAEditingPackage.maximumStreamBytes)
        return try IWAEditWire.replacing(object, with: payload)
    }

    private static func field(_ number: Int, in fields: [IWAEditWire.Field]) throws -> IWAEditWire.Field {
        let matches = fields.filter { $0.number == number }
        guard matches.count == 1, let field = matches.first else { throw NumbersCellEditor.EditError.unsupportedCell }
        return field
    }
}
