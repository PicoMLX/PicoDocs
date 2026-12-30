import Foundation
import Testing
import ZIPFoundation

@testable import PicoDocs

struct AuthoringTests {
  typealias A = Authoring
  static let png = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  )!
  static func part(_ data: Data, _ path: String) throws -> String {
    let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
    let entry = try #require(archive[path])
    let bytes = try #require(try ZIPEntryReader.read(archive, entry: entry, maxBytes: 32_000_000))
    return String(decoding: bytes, as: UTF8.self)
  }
  @Test func editableSlides() async throws {
    let json =
      #"{"slides":[{"title":"Café 東京","layout":"comparison","rows":[["Cost","A","B"],["Year","1","2"]],"image":{"asset":"ai","fit":"cover"},"notes":"Check prices"}]}"#
    let deck = try JSONDecoder().decode(A.Presentation.self, from: Data(json.utf8))
    let data = try A.pptx(deck, assets: ["ai": .init(Self.png)])
    let slide = try Self.part(data, "ppt/slides/slide1.xml")
    #expect(slide.contains("<a:tbl>"))
    #expect(slide.contains("<p:pic>"))
    #expect(try Self.part(data, "ppt/presentation.xml").contains("12192000"))
    let read = try await PowerPointConverter().convert(
      data, info: StreamInfo(detectedFormat: .pptx))
    #expect(read.sections.contains { $0.markdown.contains("Café") })
    #expect(read.sections.contains { $0.metadata["notes"]?.contains("prices") == true })
    #expect(read.sections.contains { $0.kind == .image })
  }
  @Test func layoutLimits() throws {
    for slide: A.Slide in [
      .init("a", image: .init("https://invalid")), .init("a", background: "bad"),
      .init("a", rows: [["1"], []]), .init(String(repeating: "x", count: 2000)),
      .init("a", shapes: [.init(.init(0, 0, .infinity, 2))]),
    ] {
      #expect(throws: A.Failure.self) { try A.pptx(.init([slide])) }
    }
  }
  @Test func isolated() async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
      for i in 1...10 {
        group.addTask {
          let data = try A.pptx(.init(markdown: "# User \(i)\n\n## Next"))
          let runs = try PowerPointTextEditor().textRuns(in: data)
          #expect(runs.map(\.text) == ["User \(i)", "Next"])
        }
      }
      try await group.waitForAll()
    }
  }
}
