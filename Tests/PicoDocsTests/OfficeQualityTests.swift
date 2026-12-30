import Foundation
import Testing

@testable import PicoDocs

struct OfficeQualityTests {
  typealias A = Authoring

  @Test func slides() throws {
    let deck = A.Presentation([
      .init(
        "Low contrast", background: "103C35",
        shapes: [
          .init(.init(60, 50, 300, 50), text: "Overlap", size: 12)
        ]), .init("Image", image: .init("pic")),
    ])
    let output = try A.createChecked(
      .init(.pptx, .presentation(deck)), assets: ["pic": .init(AuthoringTests.png)])
    let issues = Set(output.report.findings.map(\.code))
    #expect(issues == [.lowContrast, .smallText, .overlap, .missingAlt])
    var parts = try AuthoringParts(output.data)
    for name in parts.files.keys where name.hasPrefix("ppt/media/") { parts.files[name] = nil }
    let report = try A.qualityReport(in: parts.data(), format: .pptx)
    #expect(report.findings.contains { $0.code == .missingPart })
  }
  @Test func staleCache() throws {
    let book = A.Workbook([.init("Data", rows: [[.number(3), .formula("A1*2", cached: 7)]])])
    let output = try A.createChecked(.init(.xlsx, .workbook(book)))
    #expect(output.report.findings.map(\.code) == [.staleFormula])
    #expect(output.report.findings.first?.location == "Data!B1")
  }
  @Test func relationships() throws {
    let doc = try A.createChecked(.init(.docx, .markdown("# Intro\n\n[Link](https://example.org)")))
    #expect(doc.report.findings.isEmpty)
    var parts = try AuthoringParts(doc.data)
    parts.files["word/_rels/document.xml.rels"] = nil
    let report = try A.qualityReport(in: parts.data(), format: .docx)
    #expect(report.findings.contains { $0.code == .missingRelationship })
  }
}
