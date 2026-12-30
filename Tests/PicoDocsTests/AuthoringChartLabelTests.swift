#if canImport(PDFKit)
  import Foundation
  import PDFKit
  import Testing
  @testable import PicoDocs

  struct AuthoringChartLabelTests {
    @Test func smallNonzeroLabelsRemainSearchable() throws {
      let plot = Authoring.Plot(
        "Concentration", labels: ["First", "Second", "None"], values: [1e-8, 2e-8, 0])
      let data = try Authoring.pdf(presentation: .init([.init("Trace amounts", plot: plot)]))
      let text = try #require(PDFDocument(data: data)?.string)
      for value in plot.values.prefix(2) {
        #expect(text.contains(String(value)))
      }
    }
  }
#endif
