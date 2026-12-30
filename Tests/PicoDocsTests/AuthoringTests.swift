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
extension AuthoringTests {
  @Test func word() throws {
    let doc = A.Document(
      [
        .heading("Plan"), .paragraph("Buy **one**"), .image("a"), .list(["1", "2"]), .pageBreak,
        .table([["A", "B"], ["1", "2"]]), .sectionBreak, .paragraph("Fin"),
      ], header: "Report", footer: "Page", pageNumbers: true)
    let input = try A.docx(doc, assets: ["a": .init(Self.png)])
    let changed = try A.editWord(.replace(find: "one", with: "二"), in: input)
    let result = try A.editWord(.append("🚀"), in: changed)
    #expect(try WordEditor().editableText(result).contains("🚀"))
    #expect(try Self.part(result, "word/document.xml").contains("<w:drawing>"))
    #expect(try Self.part(result, "word/footer.xml").contains("PAGE"))
    #expect(try Self.part(input, "word/styles.xml") == Self.part(result, "word/styles.xml"))
  }
  @Test func spreadsheet() async throws {
    let sheet = A.Sheet(
      "Costs",
      rows: [
        [.text("Item"), .text("Cost")], [.text("B"), .number(2, format: .currency)],
        [.text("A"), .formula("B2*3", cached: 6)],
      ], widths: [22, 22], frozenHeader: true, table: true, chart: .init("Spend"))
    let bytes = try A.xlsx(
      .init([
        sheet,
        .init(
          "Other",
          rows: [
            [.text("=DANGER()"), .number(0.5, format: .percent), .number(45000, format: .date)]
          ]),
      ]))
    let sheetXML = try Self.part(bytes, "xl/worksheets/sheet1.xml")
    #expect(sheetXML.contains("<f>B2*3</f>"))
    #expect(sheetXML.contains("frozen"))
    #expect(try Self.part(bytes, "xl/charts/chart1.xml").contains("$B$2:$B$3"))
    let read = try await SpreadsheetConverter().convert(
      bytes, info: StreamInfo(detectedFormat: .xlsx))
    #expect(read.sections.count == 2)
    #expect(throws: A.Failure.self) { try sheet.applying(.removeColumn(1)) }
    let grid = try A.Sheet("Data", rows: [[.text("one")]]).applying(.insertRow(2, [.number(1)]))
      .applying(.insertColumn(2, [.text("B"), .empty])).applying(.removeRow(1)).applying(
        .removeColumn(1))
    #expect(grid.rows.count == 1 && grid.rows.first?.count == 1)
    let deck = try A.pptx(
      .init([.init("Costs", plot: .init("Spend", labels: ["A", "B"], values: [1, 2]))]))
    #expect(try Self.part(deck, "ppt/charts/chart1.xml").contains("externalData"))
    for (file, path) in [(deck, "ppt/charts/chart1.xml"), (bytes, "xl/charts/chart1.xml")] {
      let xml = try Self.part(file, path)
      #expect(xml.components(separatedBy: #"<c:tickLblPos val="nextTo"/>"#).count == 3)
    }
  }
  @Test(arguments: [
    "WEBSERVICE(\"https://invalid\")", "A1+", "A0", "A1!B2", "cmd|'x'!A1",
    String(repeating: "(", count: 512) + "A1",
  ])
  func unsafeFormula(_ formula: String) throws {
    #expect(throws: A.Failure.self) {
      try A.xlsx(.init([.init("Grid", rows: [[.formula(formula, cached: 0)]])]))
    }
  }
}
#if canImport(PDFKit)
  import PDFKit
  extension AuthoringTests {
    @Test func searchablePDF() throws {
      let doc = A.Document(
        [
          .heading("Summary"), .paragraph(String(repeating: "Café art. ", count: 4000)), .pageBreak,
          .table([["First", "Second"], ["1", "2"]]), .image("a"), .paragraph("Conclusion"),
        ], header: "Report", pageNumbers: true)
      let pdf = try #require(
        PDFDocument(data: try A.pdf(document: doc, assets: ["a": .init(Self.png)])))
      #expect(pdf.pageCount > 5)
      #expect(pdf.string?.contains("Conclusion") == true)
      let deck = try #require(
        PDFDocument(data: try A.pdf(presentation: .init([.init("First"), .init("Last")]))))
      #expect(deck.pageCount == 2)
      #expect(deck.page(at: 1)?.string?.contains("Last") == true)
    }
  }
#endif
extension AuthoringTests {
  @Test func interchange() throws {
    let original = try A.keyx(
      .init([.init("Welcome", image: .init("a", fit: .cover), notes: "Test")]),
      assets: ["a": .init(Self.png)])
    let edited = try A.editKeyx(.replace(slide: 1, find: "Welcome", with: "こんにちは 🌍"), in: original)
    let more = try A.editKeyx(.append(.init("Next")), in: edited)
    let final = try A.editKeyx(.remove(slide: 2), in: more)
    let main = try Self.part(final, "main.json")
    #expect(main.contains("こんにちは 🌍"))
    #expect(!main.contains("Next"))
    #expect(try Self.part(original, "Data/image1.png") == Self.part(final, "Data/image1.png"))
    #expect(throws: A.Failure.self) {
      try A.editKeyx(.replace(slide: 1, find: "No", with: "A"), in: final)
    }
  }
}
extension AuthoringTests {
  @Test func unicodeStorage() throws {
    let editor = KeynoteTextEditor(experimentalUnicode: true)
    let data = try Fixture.data("sample", "key")
    let label = try #require(try editor.textObjects(in: data).first { $0.text == "The problem" })
    let value = String(repeating: "旅 🏡", count: 35)
    let result = try editor.replacingText(in: label, with: value, in: data)
    #expect(try editor.textObjects(in: result).contains { $0.text == value })
    typealias Builder = PagesConverterTests
    let root = Builder.lengthField(4, Builder.varintField(1, 42))
    let body = Builder.lengthField(3, Array("Résumé".utf8))
    let stream = Builder.makeIWAStream(objects: [(1, 10000, root, [42]), (42, 2001, body, [])])
    let pages = Builder.makeZip([(name: "Index/Document.iwa", data: Builder.snappyFrame(stream))])
    let changed = try PagesEditor().replacingSimpleBody(expected: "Résumé", with: value, in: pages)
    #expect(try PagesEditor().editableText(changed) == value)
  }
}
extension AuthoringTests {
  @Test func requests() throws {
    let bytes = Data(
      #"{"format":"pptx","presentation":{"slides":[{"title":"안녕"}]}}"#.utf8)
    let result = try A.create(json: bytes)
    #expect(try PowerPointTextEditor().textRuns(in: result).first?.text == "안녕")
    #expect(throws: A.Failure.self) { try A.create(json: Data("{}".utf8)) }
    #expect(try PagesEditor().editableText(A.create(.init(.pages, .markdown("Test")))) == "Test")
    #expect(A.capabilities.contains { $0.format == .keyx && $0.create.contains("presentation") })
  }
  @Test func maliciousPackages() throws {
    let original = try A.pptx(.init([.init("Hi")]))
    var parts = try AuthoringParts(original)
    parts.files["../evil"] = Data()
    let bad = try parts.data()
    #expect(throws: (any Error).self) { try AuthoringParts(bad) }
    let entity = Data(#"<!DOCTYPE a [<!ENTITY x SYSTEM "file:///fake">]><a>&x;</a>"#.utf8)
    #expect(throws: (any Error).self) { try PartXML(entity) }
    #expect(throws: (any Error).self) { try AuthoringParts(original.dropLast(10)) }
  }
}
extension AuthoringTests {
  @Test func markdownAssets() throws {
    let markdown = "# Coffee\n\n![Cup](photo)"
    let assets: A.Assets = ["photo": .init(Self.png)]
    let slide = try A.create(.init(.pptx, .markdown(markdown)), assets: assets)
    #expect(try Self.part(slide, "ppt/slides/slide1.xml").contains("<p:pic>"))
    let doc = try A.create(.init(.docx, .markdown(markdown)), assets: assets)
    #expect(try Self.part(doc, "word/document.xml").contains("<w:drawing>"))
    #expect(throws: A.Failure.self) {
      try A.create(.init(.docx, .markdown("![Missing](https://example.org/photo)")))
    }
  }
}
extension AuthoringTests {
  @Test func existingGrid() throws {
    let original = try A.xlsx(
      .init([
        .init(
          "Grid", rows: [[.text("A"), .text("B")], [.number(1), .number(2, format: .currency)]]),
        .init("Other", rows: [[.text("Other")]]),
      ]))
    var data = original
    func change(_ operation: A.GridEdit) throws {
      data = try A.apply(.grid(sheet: "Grid", change: operation), to: data)
    }
    try change(.insertRow(2, [.text("C"), .text("D")]))
    try change(.insertColumn(1, [.text("新"), .boolean(true), .number(3)]))
    let cell = XLSXCellEditor.Address(sheetName: "Grid", cell: "C3")
    #expect(try XLSXCellEditor().value(at: cell, in: data) == .number(2))
    #expect(try Self.part(data, "xl/worksheets/sheet1.xml").contains("C3\" s=\"1\""))
    try change(.removeRow(2))
    try change(.removeColumn(1))
    for i in 1...2 {
      let path = "xl/worksheets/sheet\(i).xml"
      #expect(try Self.part(data, path) == Self.part(original, path))
    }
    #expect(throws: (any Error).self) { try change(.removeColumn(Int.min)) }
    let workbook = try A.xlsx(
      .init([.init("Grid", rows: [[.number(1), .formula("A1", cached: 1)]])]))
    #expect(throws: A.Failure.self) {
      try A.apply(.grid(sheet: "Grid", change: .removeColumn(1)), to: workbook)
    }
  }
}
