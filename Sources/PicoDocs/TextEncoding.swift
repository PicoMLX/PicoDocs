import Foundation
#if canImport(Darwin)
import CoreFoundation
#endif
#if canImport(Glibc)
import Glibc
#endif

enum TextEncoding {
    static func decode(_ bytes: some Collection<UInt8>, encoding: String.Encoding) -> String? {
        #if canImport(Glibc)
        if let charset = iconvEncodings[encoding] {
            if let decoded = bytes.withContiguousStorageIfAvailable({
                decodeLegacy(UnsafeRawBufferPointer($0), charset: charset)
            }) {
                return decoded
            }
            return Array(bytes).withUnsafeBytes { decodeLegacy($0, charset: charset) }
        }
        #endif
        return String(bytes: bytes, encoding: encoding)
    }

    static func encoding(ianaName name: String) -> String.Encoding? {
        #if canImport(Darwin)
        return foundationEncoding(CFStringConvertIANACharSetNameToEncoding(name as CFString))
        #else
        let name = name.lowercased()
        if let encoding = ianaEncodings[name] { return encoding }
        for prefix in ["windows-", "cp"] where name.hasPrefix(prefix) {
            guard let codepage = Int(name.dropFirst(prefix.count)) else { return nil }
            return windowsEncodings[codepage]
        }
        return nil
        #endif
    }

    static func encoding(windowsCodepage codepage: Int) -> String.Encoding? {
        guard codepage > 0, let value = UInt32(exactly: codepage) else { return nil }
        #if canImport(Darwin)
        return foundationEncoding(CFStringConvertWindowsCodepageToEncoding(value))
        #else
        return windowsEncodings[Int(value)]
        #endif
    }

    #if canImport(Darwin)
    private static func foundationEncoding(_ encoding: CFStringEncoding) -> String.Encoding? {
        guard encoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
    }
    #else
    // CoreFoundation-compatible IDs cover code pages without named constants.
    private static let ianaEncodings: [String: String.Encoding] = [
        "utf-8": .utf8, "utf8": .utf8,
        "utf-16": .utf16, "utf-16be": .utf16BigEndian, "utf-16le": .utf16LittleEndian,
        "utf-32": .utf32, "utf-32be": .utf32BigEndian, "utf-32le": .utf32LittleEndian,
        "ascii": .ascii, "us-ascii": .ascii,
        "iso-8859-1": .isoLatin1, "latin1": .isoLatin1,
        "iso-8859-2": .isoLatin2, "latin2": .isoLatin2,
        "shift-jis": .shiftJIS, "sjis": .shiftJIS, "windows-31j": .shiftJIS,
        "shift_jis": .init(rawValue: 0x80000A01),
        "gbk": .init(rawValue: 0x80000631),
        "uhc": .init(rawValue: 0x80000422),
        "big5": .init(rawValue: 0x80000A03),
        "euc-jp": .japaneseEUC, "iso-2022-jp": .iso2022JP,
        "macintosh": .macOSRoman, "mac-roman": .macOSRoman,
        "macroman": .macOSRoman, "x-mac-roman": .macOSRoman,
    ]

    private static let windowsEncodings: [Int: String.Encoding] = [
        65001: .utf8,
        1200: .utf16, 1201: .utf16BigEndian,
        12000: .utf32LittleEndian, 12001: .utf32BigEndian,
        20127: .ascii, 28591: .isoLatin1, 28592: .isoLatin2,
        1250: .windowsCP1250, 1251: .windowsCP1251, 1252: .windowsCP1252,
        1253: .windowsCP1253, 1254: .windowsCP1254,
        1255: .init(rawValue: 0x80000505), 1256: .init(rawValue: 0x80000506),
        1257: .init(rawValue: 0x80000507), 1258: .init(rawValue: 0x80000508),
        932: .shiftJIS, 936: .init(rawValue: 0x80000421), 949: .init(rawValue: 0x80000422),
        950: .init(rawValue: 0x80000423), 1361: .init(rawValue: 0x80000510),
        51932: .japaneseEUC, 50220: .iso2022JP, 10000: .macOSRoman,
    ]
    #endif

    #if canImport(Glibc)
    // Linux Foundation does not decode every legacy encoding it identifies.
    private static let iconvEncodings: [String.Encoding: String] = [
        .ascii: "ASCII", .isoLatin1: "ISO-8859-1", .isoLatin2: "ISO-8859-2",
        .windowsCP1250: "CP1250", .windowsCP1251: "CP1251", .windowsCP1252: "CP1252",
        .windowsCP1253: "CP1253", .windowsCP1254: "CP1254",
        .init(rawValue: 0x80000505): "CP1255", .init(rawValue: 0x80000506): "CP1256",
        .init(rawValue: 0x80000507): "CP1257", .init(rawValue: 0x80000508): "CP1258",
        .shiftJIS: "CP932", .init(rawValue: 0x80000A01): "SHIFT_JIS",
        .init(rawValue: 0x80000421): "CP936", .init(rawValue: 0x80000631): "GBK",
        .init(rawValue: 0x80000422): "CP949", .init(rawValue: 0x80000423): "CP950",
        .init(rawValue: 0x80000A03): "BIG5", .init(rawValue: 0x80000510): "JOHAB",
        .japaneseEUC: "EUC-JP", .iso2022JP: "ISO-2022-JP", .macOSRoman: "MACINTOSH",
    ]

    private static func decodeLegacy(_ input: UnsafeRawBufferPointer, charset: String) -> String? {
        guard !input.isEmpty else { return "" }
        guard let converter = iconv_open("UTF-8", charset), converter != iconv_t(bitPattern: -1) else {
            return nil
        }
        defer { iconv_close(converter) }

        let capacity = min(max(input.count, 16), 16 * 1024)
        return withUnsafeTemporaryAllocation(byteCount: capacity, alignment: 1) { output in
            // iconv advances the input pointer without modifying the source bytes.
            var source = UnsafeMutablePointer(mutating: input.baseAddress?.assumingMemoryBound(to: CChar.self))
            var sourceRemaining = input.count
            var utf8 = Data()
            while true {
                var destination = output.baseAddress?.assumingMemoryBound(to: CChar.self)
                var destinationRemaining = output.count
                let result = iconv(converter, &source, &sourceRemaining, &destination, &destinationRemaining)
                let produced = output.count - destinationRemaining
                guard result != -1 || (errno == E2BIG && produced > 0) else { return nil }
                let chunk = output.prefix(produced)
                if result != -1, utf8.isEmpty {
                    return String(decoding: chunk, as: UTF8.self)
                }
                utf8.append(contentsOf: chunk)
                if result != -1 { return String(decoding: utf8, as: UTF8.self) }
            }
        }
    }
    #endif
}
