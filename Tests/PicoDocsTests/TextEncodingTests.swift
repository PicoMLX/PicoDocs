import Foundation
import Testing
@testable import PicoDocs

struct TextEncodingTests {
    @Test(arguments: [
        ("UTF-8", String.Encoding.utf8), ("UTF-16", .utf16),
        ("UTF-16BE", .utf16BigEndian), ("UTF-16LE", .utf16LittleEndian),
        ("UTF-32", .utf32), ("UTF-32BE", .utf32BigEndian), ("UTF-32LE", .utf32LittleEndian),
        ("US-ASCII", .ascii), ("ISO-8859-1", .isoLatin1), ("ISO-8859-2", .isoLatin2),
        ("Windows-1251", .windowsCP1251), ("Windows-31J", .shiftJIS),
        ("Shift_JIS", .init(rawValue: 0x80000A01)),
        ("GBK", .init(rawValue: 0x80000631)), ("Windows-949", .init(rawValue: 0x80000422)),
        ("Big5", .init(rawValue: 0x80000A03)),
        ("EUC-JP", .japaneseEUC), ("ISO-2022-JP", .iso2022JP), ("macintosh", .macOSRoman),
    ])
    func looksUpIANANames(_ name: String, expected: String.Encoding) {
        #expect(TextEncoding.encoding(ianaName: name) == expected)
    }

    @Test(arguments: [
        (1250, String.Encoding.windowsCP1250), (1251, .windowsCP1251), (1252, .windowsCP1252),
        (1253, .windowsCP1253), (1254, .windowsCP1254),
        (1255, .init(rawValue: 0x80000505)), (1256, .init(rawValue: 0x80000506)),
        (1257, .init(rawValue: 0x80000507)), (1258, .init(rawValue: 0x80000508)),
        (932, .shiftJIS), (936, .init(rawValue: 0x80000421)), (949, .init(rawValue: 0x80000422)),
        (950, .init(rawValue: 0x80000423)), (10000, .macOSRoman), (65001, .utf8),
    ])
    func looksUpWindowsCodepages(_ codepage: Int, expected: String.Encoding) {
        #expect(TextEncoding.encoding(windowsCodepage: codepage) == expected)
    }

    @Test(arguments: [
        ("windows-1251", 1251, "Привет", Data([0xcf, 0xf0, 0xe8, 0xe2, 0xe5, 0xf2])),
        ("shift_jis", 932, "日本", Data([0x93, 0xfa, 0x96, 0x7b])),
    ])
    func roundTripsNonASCIIText(_ name: String, codepage: Int, text: String, bytes: Data) throws {
        let fromName = try #require(TextEncoding.encoding(ianaName: name))
        let fromPage = try #require(TextEncoding.encoding(windowsCodepage: codepage))
        for encoding in [fromName, fromPage] {
            #expect(String(data: bytes, encoding: encoding) == text)
            #expect(text.data(using: encoding) == bytes)
        }
    }

    @Test func rejectsUnknownEncodings() {
        #expect(TextEncoding.encoding(ianaName: "x-invalid-encoding") == nil)
        #expect(TextEncoding.encoding(windowsCodepage: 0) == nil)
        #expect(TextEncoding.encoding(windowsCodepage: Int.max) == nil)
    }
}
