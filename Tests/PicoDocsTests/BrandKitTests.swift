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

extension BrandKitTests {
  private func picture(_ alt: String) throws -> Data {
    try A.docx(.init([.image("pic")]), assets: ["pic": .init(AuthoringTests.png, alt: alt)])
  }

  @Test func changedPictureMarkerIsStale() throws {
    let source = try picture("{{logo}}")
    let template = try A.OfficeTemplate.discover(in: source, format: .docx)
    var parts = try AuthoringParts(source)
    let path = WordEditor.documentPath
    let xml = try AuthoringTests.part(source, path)
    parts.files[path] = Data(xml.replacingOccurrences(of: "{{logo}}", with: "{{signature}}").utf8)
    let changed = try parts.data()
    let image = try #require(A.wordPictures(in: changed).first)
    try #require(image.alt == "{{signature}}")
    try #require(A.wordPictures(in: source).first?.id == image.id)
    #expect(throws: A.Failure.stale("Refresh the Word picture field")) {
      try template.render(
        from: changed, values: ["logo": .asset("img")],
        assets: ["img": .init(AuthoringTests.png, alt: "North")])
    }
  }

  @Test func pictureMarkerConsumed() throws {
    let source = try picture("{{logo}}")
    let fields = try A.OfficeTemplate.discover(in: source, format: .docx)
    let template = try JSONDecoder().decode(
      A.OfficeTemplate.self, from: JSONEncoder().encode(fields))
    for alt: String? in [nil, "North & South"] {
      let result = try template.render(
        from: source, values: ["logo": .asset("img")],
        assets: ["img": .init(AuthoringTests.png, alt: alt)])
      #expect(try A.wordPictures(in: result).first?.alt == (alt ?? ""))
      #expect(throws: A.Failure.self) { try A.OfficeTemplate.discover(in: result, format: .docx) }
    }
    #expect(throws: A.Failure.self) {
      try template.render(
        from: source, values: ["logo": .asset("img")],
        assets: ["img": .init(AuthoringTests.png, alt: "{{logo}}")])
    }
  }

  @Test func ordinaryPictureKeepsItsDescription() throws {
    let source = try picture("Company logo")
    let target = try #require(A.inspectOffice(source, format: .docx).targets.first)
    let updated = try A.apply(
      .office(target: target, value: .asset("new")), to: source,
      assets: ["new": .init(AuthoringTests.png)])
    #expect(try A.wordPictures(in: updated).first?.alt == "Company logo")
  }
}
