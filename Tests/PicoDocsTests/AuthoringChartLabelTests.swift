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

#if canImport(PDFKit)
  extension AuthoringChartLabelTests {
    @Test func signedSeries() throws {
      let series = Authoring.Plot(
        "Change in minutes", labels: ["Intake", "Review", "Archive", "Search"],
        values: [12, -6.5, 0, 8])
      let pdf = try Authoring.pdf(presentation: .init([.init("Processing time", plot: series)]))
      let page = try #require(PDFDocument(data: pdf)?.page(at: 0))
      let text = try #require(page.string)
      for label in ["12", "-6.5", "0", "8"] + series.labels {
        #expect(text.contains(label))
      }
      // Check the painted bars on opposite sides of the baseline in PDF coordinates.
      let ref = try #require(page.pageRef)
      let bitmap = try #require(
        CGContext(
          data: nil, width: 960, height: 540, bitsPerComponent: 8,
          bytesPerRow: 3840, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue))
      bitmap.drawPDFPage(ref)
      let bytes = try #require(bitmap.data?.assumingMemoryBound(to: UInt8.self))
      func red(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * 960 + x) * 4] }
      #expect(red(160, 290) < 60 && red(160, 365) > 230)
      #expect(red(373, 290) > 230 && (120...220).contains(red(373, 365)))
      #if os(macOS)
        if let folder = ProcessInfo.processInfo.environment["PICODOCS_SAMPLE_DIRECTORY"] {
          try pdf.write(to: URL(fileURLWithPath: folder).appendingPathComponent("Signed-chart.pdf"))
        }
      #endif
    }

    @Test func chartExtremes() throws {
      for values: [Double] in [
        [0, 0], [-1e-8, -2e-8], [-.greatestFiniteMagnitude, .greatestFiniteMagnitude],
        [-.leastNonzeroMagnitude, .leastNonzeroMagnitude],
      ] {
        let plot = Authoring.Plot("Range", labels: ["First", "Second"], values: values)
        let pdf = try Authoring.pdf(presentation: .init([.init("Extremes", plot: plot)]))
        let text = try #require(PDFDocument(data: pdf)?.string)
        for value in values {
          #expect(text.contains(value == 0 ? "0" : String(value)))
        }
      }
    }
  }
#endif
