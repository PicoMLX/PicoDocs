#if os(macOS) && canImport(Vision)
import Foundation
import Testing
@testable import PicoDocs

@Suite("Vision OCR corpus")
struct OCRCorpusTests {
    private static let supportsArabic = (try? VisionOCRService.supportedRecognitionLanguages().contains("ar-SA")) == true

    @Test("Upright Tesseract images match the reference text", arguments: ["phototest", "eurotext"])
    func upright(_ name: String) async throws {
        let errorRate = try await Self.errorRate(image: "\(name).tif", reference: "\(name).txt")
        // Measured on macOS 27.2.1: phototest 0%, eurotext 0.49%.
        #expect(errorRate <= 0.05, "Character error rate: \(errorRate)")
    }

    @Test("Rotated Tesseract images retain line order", arguments: ["180", "L", "R"])
    func rotated(_ direction: String) async throws {
        let errorRate = try await Self.errorRate(image: "phototest-rotated-\(direction).png", reference: "phototest.txt")
        #expect(errorRate <= 0.05, "Character error rate: \(errorRate)")
    }

    @Test("Opt-in Arabic Vision recognition reads the pinned Arabic fixture",
          .enabled(if: supportsArabic, "This Vision revision does not list ar-SA."))
    func arabicWithExplicitLanguage() async throws {
        let vision = VisionOCRService(recognitionLanguages: ["ar-SA"])
        let registry = DocumentConverterRegistry.default
            .registering(ImageOCRConverter(ocr: vision), priority: -1)
        let text = try await Self.recognize("arabic.tif", registry: registry)
        #expect(Self.removingDiacritics(text).contains("العربي"))
    }

    @Test("Default Vision recognizes Hebrew",
          .disabled("Default multilingual and Hebrew recognition are tracked in PicoDocs #119."))
    func hebrew() async throws {
        let text = try await Self.recognize("hebrew.png")
        #expect(Self.removingDiacritics(text).contains("שמואל היה"))
    }

    private static func removingDiacritics(_ text: String) -> String {
        let letters = text.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            $0.properties.generalCategory != .nonspacingMark
        }
        return String(String.UnicodeScalarView(letters))
    }

    private static func recognize(_ image: String, registry: DocumentConverterRegistry = .default) async throws -> String {
        let data = try Fixture.corpusData("tesseract/\(image)")
        let result = try await PicoDocsEngine.convert(data: data, filename: image, registry: registry)
        return result.sections.map(\.markdown).joined(separator: "\n")
    }

    private static func errorRate(image: String, reference: String) async throws -> Double {
        let actual = normalized(try await recognize(image))
        let referenceData = try Fixture.corpusData("tesseract/\(reference)")
        let expected = normalized(String(decoding: referenceData, as: UTF8.self))
        try #require(!expected.isEmpty)

        // Two rows suffice for the Unicode character edit distance.
        var previous = Array(0...expected.count)
        var current = previous
        for (index, character) in actual.enumerated() {
            current[0] = index + 1
            for (offset, referenceCharacter) in expected.enumerated() {
                let substitution = previous[offset] + (character == referenceCharacter ? 0 : 1)
                current[offset + 1] = min(substitution, previous[offset + 1] + 1, current[offset] + 1)
            }
            swap(&previous, &current)
        }
        return Double(previous[expected.count]) / Double(expected.count)
    }

    private static func normalized(_ text: String) -> [Character] {
        Array(text.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }
}
#endif
