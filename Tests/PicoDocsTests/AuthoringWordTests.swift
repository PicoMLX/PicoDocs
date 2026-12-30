import Foundation
import Testing

@testable import PicoDocs

struct AuthoringWordTests {
  typealias A = Authoring
  @Test func targetedEdits() throws {
    let source = try A.docx(
      .init(
        [.heading("Status"), .paragraph("Our **test** works"), .paragraph("Our **test** works")],
        header: "Internal", pageNumbers: true))
    let edit = A.WordEdit.paragraph(
      number: 3, expected: "Our test works", text: "Our résumé & 🦊 works")
    let changed = try A.editWord(
      JSONDecoder().decode(A.WordEdit.self, from: JSONEncoder().encode(edit)), in: source)
    let targets = try A.wordTargets(in: changed)
    #expect(targets.map(\.text) == ["Status", "Our test works", "Our résumé & 🦊 works"])
    #expect(targets.first?.style == "Heading1")
    #expect(throws: (any Error).self) { try A.editWord(edit, in: changed) }
    let parts = try AuthoringParts(changed)
    let xml = try parts.xml("word/document.xml")
    let run = try #require(xml.all("w:r").first { xml.string($0.range).contains("résumé") })
    #expect(xml.all("w:b", in: run).count == 1)
    for (path, data) in try AuthoringParts(source).files where path != "word/document.xml" {
      #expect(parts.files[path] == data)
    }
    #expect(throws: A.Failure.self) {
      try A.editWord(.removeParagraph(number: 1, expected: "Status"), in: changed)
    }
    let added = try A.editWord(
      .insertAfter(paragraph: 1, expected: "Status", text: "新規\t1\r\n2"), in: changed)
    let inserted = try A.wordTargets(in: added)
    #expect(inserted[1].style == "Heading1")
    #expect(inserted[1].text == "新規\t1\n2")
    let removed = try A.editWord(.removeParagraph(number: 2, expected: inserted[1].text), in: added)
    #expect(try A.wordTargets(in: removed).map(\.text) == targets.map(\.text))
  }
  @Test func boundaries() throws {
    let source = try A.docx(
      .init([.paragraph("Start"), .sectionBreak, .pageBreak, .paragraph("End")]))
    #expect(try A.wordTargets(in: source).map(\.location) == [.paragraph(1), .paragraph(4)])
    #expect(throws: (any Error).self) {
      try A.editWord(.removeParagraph(number: 2, expected: ""), in: source)
    }
    let single = try A.docx(.init([.paragraph("Only")]))
    #expect(throws: (any Error).self) {
      try A.editWord(.removeParagraph(number: 1, expected: "Only"), in: single)
    }
    var data = single
    var old = "Only"
    for text in ["Only 🦊", "🌳Only 🦊", "", "e\u{301}", "é", "a\tb\nc", "a\tnew\nc", "a c"] {
      data = try A.editWord(.paragraph(number: 1, expected: old, text: text), in: data)
      let value = try #require(A.wordTargets(in: data).first?.text)
      #expect(value.utf8.elementsEqual(text.utf8))
      old = text
    }
  }
  @Test func complexCells() throws {
    let data = try A.docx(.init([.table([["A", "B"], ["1", "2"]])]))
    var parts = try AuthoringParts(data)
    let path = "word/document.xml"
    let xml = try parts.xml(path)
    let c = try #require(xml.all("w:tcPr").first)
    let offset = c.body.lowerBound
    try parts.patch(path, [.init(range: offset..<offset, replacement: "<w:vMerge/>")])
    #expect(try A.wordTargets(in: parts.data()).isEmpty)
  }
  @Test func report() throws {
    let source = try A.docx(
      .init(
        [
          .heading("Office coffee machine"),
          .paragraph("Approve the **Compact** model for the shared kitchen."),
          .heading("Three-year ownership cost", level: 2),
          .table([
            ["Model", "Purchase", "Annual service", "Three years"],
            ["Compact", "$640", "$90", "$910"], ["Pro", "$920", "$140", "Pending"],
          ]),
          .heading("Next steps", level: 2),
          .paragraph("Confirm the service agreement and arrange delivery."),
          .paragraph("Draft for internal review."),
        ], header: "FACILITIES    /    PURCHASE RECOMMENDATION",
        footer: "Planning estimates in USD", pageNumbers: true))
    let revised = try A.editWord(
      .cell(table: 1, row: 3, column: 4, expected: "Pending", text: "$1,340"), in: source)
    let trimmed = try A.editWord(
      .removeParagraph(number: 6, expected: "Draft for internal review."), in: revised)
    let final = try A.editWord(
      .insertAfter(
        paragraph: 2, expected: "Approve the Compact model for the shared kitchen.",
        text:
          "At $910 over three years, Compact saves $430 against Pro. Both meet our capacity requirement. Consumables are excluded from both estimates."
      ), in: trimmed)
    let items = try A.wordTargets(in: final)
    #expect(
      items.first(where: { $0.location == .cell(table: 1, row: 3, column: 4) })?.text == "$1,340")
    #expect(!items.contains(where: { $0.text.contains("Draft") }))
    #if os(macOS)
      if let dir = ProcessInfo.processInfo.environment["PICODOCS_OFFICE_EXAMPLES"] {
        try final.write(to: URL(fileURLWithPath: dir).appendingPathComponent("Edited.docx"))
      }
    #endif
  }
}
