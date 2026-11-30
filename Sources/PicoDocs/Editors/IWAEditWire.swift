import Foundation

/// Wire locations are absolute offsets into the decompressed component. Editing
/// callers can splice supported fields and preserve all unknown bytes verbatim.
enum IWAEditWire {
    struct Object {
        let identifier: UInt64
        let type: UInt64
        let payload: Range<Int>
        let references: [UInt64]
        let envelope: Envelope?
    }

    struct Envelope {
        let headerPrefix: Range<Int>
        let headerSize: Int
        let messageInfo: Field
        let payloadSize: Range<Int>
    }

    struct Field {
        let number: Int
        let wireType: Int
        let value: Range<Int>
        let scalar: UInt64?
        let lengthPrefix: Range<Int>?
    }

    struct Splice {
        let range: Range<Int>
        let bytes: [UInt8]
    }

    static func fields(in bytes: [UInt8], range: Range<Int>) throws -> [Field] {
        guard range.lowerBound >= 0, range.upperBound <= bytes.count else { throw PicoDocsError.fileCorrupted }
        var cursor = Cursor(bytes: bytes, position: range.lowerBound, end: range.upperBound)
        var result: [Field] = []
        while cursor.position < cursor.end {
            try Task.checkCancellation()
            guard result.count < 65_536 else { throw PicoDocsError.documentTypeNotSupported }
            let tag = try cursor.varint()
            let number = tag >> 3
            guard number > 0, number < 1 << 29 else { throw PicoDocsError.fileCorrupted }
            let wire = Int(tag & 7)
            let content: Range<Int>
            var scalar: UInt64?
            var lengthPrefix: Range<Int>?
            switch wire {
            case 0:
                let start = cursor.position
                scalar = try cursor.varint()
                content = start..<cursor.position
            case 1: content = try cursor.take(8)
            case 2:
                let start = cursor.position
                let length = try cursor.varint()
                lengthPrefix = start..<cursor.position
                content = try cursor.take(length)
            case 5: content = try cursor.take(4)
            default: throw PicoDocsError.fileCorrupted
            }
            result.append(Field(number: Int(number), wireType: wire, value: content, scalar: scalar,
                                lengthPrefix: lengthPrefix))
        }
        return result
    }

    static func objects(in stream: [UInt8]) throws -> [Object] {
        var cursor = Cursor(bytes: stream, position: 0, end: stream.count)
        var result: [Object] = []
        var referenceCount = 0
        while cursor.position < cursor.end {
            try Task.checkCancellation()
            let headerStart = cursor.position
            let headerSize = try cursor.varint()
            let headerPrefix = headerStart..<cursor.position
            let headerBytes = try cursor.take(headerSize)
            let header = try fields(in: stream, range: headerBytes)
            let identifier = try uniqueScalar(1, in: header)
            let infos = header.filter { $0.number == 2 }
            guard !infos.isEmpty else { throw PicoDocsError.fileCorrupted }
            for info in infos {
                guard info.wireType == 2 else { throw PicoDocsError.fileCorrupted }
                guard result.count < 65_536 else { throw PicoDocsError.documentTypeNotSupported }
                let values = try fields(in: stream, range: info.value)
                let type = try uniqueScalar(1, in: values)
                let lengthField = try scalarField(3, in: values)
                guard let length = lengthField.scalar else { throw PicoDocsError.fileCorrupted }
                var references: [UInt64] = []
                for field in values where field.number == 5 {
                    if field.wireType == 0, let id = field.scalar {
                        references.append(id)
                    } else if field.wireType == 2 {
                        var packed = Cursor(bytes: stream, position: field.value.lowerBound, end: field.value.upperBound)
                        while packed.position < packed.end {
                            guard references.count < 262_144 - referenceCount else { throw PicoDocsError.documentTypeNotSupported }
                            references.append(try packed.varint())
                        }
                    } else {
                        throw PicoDocsError.fileCorrupted
                    }
                    guard references.count <= 262_144 - referenceCount else { throw PicoDocsError.documentTypeNotSupported }
                }
                referenceCount += references.count
                let envelope = infos.count == 1
                    ? Envelope(headerPrefix: headerPrefix, headerSize: headerBytes.count, messageInfo: info,
                               payloadSize: lengthField.value)
                    : nil
                result.append(Object(identifier: identifier, type: type, payload: try cursor.take(length),
                                     references: references, envelope: envelope))
            }
        }
        return result
    }

    /// Replaces a field's body and accounts for any change in its varint width.
    static func replacing(_ field: Field, with bytes: [UInt8]) throws -> Splice {
        guard let prefix = field.lengthPrefix else { throw PicoDocsError.fileCorrupted }
        if bytes.count == field.value.count { return Splice(range: field.value, bytes: bytes) }
        return Splice(range: prefix.lowerBound..<field.value.upperBound, bytes: varint(bytes.count) + bytes)
    }

    /// Replaces a single-message object's payload and updates its wire lengths.
    static func replacing(_ object: Object, with bytes: [UInt8]) throws -> [Splice] {
        var splices = [Splice(range: object.payload, bytes: bytes)]
        guard bytes.count != object.payload.count else { return splices }
        guard let envelope = object.envelope, let infoPrefix = envelope.messageInfo.lengthPrefix else {
            throw PicoDocsError.documentTypeNotSupported
        }
        let payloadSize = varint(bytes.count)
        splices.append(Splice(range: envelope.payloadSize, bytes: payloadSize))
        let infoDelta = payloadSize.count - envelope.payloadSize.count
        if infoDelta != 0 {
            let infoSize = varint(envelope.messageInfo.value.count + infoDelta)
            splices.append(Splice(range: infoPrefix, bytes: infoSize))
            let headerDelta = infoDelta + infoSize.count - infoPrefix.count
            if headerDelta != 0 {
                splices.append(Splice(range: envelope.headerPrefix, bytes: varint(envelope.headerSize + headerDelta)))
            }
        }
        return splices
    }

    static func applying(_ splices: [Splice], to bytes: [UInt8], in bounds: Range<Int>, maximumBytes: Int) throws -> [UInt8] {
        guard bounds.lowerBound >= 0, bounds.upperBound <= bytes.count else { throw PicoDocsError.fileCorrupted }
        let ordered = splices.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var end = bounds.lowerBound
        var size = bounds.count
        for splice in ordered {
            guard splice.range.lowerBound >= end, splice.range.upperBound <= bounds.upperBound else {
                throw PicoDocsError.fileCorrupted
            }
            size += splice.bytes.count - splice.range.count
            end = splice.range.upperBound
        }
        guard size <= maximumBytes else { throw PicoDocsError.documentTypeNotSupported }
        var result: [UInt8] = []
        result.reserveCapacity(size)
        var start = bounds.lowerBound
        for splice in ordered {
            try Task.checkCancellation()
            result.append(contentsOf: bytes[start..<splice.range.lowerBound])
            result.append(contentsOf: splice.bytes)
            start = splice.range.upperBound
        }
        result.append(contentsOf: bytes[start..<bounds.upperBound])
        return result
    }

    static func varint(_ unsignedValue: Int) -> [UInt8] {
        var value = unsignedValue
        var bytes: [UInt8] = []
        while value >= 128 {
            bytes.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        bytes.append(UInt8(value))
        return bytes
    }

    private static func uniqueScalar(_ number: Int, in fields: [Field]) throws -> UInt64 {
        guard let value = try scalarField(number, in: fields).scalar else { throw PicoDocsError.fileCorrupted }
        return value
    }

    private static func scalarField(_ number: Int, in fields: [Field]) throws -> Field {
        let matches = fields.filter { $0.number == number }
        guard matches.count == 1, let field = matches.first, field.wireType == 0 else { throw PicoDocsError.fileCorrupted }
        return field
    }

    private struct Cursor {
        let bytes: [UInt8]
        var position: Int
        let end: Int

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard position < end else { throw PicoDocsError.fileCorrupted }
                let byte = bytes[position]
                position += 1
                guard shift < 63 || byte <= 1 else { throw PicoDocsError.fileCorrupted }
                value |= UInt64(byte & 0x7F) << shift
                if byte < 128 { return value }
            }
            throw PicoDocsError.fileCorrupted
        }

        mutating func take(_ count: UInt64) throws -> Range<Int> {
            guard count <= UInt64(end - position) else { throw PicoDocsError.fileCorrupted }
            let start = position
            position += Int(count)
            return start..<position
        }
    }
}
