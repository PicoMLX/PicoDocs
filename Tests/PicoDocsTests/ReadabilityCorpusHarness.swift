import Foundation
import SwiftSoup
import Testing
@testable import PicoDocs

// Use mozilla/readability at ab4027a8b37669745016869a37a504727992b2ba.
// PICODOCS_READABILITY_PAGES=/path/to/readability/test/test-pages \
//   swift test --filter ReadabilityCorpusHarness
struct ReadabilityCorpusHarness {
    private static var corpusPath: String? {
        guard let path = ProcessInfo.processInfo.environment["PICODOCS_READABILITY_PAGES"],
              !path.isEmpty else { return nil }
        return path
    }

    @Test("Score HTML import against Mozilla Readability's corpus",
          .enabled(if: Self.corpusPath != nil, "Set PICODOCS_READABILITY_PAGES to run the optional corpus."))
    func scoresArticleText() async throws {
        let path = try #require(Self.corpusPath)
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let directories = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )
        let pages = try directories.filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
        guard !pages.isEmpty else { throw CorpusError.noPages(path) }

        var results: [Score] = []
        for page in pages {
            do {
                results.append(try await Self.score(page))
            } catch {
                throw CorpusError.page(page.lastPathComponent, error)
            }
        }

        print("| Page | Recall | Precision |")
        print("| --- | ---: | ---: |")
        for score in results.sorted(by: { ($0.recall, $0.page) < ($1.recall, $1.page) }) {
            print("| \(score.page) | \(Self.format(score.recall)) | \(Self.format(score.precision)) |")
        }
        let medianRecall = Self.format(Self.median(results.map(\.recall)))
        let medianPrecision = Self.format(Self.median(results.map(\.precision)))
        let belowThreshold = results.filter { $0.recall < 0.8 }.count
        print("\(results.count) pages · median recall \(medianRecall) · median precision \(medianPrecision) · \(belowThreshold) pages below 0.8 recall")
    }

    private static func score(_ page: URL) async throws -> Score {
        let source = try Data(contentsOf: page.appendingPathComponent("source.html"))
        let markdown = try await PicoDocsEngine.export(data: source, filename: "source.html", to: .markdown)
        let expectedHTML = try String(contentsOf: page.appendingPathComponent("expected.html"), encoding: .utf8)
        // The reference is DOM text. Media retention needs fixture assertions
        // because image alt text and URLs are attributes.
        let expectedText = try SwiftSoup.parse(expectedHTML).text()
        let expected = Words(expectedText)
        let actual = Words(MarkdownInlineParser.unescape(markdown))
        // Count each occurrence only once. Extra copies increase the output
        // denominator without helping recall.
        let matches = expected.counts.reduce(0) { sum, word in
            sum + min(word.value, actual.counts[word.key, default: 0])
        }
        return Score(
            page: page.lastPathComponent,
            recall: expected.total == 0 ? 1 : Double(matches) / Double(expected.total),
            precision: actual.total == 0 ? (expected.total == 0 ? 1 : 0) : Double(matches) / Double(actual.total)
        )
    }

    private struct Words {
        let counts: [Substring: Int]
        let total: Int

        init(_ text: String) {
            let words = text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }
            counts = words.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            total = words.count
        }
    }

    private struct Score {
        let page: String
        let recall: Double
        let precision: Double
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private enum CorpusError: Error, CustomStringConvertible {
        case noPages(String)
        case page(String, any Error)

        var description: String {
            switch self {
            case .noPages(let path):
                return "No page directories in \(path)"
            case .page(let page, let error):
                return "Could not score \(page) — \(error)"
            }
        }
    }
}
