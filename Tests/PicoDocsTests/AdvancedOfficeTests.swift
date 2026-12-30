import Foundation
import Testing

@testable import PicoDocs

struct AdvancedOfficeTests {
  typealias A = Authoring

  @Test func stylesAndFurniture() throws {
    let source = try A.docx(
      .init(
        [.paragraph("**Decision**"), .paragraph("Details")], header: "Draft", footer: "Pico",
        pageNumbers: true))
    let style = A.WordEdit.style(paragraph: 1, expected: "Decision", style: "Heading2")
    #expect(
      try A.editContext(in: source, format: .docx).paragraphStyles?.contains("Heading2") == true)
    let plan = try A.EditPlan(
      format: .docx,
      steps: [
        .docx(style), .docx(.header(expected: "Draft", text: "Final & approved")),
        .docx(.footer(expected: "Pico", text: "東京")),
      ])
    let result = try A.execute(plan, on: source, format: .docx)
    #expect(try A.wordTargets(in: result).first?.style == "Heading2")
    let xml = try AuthoringTests.part(result, "word/document.xml")
    #expect(xml.contains("<w:b") && xml.contains("Decision"))
    let footer = try AuthoringTests.part(result, "word/footer.xml")
    #expect(footer.contains("東京") && footer.contains(" PAGE "))
    #expect(try AuthoringTests.part(result, "word/header.xml").contains("Final &amp; approved"))
    #expect(throws: A.Failure.self) {
      try A.editWord(.style(paragraph: 1, expected: "Decision", style: "PicoCode"), in: source)
    }
    #expect(throws: A.Failure.self) {
      try A.editWord(.header(expected: "Draft", text: "Wrong"), in: result)
    }
  }

  @Test func chartAndWorkbookAgree() throws {
    let source = try A.pptx(
      .init([.init("Review", plot: .init("Budget", labels: ["July", "August"], values: [12, 14]))]))
    let editor = PowerPointTextEditor()
    let edit = A.SlideEdit.chartValue(slide: 1, point: 2, expected: 14, value: 34)
    let updated = try editor.applying(edit, to: source)
    let parts = try AuthoringParts(updated)
    let book = try #require(parts.files["ppt/embeddings/data1.xlsx"])
    #expect(try A.formulaTargets(in: book).last?.cached == 34)
    #expect(try AuthoringTests.part(updated, "ppt/charts/chart1.xml").contains("<c:v>34.0</c:v>"))
    #expect(throws: A.Failure.self) { try editor.applying(edit, to: updated) }
    let duplicate = try editor.applying(.duplicate(slide: 1), to: source)
    #expect(throws: A.Failure.self) { try editor.applying(edit, to: duplicate) }
  }
}
