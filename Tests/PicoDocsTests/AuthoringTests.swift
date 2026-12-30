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

extension AuthoringTests {
  @Test func editDeck() throws {
    let editor = PowerPointTextEditor()
    var data = try A.pptx(.init([.init("One"), .init("Two", rows: [["Test"], ["Café"]])]))
    let theme = try Self.part(data, "ppt/theme/theme1.xml")
    func edit(_ operation: A.SlideEdit) throws {
      data = try editor.applying(operation, to: data, assets: ["x": .init(Self.png)])
    }
    try edit(.notes(slide: 1, text: "Hello"))
    try edit(.duplicate(slide: 1))
    try edit(.notes(slide: 2, text: "🌍"))
    try edit(.move(slide: 3, to: 1))
    try edit(.cell(slide: 1, table: 1, row: 2, column: 1, expected: "Café", value: "東京"))
    try edit(.picture(slide: 1, image: .init("x", frame: .init(0, 0, 50, 50))))
    try edit(.replacePicture(slide: 1, number: 1, asset: "x"))
    try edit(.remove(slide: 2))
    try edit(.append(.init("Next", image: .init("x"), notes: "Go")))
    #expect(try editor.textRuns(in: data).map(\.text) == ["Two", "One", "Next"])
    #expect(try Self.part(data, "ppt/theme/theme1.xml") == theme)
    #expect(try Self.part(data, "ppt/slides/slide2.xml").contains("東京"))
    #expect(throws: (any Error).self) { try edit(.move(slide: Int.min, to: 3)) }
    #expect(throws: (any Error).self) { try editor.applying(.remove(slide: 1), to: Data([0, 1])) }
  }
  @Test func acrossRuns() throws {
    let data = try PicoDocsEngine.write(markdown: "# Test\n\nOne **two** three", to: .pptx)
    let editor = PowerPointTextEditor()
    let runs = try editor.textRuns(in: data)
    let run = try #require(runs.last)
    let output = try editor.applying(
      .replace(
        slide: 1, shape: run.shapeID, paragraph: run.paragraphNumber, find: "ne two th",
        with: "cean 🌊 th"), to: data)
    #expect(try editor.textRuns(in: output).map(\.text).joined() == "TestOcean 🌊 three")
    #expect(try Self.part(output, "ppt/slides/slide1.xml").contains("b=\"1\""))
  }
}
