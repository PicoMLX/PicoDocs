import Foundation
import Testing

@testable import PicoDocs

struct OfficeTemplateTests {
  typealias A = Authoring

  @Test(arguments: [A.Format.docx, .pptx, .xlsx])
  func brandedCopy(format: A.Format) throws {
    let capability = try #require(A.capabilities.first { $0.format == format })
    #expect(!capability.create.contains("officeTemplate"))
    let original: Data
    let preserved: String
    switch format {
    case .docx:
      original = try A.docx(.init(markdown: "# Client\n\nClient"))
      preserved = "word/styles.xml"
    case .pptx:
      original = try A.pptx(.init([.init("Client"), .init("Client")]))
      preserved = "ppt/slideMasters/slideMaster1.xml"
    default:
      original = try A.xlsx(.init([.init("Sales", rows: [[.text("Client"), .text("Client")]])]))
      preserved = "xl/styles.xml"
    }
    let targets = try A.inspectOffice(original, format: format).targets
    #expect(targets.count == 2)
    let template = A.OfficeTemplate(format, fields: targets.map { .init("client", $0) })
    let saved = try JSONEncoder().encode(template)
    let restored = try JSONDecoder().decode(A.OfficeTemplate.self, from: saved)
    let result = try restored.render(from: original, values: ["client": .text("東京 & Zürich")])
    #expect(try AuthoringTests.part(original, preserved) == AuthoringTests.part(result, preserved))
    let page = try A.inspectOffice(result, format: format)
    for target in page.targets {
      #expect(
        String(decoding: try JSONEncoder().encode(target), as: UTF8.self).contains("東京 & Zürich"))
    }
    #expect(throws: (any Error).self) {
      try restored.render(from: result, values: ["client": .text("Other")])
    }
    #expect(throws: A.Failure.self) { try restored.render(from: original, values: [:]) }
    var duplicate = template
    duplicate.fields += template.fields
    #expect(throws: A.Failure.self) {
      try duplicate.render(from: original, values: ["client": .text("A")])
    }
  }

  @Test func simultaneousInputs() throws {
    let book = try A.xlsx(.init([.init("Data", rows: [[.number(1), .calculated("100/A1")]])]))
    let cells = try A.inspectOffice(book, format: .xlsx).targets
    let template = A.OfficeTemplate(
      .xlsx, fields: [.init("base", cells[0]), .init("total", cells[1])])
    let result = try template.render(
      from: book, values: ["base": .number(0), "total": .formula("100+A1")])
    #expect(try A.formulaTargets(in: result).last?.cached == 100)
  }
}
