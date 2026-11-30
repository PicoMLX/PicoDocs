#if os(macOS) && arch(arm64)
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import PicoDocsMLXOCR

struct MLXOCRServiceTests {
    private static let weights = ProcessInfo.processInfo.environment["PICODOCS_MLX_OCR_WEIGHTS"]

    @Test func imagePromptHasNoTextInstruction() throws {
        let message = try #require(MLXOCRService.prompt.first)
        #expect(message["role"] as? String == "user")
        #expect(message["content"] as? [[String: String]] == [["type": "image"]])
    }

    @Test func outputKeepsVisibleTextAndRemovesMarkup() throws {
        #expect(try MLXOCRService.plainText("# Invoice\n\n**Paid**") == "Invoice\n\nPaid")
        let table = "<table><tr><td>Quantity</td><td>2</td></tr></table><script>discard</script>"
        #expect(try MLXOCRService.plainText(table) == "Quantity 2")
    }

    @Test func missingLocalModelFailsBeforeInference() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let service = MLXOCRService(modelDirectory: root)
        let image = try Self.fixtureImage()
        await #expect(throws: MLXOCRService.Failure.invalidModelDirectory) {
            _ = try await service.recognizeText(in: image, languages: nil)
        }
    }

    @Test(.enabled(if: weights != nil))
    func recognizesPinnedEnglishFixtureWithLocalWeights() async throws {
        let weights = try #require(Self.weights)
        let service = MLXOCRService(modelDirectory: URL(fileURLWithPath: weights, isDirectory: true))
        let result = try await service.recognizeText(in: Self.fixtureImage(), languages: nil)
        let reference = try String(contentsOf: Self.corpus.appending(component: "phototest.txt"), encoding: .utf8)
        #expect(Self.normalized(result) == Self.normalized(reference))
    }

    private static var corpus: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appending(path: "Tests/PicoDocsTests/Resources/Corpus/tesseract")
    }

    private static func fixtureImage() throws -> CGImage {
        let url = corpus.appending(component: "phototest.tif")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
#endif
