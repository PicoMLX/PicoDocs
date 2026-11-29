import Foundation

/// Wire locations are absolute offsets into the decompressed component. Editing
/// callers can splice supported fields and preserve all unknown bytes verbatim.
enum IWAEditWire {
    struct Object {
        let identifier: UInt64
        let type: UInt64
        let payload: Range<Int>
        let references: [UInt64]
    }

    struct Field {
        let number: Int
        let wireType: Int
        let value: Range<Int>
        let scalar: UInt64?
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
            switch wire {
            case 0:
                let start = cursor.position
                scalar = try cursor.varint()
                content = start..<cursor.position
            case 1: content = try cursor.take(8)
            case 2:
                let length = try cursor.varint()
                content = try cursor.take(length)
            case 5: content = try cursor.take(4)
            default: throw PicoDocsError.fileCorrupted
            }
            result.append(Field(number: Int(number), wireType: wire, value: content, scalar: scalar))
        }
        return result
    }

    static func objects(in stream: [UInt8]) throws -> [Object] {
        var cursor = Cursor(bytes: stream, position: 0, end: stream.count)
        var result: [Object] = []
        var referenceCount = 0
        while cursor.position < cursor.end {
            try Task.checkCancellation()
            let headerSize = try cursor.varint()
            let header = try fields(in: stream, range: cursor.take(headerSize))
            let identifier = try uniqueScalar(1, in: header)
            let infos = header.filter { $0.number == 2 }
            guard !infos.isEmpty else { throw PicoDocsError.fileCorrupted }
            for info in infos {
                guard info.wireType == 2 else { throw PicoDocsError.fileCorrupted }
                guard result.count < 65_536 else { throw PicoDocsError.documentTypeNotSupported }
                let values = try fields(in: stream, range: info.value)
                let type = try uniqueScalar(1, in: values)
                let length = try uniqueScalar(3, in: values)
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
                result.append(Object(identifier: identifier, type: type, payload: try cursor.take(length), references: references))
            }
        }
        return result
    }

    private static func uniqueScalar(_ number: Int, in fields: [Field]) throws -> UInt64 {
        let matches = fields.filter { $0.number == number }
        guard matches.count == 1, let value = matches[0].scalar else { throw PicoDocsError.fileCorrupted }
        return value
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
