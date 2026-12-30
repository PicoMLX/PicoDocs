import Foundation

/// A direct slide drawable with independently owned, editable text. Identifiers
/// are archive object IDs, so callers can distinguish duplicate labels.
public struct KeynoteTextObject: Equatable, Sendable {
    public let slideID: UInt64
    public let drawableID: UInt64
    public let storageID: UInt64
    public let text: String
}

/// Native, whole-label edits for Keynote. Only printable ASCII labels with a
/// single style run are exposed. Replacement preserves all encoded offsets.
public struct KeynoteTextEditor: Sendable {
    private let unicode: Bool
    public init() { unicode = false }

    /// Opt in to experimental variable-length Unicode labels with a single style run.
    public init(experimentalUnicode: Bool) { unicode = experimentalUnicode }

    /// Collections follow presentation order and drawable order within each slide.
    public func textObjects(in data: Data) throws -> [KeynoteTextObject] {
        try targets(in: IWAEditingPackage(data)).map(\.object)
    }

    /// Revalidates ownership and the original text before updating the label.
    public func replacingText(in object: KeynoteTextObject, with replacement: String, in data: Data) throws -> Data {
        let package = try IWAEditingPackage(data)
        guard let target = try targets(in: package).first(where: { $0.object == object }) else {
            throw PicoDocsError.editCrossesBoundary(kind: .object)
        }
        if unicode {
            guard target.object.text.utf8.elementsEqual(object.text.utf8) else {
                throw PicoDocsError.editCrossesBoundary(kind: .object)
            }
            let stream = try package.stream(at: target.path)
            let result = try LegacyText.rewrite(replacement, range: target.range, in: stream)
            return try package.replacingStreams([target.path: result])
        }
        guard replacement.utf8.count == target.range.count,
              replacement.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw PicoDocsError.editRequiresEqualLengthASCII
        }
        if replacement == object.text { return data }
        var bytes = try package.stream(at: target.path)
        bytes.replaceSubrange(target.range, with: replacement.utf8)
        return try package.replacingStreams([target.path: bytes])
    }

    private struct Target {
        let object: KeynoteTextObject
        let path: String
        let range: Range<Int>
    }

    private func targets(in package: IWAEditingPackage) throws -> [Target] {
        var identifiers = Set<UInt64>()
        var duplicates = Set<UInt64>()
        // Zero means more than one owner. Zero IDs cannot identify an editable object.
        var owners: [UInt64: UInt64] = [:]
        var candidates: [Target] = []
        var deck: Deck?
        var slideIDs = Set<UInt64>()
        guard package.paths.contains("Index/Document.iwa") else { throw PicoDocsError.documentTypeNotSupported }
        var remainingBytes = 128 * 1024 * 1024
        var remainingRecords = 512 * 1024
        for path in package.paths.sorted() {
            try Task.checkCancellation()
            let stream = try package.stream(at: path)
            guard stream.count <= remainingBytes else { throw PicoDocsError.fileCorrupted }
            remainingBytes -= stream.count
            let objects = try IWAEditWire.objects(in: stream)
            for object in objects {
                guard remainingRecords > object.references.count else { throw PicoDocsError.fileCorrupted }
                remainingRecords -= 1 + object.references.count
                if !identifiers.insert(object.identifier).inserted { duplicates.insert(object.identifier) }
                for reference in object.references {
                    if let prior = owners[reference], prior != object.identifier {
                        owners[reference] = 0
                    } else {
                        owners[reference] = object.identifier
                    }
                }
            }
            if path == "Index/Document.iwa" {
                deck = try presentation(in: stream, objects: objects)
            } else if KeynoteConverter.isSlide(path) {
                let slides = objects.filter { $0.type == KeynoteConverter.slideArchiveType }
                if slides.count == 1, let slide = slides.first { slideIDs.insert(slide.identifier) }
                candidates += try slideTargets(objects, in: stream, path: path)
            }
        }
        guard let deck, deck.graphIDs.isDisjoint(with: duplicates),
              slideIDs.isSuperset(of: deck.slideIDs) else { throw PicoDocsError.documentTypeNotSupported }
        let owned = candidates.filter { target in
            let object = target.object
            return !duplicates.contains(object.slideID) && !duplicates.contains(object.drawableID)
                && !duplicates.contains(object.storageID) && owners[object.drawableID] == object.slideID
                && owners[object.storageID] == object.drawableID
        }
        let bySlide = Dictionary(grouping: owned) { $0.object.slideID }
        return deck.slideIDs.flatMap { bySlide[$0] ?? [] }
    }

    private struct Deck {
        var graphIDs: Set<UInt64>
        var slideIDs: [UInt64]
    }

    /// The root's presentation contains an inline slide tree. Each field 2
    /// points to a slide node whose field 2 identifies the slide itself.
    private func presentation(in bytes: [UInt8], objects: [IWAEditWire.Object]) throws -> Deck {
        let unsupported = PicoDocsError.documentTypeNotSupported
        let byID = Dictionary(objects.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        guard let root = byID[1], root.type == 1,
              let pointer = Self.single(2, in: try IWAEditWire.fields(in: bytes, range: root.payload)),
              let id = try Self.reference(pointer, in: bytes), root.references.contains(id),
              let presentation = byID[id], presentation.type == 2,
              let tree = Self.single(3, in: try IWAEditWire.fields(in: bytes, range: presentation.payload)),
              tree.wireType == 2 else { throw unsupported }
        let presentationReferences = Set(presentation.references)
        var deck = Deck(graphIDs: [1, id], slideIDs: [])
        for field in try IWAEditWire.fields(in: bytes, range: tree.value) {
            guard field.number == 2, let nodeID = try Self.reference(field, in: bytes),
                  presentationReferences.contains(nodeID), deck.graphIDs.insert(nodeID).inserted,
                  let node = byID[nodeID], node.type == 4,
                  let pointer = Self.single(2, in: try IWAEditWire.fields(in: bytes, range: node.payload)),
                  let slideID = try Self.reference(pointer, in: bytes), node.references.contains(slideID),
                  deck.graphIDs.insert(slideID).inserted else { throw unsupported }
            deck.slideIDs.append(slideID)
        }
        return deck
    }

    private func slideTargets(_ objects: [IWAEditWire.Object], in bytes: [UInt8], path: String) throws -> [Target] {
        let slides = objects.filter { $0.type == KeynoteConverter.slideArchiveType }
        guard slides.count == 1, let slide = slides.first, slide.identifier != 0 else { return [] }
        let byID = Dictionary(objects.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        let fields = try IWAEditWire.fields(in: bytes, range: slide.payload)
        var seen = Set<UInt64>()
        var targets: [Target] = []
        for field in fields where field.number == 7 {
            try Task.checkCancellation()
            guard let drawableID = try Self.reference(field, in: bytes), seen.insert(drawableID).inserted,
                  let drawable = byID[drawableID], drawable.type == 7 || drawable.type == 2011 else { continue }
            var shape = try IWAEditWire.fields(in: bytes, range: drawable.payload)
            if drawable.type == 7 {
                guard let base = Self.single(1, in: shape), base.wireType == 2 else { continue }
                shape = try IWAEditWire.fields(in: bytes, range: base.value)
            }
            guard let first = Self.single(2, in: shape), let second = Self.single(4, in: shape),
                  let storageID = try Self.reference(first, in: bytes), try Self.reference(second, in: bytes) == storageID,
                  let storage = byID[storageID], storage.type == 2001,
                  let range = try Self.simpleText(in: bytes, payload: storage.payload, unicode: unicode) else { continue }
            let text = String(decoding: bytes[range], as: UTF8.self)
            targets.append(Target(object: KeynoteTextObject(slideID: slide.identifier, drawableID: drawableID,
                                                           storageID: storageID, text: text), path: path, range: range))
        }
        return targets
    }

    private static func single(_ number: Int, in fields: [IWAEditWire.Field]) -> IWAEditWire.Field? {
        var found: IWAEditWire.Field?
        for field in fields where field.number == number {
            if found != nil { return nil }
            found = field
        }
        return found
    }

    private static func reference(_ field: IWAEditWire.Field, in bytes: [UInt8]) throws -> UInt64? {
        guard field.wireType == 2 else { return nil }
        let fields = try IWAEditWire.fields(in: bytes, range: field.value)
        guard fields.count == 1, let id = fields.first, id.number == 1, let value = id.scalar, value != 0 else { return nil }
        return value
    }

    /// Admit only the simple storage layout verified in the real Keynote fixture.
    /// A run starting inside the label, an attachment or unknown metadata hides the label.
    static func simpleText(in bytes: [UInt8], payload: Range<Int>, unicode: Bool) throws -> Range<Int>? {
        let fields = try IWAEditWire.fields(in: bytes, range: payload)
        var seen = Set<Int>()
        var text: Range<Int>?
        for field in fields {
            guard seen.insert(field.number).inserted else { return nil }
            switch field.number {
            case 1:
                guard field.scalar == 0 else { return nil }
            case 2:
                guard try reference(field, in: bytes) != nil else { return nil }
            case 3:
                guard field.wireType == 2, !field.value.isEmpty,
                      let string = String(bytes: bytes[field.value], encoding: .utf8),
                      unicode ? LegacyText.supported(string) : bytes[field.value].allSatisfy({ (32...126).contains($0) }) else { return nil }
                text = field.value
            case 5, 6, 7, 14, 19, 24, 28:
                guard field.wireType == 2 else { return nil }
                let table = try IWAEditWire.fields(in: bytes, range: field.value)
                guard table.count == 1, let entry = table.first, entry.number == 1, entry.wireType == 2 else { return nil }
                let run = try IWAEditWire.fields(in: bytes, range: entry.value)
                guard single(1, in: run)?.scalar == 0 else { return nil }
            case 10:
                guard field.scalar != nil else { return nil }
            default:
                return nil
            }
        }
        return text
    }
}
