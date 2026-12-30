import Foundation
import Testing

@testable import PicoDocs

#if canImport(PDFKit)
  import PDFKit
#endif

struct SlideFlowTests {
  typealias A = Authoring
  @Test func continuedBody() throws {
    let text = String(repeating: "Review the forecast for 東京 🏳️‍🌈 and confirm budget.\n", count: 64)
    let deck = A.Presentation(
      [.init("Forecast", body: text, notes: "Only once")], theme: .iris, continuations: true)
    let pages = try deck.paginated()
    #expect(pages.slides.count > 1)
    #expect(pages.slides.compactMap(\.body).joined().utf8.elementsEqual(text.utf8))
    #expect(pages.slides.compactMap(\.notes) == ["Only once"])
    #expect(try pages.paginated().slides.count == pages.slides.count)
    let pptx = try A.pptx(deck, master: .init())
    #expect(try A.editContext(in: pptx, format: .pptx).slides == pages.slides.count)
    #if canImport(PDFKit)
      #expect(try PDFDocument(data: A.pdf(presentation: deck))?.pageCount == pages.slides.count)
    #endif
  }
  @Test func table() throws {
    let rows = [["Market", "Revenue"]] + (1...17).map { ["City \( $0 )", String($0)] }
    let deck = A.Presentation([.init("Sales", rows: rows)], theme: .graphite, continuations: true)
    let pages = try deck.paginated().slides
    #expect(pages.map(\.rows?.count) == [7, 7, 6])
    #expect(pages.allSatisfy { $0.rows?.first == rows.first })
    #expect(pages.flatMap { Array(($0.rows ?? []).dropFirst()) } == Array(rows.dropFirst()))
    let bytes = try A.pptx(deck)
    #expect(try A.editContext(in: bytes, format: .pptx, slide: 3).tables == 1)
  }
  @Test func warnings() throws {
    let slide = A.Slide(
      "A", body: "B", shapes: [.init(.init(60, 160, 200, 120), text: "Overlap", size: 12)])
    let warnings = try A.layoutWarnings(.init([slide]))
    #expect(warnings.contains { $0.reason == .overlap && $0.slide == 1 })
    #expect(warnings.contains { $0.reason == .smallText })
  }
  @Test func measuredWidth() {
    #if canImport(CoreText)
      let f = A.Frame(0, 0, 100, 30)
      #expect(A.Canvas.fits("iiiiiiiiii", in: f, font: "Arial", size: 18, bold: false))
      #expect(!A.Canvas.fits("WWWWWWWWWW", in: f, font: "Arial", size: 18, bold: false))
    #endif
  }
}
