import Foundation

/// The finite, ordinary BID representation used in modern Numbers cells.
enum NumbersDecimal128 {
    struct Components {
        let negative: Bool
        let digits: String
        let exponent: Int
    }

    static func components(in bytes: [UInt8], at offset: Int) -> Components? {
        guard offset >= 0, offset <= bytes.count - 16 else { return nil }
        let high = bytes[offset + 15]
        guard (high >> 5) & 3 != 3 else { return nil }
        let exponent = ((Int(high & 0x7F) << 7) | Int(bytes[offset + 14] >> 1)) - 6176
        var magnitude = Array(bytes[offset..<offset + 14])
        magnitude.append(bytes[offset + 14] & 1)
        return Components(negative: high & 0x80 != 0, digits: decimalDigits(magnitude), exponent: exponent)
    }

    static func value(in bytes: [UInt8], at offset: Int) -> Decimal? {
        guard let parts = components(in: bytes, at: offset) else { return nil }
        let expected = normalized(parts)
        let sign = expected.negative ? "-" : ""
        guard expected.digits.count <= 34,
              let result = Decimal(string: "\(sign)\(expected.digits)e\(expected.exponent)", locale: locale),
              let encoded = encode(result), let actual = components(in: encoded, at: 0),
              actual.negative == expected.negative, actual.digits == expected.digits,
              actual.exponent == expected.exponent else { return nil }
        return result
    }

    static func encode(_ value: Decimal) -> [UInt8]? {
        guard !value.isNaN else { return nil }
        var decimal = value
        let text = NSDecimalString(&decimal, locale)
        let pieces = text.split(whereSeparator: { $0 == "e" || $0 == "E" })
        guard let mantissa = pieces.first, pieces.count <= 2 else { return nil }
        let exponent = pieces.count == 2 ? Int(pieces[1]) : 0
        let negative = mantissa.hasPrefix("-")
        let point = mantissa.firstIndex(of: ".")
        let fractionalCount = point.map { mantissa.distance(from: mantissa.index(after: $0), to: mantissa.endIndex) } ?? 0
        let digits = String(mantissa.filter { $0 != "." && $0 != "-" })
        guard let exponent, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let parts = normalized(Components(negative: negative, digits: digits, exponent: exponent - fractionalCount))
        guard parts.digits.count <= 34, (-6176...6111).contains(parts.exponent) else { return nil }

        var bytes = Array(repeating: UInt8(0), count: 16)
        for digit in parts.digits.utf8 {
            var carry = Int(digit - 48)
            for index in 0..<15 {
                let expanded = Int(bytes[index]) * 10 + carry
                bytes[index] = UInt8(expanded & 0xFF)
                carry = expanded >> 8
            }
        }
        let biased = parts.exponent + 6176
        bytes[14] |= UInt8(truncatingIfNeeded: biased << 1)
        bytes[15] = UInt8(biased >> 7) | (parts.negative ? 0x80 : 0)
        return bytes
    }

    private static let locale = Locale(identifier: "en_US_POSIX")

    private static func normalized(_ parts: Components) -> Components {
        var digits = String(parts.digits.drop(while: { $0 == "0" }))
        var exponent = parts.exponent
        guard !digits.isEmpty else { return Components(negative: false, digits: "0", exponent: 0) }
        while digits.last == "0" {
            digits.removeLast()
            exponent += 1
        }
        return Components(negative: parts.negative, digits: digits, exponent: exponent)
    }

    private static func decimalDigits(_ littleEndianMagnitude: [UInt8]) -> String {
        var value = littleEndianMagnitude
        var digits = ""
        while value.contains(where: { $0 != 0 }) {
            var remainder = 0
            for i in value.indices.reversed() {
                let current = (remainder << 8) | Int(value[i])
                value[i] = UInt8(current / 10)
                remainder = current % 10
            }
            digits = String(remainder) + digits
        }
        return digits.isEmpty ? "0" : digits
    }
}
