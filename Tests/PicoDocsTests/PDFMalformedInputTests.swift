#if os(macOS) && canImport(PDFKit)
import Foundation
import Testing
@testable import PicoDocs

@Suite("Malformed PDF import", .timeLimit(.minutes(1)))
struct PDFMalformedInputTests {
    @Test func rejectsPDFHeaderWithoutADocument() async {
        let data = Data("%PDF-1.7\nNo PDF objects.\n".utf8)

        await #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try await PicoDocsEngine.convert(data: data, filename: "header-only.pdf", enableOCR: false)
        }
    }

    @Test func handlesAFileTruncatedHalfwayThrough() async throws {
        let original = try Fixture.data("TSLA-Q3-2024-Update", "pdf")
        let truncated = Data(original.prefix(original.count / 2))

        // PDFKit can recover some truncated PDFs. Either readable text or a
        // specific import error is acceptable when the file ends mid-document.
        do {
            let result = try await PicoDocsEngine.convert(data: truncated, filename: "truncated.pdf", enableOCR: false)
            #expect(!result.markdown().isEmpty)
        } catch let error as PicoDocsError {
            #expect(error == .fileCorrupted || error == .emptyDocument)
        }
    }

    @Test func readsTextWhenOnlyTheEndMarkerIsMissing() async throws {
        let original = try Fixture.data("TSLA-Q3-2024-Update", "pdf")
        let endMarker = try #require(original.range(of: Data("%%EOF".utf8), options: .backwards))
        let truncated = Data(original[..<endMarker.lowerBound])

        let result = try await PicoDocsEngine.convert(data: truncated, filename: "missing-end-marker.pdf", enableOCR: false)
        #expect(result.sections.first?.markdown.contains("Q3 2024 Update") == true)
    }
}
#endif
