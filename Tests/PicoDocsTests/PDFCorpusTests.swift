#if os(macOS) && canImport(PDFKit)
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import PicoDocs

@Suite("PDF text extraction corpus", .timeLimit(.minutes(1)))
struct PDFCorpusTests {
    @Test func preservesLigatureText() async throws {
        // Poppler pdftotext keeps ligatures as presentation-form characters.
        // Compatibility normalization also accepts their equivalent letters.
        let reference = "abcdefﬀﬁﬂﬃﬄﬅﬆghijklmno"
        let result = try await Self.extract("copy_paste_ligatures.pdf")
        #expect(result.markdown().precomposedStringWithCompatibilityMapping.contains(
            reference.precomposedStringWithCompatibilityMapping
        ))
    }

    @Test func extractsTextInAnIdentityUnicodeMap() async throws {
        // Reference from Poppler pdftotext.
        let result = try await Self.extract("IdentityToUnicodeMap_charCodeOf.pdf")
        #expect(result.markdown().contains("ABCdef"))
    }

    @Test func extractsVerticalJapaneseText() async throws {
        // Poppler pdftotext recovers both phrases. Their placement may differ.
        let result = try await Self.extract("vertical.pdf")
        #expect(result.markdown().contains("あいうえお"))
        #expect(result.markdown().contains("日本語"))
    }

    @Test func extractsTextOnEveryRotatedPage() async throws {
        // Poppler pdftotext recovers the phrase on each of the five pages.
        let result = try await Self.extract("hello_world_rotated.pdf")
        #expect(result.sections.map(\.pageRange) == [1...1, 2...2, 3...3, 4...4, 5...5])
        #expect(result.sections.allSatisfy { $0.markdown.contains("Hello world") })
    }

    @Test func extractsArabicInLogicalReadingOrder() async throws {
        // Poppler pdftotext recovers this phrase in authoring order, with
        // surrounding bidi controls. Generate the PDF to avoid bundling fonts.
        let text = "هذا نص عربي"
        let data = try Self.rightToLeftPDF(text)
        let result = try await PicoDocsEngine.convert(data: data, filename: "arabic.pdf", enableOCR: false)
        #expect(result.markdown().precomposedStringWithCompatibilityMapping.contains(text))
    }

    @Test(.disabled(
        "PDFKit extracts shapes in place of Type 3 text. https://github.com/PicoMLX/PicoDocs/issues/110"
    ))
    func extractsType3WordsWithSpacing() async throws {
        // Poppler pdftotext -raw recovers the same word sequence repeatedly.
        let result = try await Self.extract("Type3WordSpacing.pdf")
        let text = result.markdown().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(text.contains("ab ba abba"))
    }

    private static func extract(_ filename: String) async throws -> ConverterResult {
        let data = try Fixture.corpusData("pdfjs/\(filename)")
        return try await PicoDocsEngine.convert(data: data, filename: filename, enableOCR: false)
    }

    private static func rightToLeftPDF(_ text: String) throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(x: 0, y: 0, width: 360, height: 120)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        let font = CTFontCreateWithName("GeezaPro" as CFString, 28, nil)
        let attributes: [CFString: Any] = [kCTFontAttributeName: font]
        let attributed = try #require(CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary))
        let line = CTLineCreateWithAttributedString(attributed)

        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 40, y: 60)
        CTLineDraw(line, context)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}
#endif
