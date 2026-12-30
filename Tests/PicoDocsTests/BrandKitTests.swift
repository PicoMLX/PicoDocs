import Foundation
import Testing

@testable import PicoDocs

struct BrandKitTests {
  typealias A = Authoring
  @Test(arguments: A.OfficeTemplate.discoverableFormats)
  func reusable(_ format: A.Format) throws {
    let content: A.Content
    let style: String
    switch format {
    case .docx:
      content = .markdown("# {{client}}\n\n{{client}}")
      style = "word/styles.xml"
    case .pptx:
      content = .presentation(.init([.init("{{client}}"), .init("{{client}}")]))
      style = "ppt/theme/theme1.xml"
    default:
      content = .workbook(
        .init([.init("Data", rows: [[.text("{{client}}"), .text("{{client}}")]])]))
      style = "xl/styles.xml"
    }
    let request = A.Request(
      format, content, brand: .init("North", theme: .iris, footer: "Internal"))
    let data = try A.create(json: JSONEncoder().encode(request))
    let template = try A.OfficeTemplate.discover(in: data, format: format)
    #expect(template.fields.map(\.name) == ["client", "client"])
    let output = try template.render(from: data, json: Data(#"{"client":{"text":"西 & Co"}}"#.utf8))
    let styles = try AuthoringTests.part(output, style)
    #expect(styles.contains(A.Theme.iris.ink) || styles.contains(A.Theme.iris.accent))
    #expect(try AuthoringTests.part(data, style) == styles)
    #expect(throws: (any Error).self) {
      try template.render(from: output, values: ["client": .text("new")])
    }
  }
  @Test func rejectAmbiguous() throws {
    for value in ["{{}}", "Hi {{name}}", "{{x}}{{y}}", "{{bad/url}}", "{{x"] {
      let data = try A.docx(.init([.paragraph(value)]))
      #expect(throws: A.Failure.self) { try A.OfficeTemplate.discover(in: data, format: .docx) }
    }
    #expect(throws: A.Failure.self) {
      try A.create(.init(.pptx, .markdown("A"), master: .init(), brand: .init("N", theme: .iris)))
    }
  }
}
