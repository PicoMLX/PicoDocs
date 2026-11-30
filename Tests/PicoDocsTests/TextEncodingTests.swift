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

    private static let legacySamples = [
        ("windows-1251", 1251, "Привет", Data([0xcf, 0xf0, 0xe8, 0xe2, 0xe5, 0xf2])),
        ("shift_jis", 932, "日本", Data([0x93, 0xfa, 0x96, 0x7b])),
    ]

    @Test(arguments: legacySamples)
    func decodesNonASCIIText(_ name: String, codepage: Int, text: String, bytes: Data) throws {
        let fromName = try #require(TextEncoding.encoding(ianaName: name))
        let fromPage = try #require(TextEncoding.encoding(windowsCodepage: codepage))
        for encoding in [fromName, fromPage] {
            #expect(TextEncoding.decode(bytes, encoding: encoding) == text)
        }
    }

    @Test(arguments: legacySamples)
    func declaredLegacyCharsetsReachDocumentConverters(_ name: String, codepage: Int, text: String, bytes: Data) async throws {
        let body = Data("<body><p>".utf8) + bytes + Data("</p></body></html>".utf8)
        let declaredHTML = Data("<html><head><meta charset=\"\(name)\"></head>".utf8) + body
        let sniffed = try await PicoDocsEngine.convert(data: declaredHTML, filename: "encoded.html")
        #expect(sniffed.markdown() == text)

        let mimeHTML = try await PicoDocsEngine.convert(
            data: Data("<html>".utf8) + body,
            mimeType: "text/html; charset=\(name)"
        )
        #expect(mimeHTML.markdown() == text)

        let plainText = try await PicoDocsEngine.convert(data: bytes, mimeType: "text/plain; charset=\(name)")
        #expect(plainText.markdown() == text)

        let csv = try await PicoDocsEngine.convert(
            data: Data("Name\n".utf8) + bytes,
            filename: "encoded.csv",
            mimeType: "text/csv; charset=\(name)"
        )
        #expect(try DocumentRenderer.render(csv, to: .csv) == "Name\n\(text)")

        let escaped = bytes.map { String(format: "\\'%02x", Int($0)) }.joined()
        let rtf = Data("{\\rtf1\\ansi\\ansicpg\(codepage) \(escaped)}".utf8)
        let richText = try await PicoDocsEngine.convert(data: rtf, filename: "encoded.rtf")
        #expect(richText.markdown() == text)

        let localHTML = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".html")
        try declaredHTML.write(to: localHTML)
        defer { try? FileManager.default.removeItem(at: localHTML) }
        let readability = await Readability(url: localHTML)
        #expect(try await readability.parse().textContent == text)
    }

    @Test func decodesLargeLegacyInputAndRejectsPartialMultibyteCharacters() {
        let input = Data(repeating: 0xe9, count: 20_000)
        #expect(TextEncoding.decode(input, encoding: .isoLatin1) == String(repeating: "é", count: input.count))
        #expect(TextEncoding.decode([0x82], encoding: .shiftJIS) == nil)
    }

    @Test func rejectsUnknownEncodings() {
        #expect(TextEncoding.encoding(ianaName: "x-invalid-encoding") == nil)
        #expect(TextEncoding.encoding(windowsCodepage: 0) == nil)
        #expect(TextEncoding.encoding(windowsCodepage: Int.max) == nil)
    }
}
