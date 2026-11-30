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

    @Test func recognizedHTMLTableBecomesMarkdown() async throws {
        let source = """
            # Statement

            <table><tr><th>Item</th><th>Count</th></tr><tr><td>Spoons<think>internal output</think></td><td>2</td></tr></table>
            <script>hidden text</script>
            """
        let result = try await MLXOCRService.structuredMarkdown(source)
        #expect(result.contains("# Statement"))
        #expect(result.contains("| Item | Count |"))
        #expect(result.contains("| Spoons | 2 |"))
        #expect(!result.contains("hidden text"))
        #expect(!result.contains("internal output"))
    }

    @Test func preformattedModelTableKeepsBothRowsAndFollowingText() async throws {
        let source = """
        <table><tr><th>Kind</th><th>Value</th></tr>
        <tr><td>First</td><td><pre><code>a  | b
        c</code></pre></td></tr>
        <tr><td>Second</td><td><code>x  y</code></td></tr></table>

        Following text.
        """
        let markdown = try await MLXOCRService.structuredMarkdown(source)
        let table = #"""
        | Kind | Value |
        | --- | --- |
        | First | `a  \| b c` |
        | Second | `x  y` |
        """#
        #expect(markdown.contains(table))
        #expect(markdown.hasSuffix("Following text."))
    }

    @Test func literalMarkupSurvivesInlineAndFencedCode() throws {
        #expect(try MLXOCRService.plainText("ID `<account>` and <limit>") == "ID <account> and <limit>")
        for fence in ["```html", "~~~html"] {
            let closing = String(fence.prefix(3))
            let output = "\(fence)\n<script>literal</script>\n\(closing)\n\n<script>discard</script>"
            let text = try MLXOCRService.plainText(output)
            #expect(text.contains("<script>literal</script>"))
            #expect(!text.contains("discard"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingOneRequestDoesNotStopTheSharedModelLoad() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, finish) = AsyncStream<Void>.makeStream()
        defer {
            signal.finish()
            finish.finish()
        }
        let counter = LoadCounter()
        let cache = MLXOCRService.ModelCache {
            await counter.increment()
            signal.yield(())
            for await _ in release { return 42 }
            throw CancellationError()
        }

        let first = Task { try await cache.model() }
        var starts = started.makeAsyncIterator()
        await starts.next()
        let other = Task { try await cache.model() }
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        finish.yield(())
        #expect(try await other.value == 42)
        #expect(await counter.count == 1)
    }

    private actor LoadCounter {
        private(set) var count = 0
        func increment() { count += 1 }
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
