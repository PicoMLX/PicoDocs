import Foundation

/// Edits printable ASCII body text in modern Pages documents. Replacements must
/// fit one native text field and preserve its length. Header and footer storage,
/// tables, and text in auxiliary components are outside the editable snapshot.
/// Native smart fields (including links and generated dates) are read-only.
/// Body text with tracked changes is unsupported.
public struct PagesEditor: DocumentEditor {
    private static let path = "Index/Document.iwa"

    public init() {}

    public func accepts(_ info: StreamInfo) -> Bool { info.detectedFormat == .pages }

    public func editableText(_ data: Data) throws -> String {
        let package = try IWAEditingPackage(data)
        return try body(in: package.stream(at: Self.path)).text
    }

    public func applyEdits(_ edits: [TextEdit], to data: Data) throws -> EditResult {
        let package = try IWAEditingPackage(data)
        var stream = try package.stream(at: Self.path)
        let body = try body(in: stream)
        let matches = try TextEditMatcher.resolve(edits, in: body.text)
        let counts = matches.map(\.count)
        let changed = try body.apply(edits, matches: matches, to: &stream)
        return EditResult(data: changed ? try package.replacingStreams([Self.path: stream]) : data, applied: counts)
    }

    /// Replace a simple, single-line body without guessing at attachments or
    /// indexed style metadata in a richer document. Experimental.
    public func replacingSimpleBody(expected: String, with value: String, in data: Data) throws -> Data {
        let package = try IWAEditingPackage(data)
        let stream = try package.stream(at: Self.path)
        let record = try storage(in: stream)
        guard let range = try KeynoteTextEditor.simpleText(in: stream, payload: record.payload, unicode: true),
              stream[range].elementsEqual(expected.utf8) else {
            throw Authoring.Failure.unsupported("Expected one matching single-style Pages body")
        }
        let result = try LegacyText.rewrite(value, range: range, in: stream)
        return try package.replacingStreams([Self.path: result])
    }

    private func storage(in stream: [UInt8]) throws -> IWAEditWire.Object {
        let objects = try IWAEditWire.objects(in: stream)
        // TP.DocumentArchive field 4 references the main text storage. Other
        // kind-0 storages (e.g. text boxes) may share this component.
        let roots = objects.filter { $0.type == 10000 }
        guard roots.count == 1, let root = roots.first else { throw PicoDocsError.documentTypeNotSupported }
        let references = try IWAEditWire.fields(in: stream, range: root.payload).filter { $0.number == 4 }
        guard references.count == 1, let reference = references.first, reference.wireType == 2 else {
            throw PicoDocsError.documentTypeNotSupported
        }
        let ids = try IWAEditWire.fields(in: stream, range: reference.value).filter { $0.number == 1 }
        guard ids.count == 1, let id = ids.first?.scalar else { throw PicoDocsError.fileCorrupted }
        let storages = objects.filter { $0.identifier == id && $0.type == 2001 }
        guard storages.count == 1, let storage = storages.first else { throw PicoDocsError.fileCorrupted }
        return storage
    }

    private func body(in stream: [UInt8]) throws -> Body {
        let storage = try storage(in: stream)
        let fields = try IWAEditWire.fields(in: stream, range: storage.payload)
        let kinds = fields.filter { $0.number == 1 }
        guard kinds.count <= 1, kinds.allSatisfy({ $0.scalar == 0 }) else {
            throw PicoDocsError.documentTypeNotSupported
        }
        return try Body(fields: fields, stream: stream)
    }
}

private struct Body {
    struct Run {
        let units: Range<Int>
        /// Add this displacement to a UTF-8 snapshot offset to obtain the stream offset.
        let displacement: Int
    }

    var text = ""
    var runs: [Run] = []
    var smartFields: [Range<Int>] = []

    init(fields: [IWAEditWire.Field], stream: [UInt8]) throws {
        // TSWP stores tracked insertions and deletions separately from the
        // text they annotate. Reject revisions before exposing that text.
        for table in fields where table.number == 21 || table.number == 22 {
            guard table.wireType == 2 else { throw PicoDocsError.fileCorrupted }
            guard table.value.isEmpty else { throw PicoDocsError.editCrossesBoundary(kind: .trackedChange) }
        }
        var units = 0
        var bytes = 0
        for field in fields where field.number == 3 {
            guard field.wireType == 2, let value = String(bytes: stream[field.value], encoding: .utf8) else {
                throw PicoDocsError.fileCorrupted
            }
            let end = units + value.utf16.count
            runs.append(Run(units: units..<end, displacement: field.value.lowerBound - bytes))
            text.append(value)
            units = end
            bytes += field.value.count
        }

        // TSWP storage field 11 is an indexed smart-field table. A reference
        // applies until the next offset, including when its object type is unknown.
        var previous = -1
        var active = false
        for wrapper in fields where wrapper.number == 11 {
            guard wrapper.wireType == 2 else { throw PicoDocsError.fileCorrupted }
            for entry in try IWAEditWire.fields(in: stream, range: wrapper.value) {
                guard entry.number == 1, entry.wireType == 2 else { throw PicoDocsError.documentTypeNotSupported }
                let parts = try IWAEditWire.fields(in: stream, range: entry.value)
                let offsets = parts.filter { $0.number == 1 }
                guard offsets.count == 1, let scalar = offsets.first?.scalar, let offset = Int(exactly: scalar),
                      previous < offset, offset <= units else { throw PicoDocsError.fileCorrupted }
                if active { smartFields.append(previous..<offset) }
                active = parts.contains { $0.number == 2 }
                previous = offset
            }
        }
        if active { smartFields.append(previous..<units) }
    }

    func apply(_ edits: [TextEdit], matches: [[Range<Int>]], to stream: inout [UInt8]) throws -> Bool {
        var targets: [(range: Range<Int>, edit: Int)] = []
        for (index, edit) in edits.enumerated() {
            guard edit.find.utf8.count == edit.replace.utf8.count,
                  edit.find.utf8.allSatisfy({ (32...126).contains($0) }),
                  edit.replace.utf8.allSatisfy({ (32...126).contains($0) }) else {
                throw PicoDocsError.editRequiresEqualLengthASCII
            }
            targets.append(contentsOf: matches[index].map { ($0, index) })
        }
        targets.sort { $0.range.lowerBound < $1.range.lowerBound }

        var run = 0
        var smart = 0
        var cursor = text.startIndex
        var units = 0
        var bytes = 0
        var changed = false
        for target in targets {
            try Task.checkCancellation()
            let range = target.range
            while run < runs.count && runs[run].units.upperBound <= range.lowerBound { run += 1 }
            guard run < runs.count, range.upperBound <= runs[run].units.upperBound else {
                throw PicoDocsError.editCrossesBoundary(kind: .field)
            }
            while smart < smartFields.count && smartFields[smart].upperBound <= range.lowerBound { smart += 1 }
            if smart < smartFields.count && smartFields[smart].overlaps(range) {
                throw PicoDocsError.editCrossesBoundary(kind: .field)
            }
            let edit = edits[target.edit]
            guard edit.find != edit.replace else { continue }
            let start = text.utf16.index(cursor, offsetBy: range.lowerBound - units)
            bytes += text.utf8.distance(from: cursor, to: start)
            let offset = runs[run].displacement + bytes
            stream.replaceSubrange(offset..<(offset + range.count), with: edit.replace.utf8)
            cursor = start
            units = range.lowerBound
            changed = true
        }
        return changed
    }
}
