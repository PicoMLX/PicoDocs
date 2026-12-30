import Foundation
import Testing

@testable import PicoDocs

struct SharedGridTests {
  let fixture = ChartGridTests()
  let path = "xl/text/labels.xml"

  func example(index: String = "1") throws -> Data {
    var parts = try AuthoringParts(fixture.example())
    try parts.append(
      "xl/_rels/workbook.xml.rels",
      #"<Relationship Id="strings" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="text/labels.xml"/>"#,
      to: "Relationships")
    try parts.append(
      AuthoringParts.types,
      #"<Override PartName="/xl/text/labels.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>"#,
      to: "Types")
    parts.files[path] = Data(
      #"<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="4" uniqueCount="2"><si><t>Market</t></si><si><r><rPr><b/></rPr><t>東</t></r><r><t>京 &amp; Co</t></r></si></sst>"#
        .utf8)
    for (sheet, labels) in [
      (fixture.sheet, ["Market", "Zürich", "Japan"]), ("xl/worksheets/sheet2.xml", ["Area"]),
    ] {
      var xml = String(decoding: try #require(parts.files[sheet]), as: UTF8.self)
      for label in labels {
        let original = #"t="inlineStr"><is><t xml:space="preserve">\#(label)</t></is>"#
        try #require(xml.contains(original))
        xml = xml.replacingOccurrences(
          of: original, with: #"t="s"><v>\#(label == "Market" ? "0" : index)</v>"#)
      }
      parts.files[sheet] = Data(xml.utf8)
    }
    return try parts.data()
  }

  @Test func preserveRichRunsAndRefreshLabels() throws {
    let source = try example()
    let spanned = try fixture.modify(
      source, fixture.sheet, #"<row r="1""#, #"<row spans="1:3" r="1""#)
    let added = try fixture.change(spanned, .insertRow(3, [.text("Köln"), .number(1), .number(8)]))
    let parts = try AuthoringParts(added)
    #expect(parts.files[path] == (try AuthoringParts(source)).files[path])
    #expect(
      try parts.xml(fixture.chart).all("c:v").prefix(3).map(\.text) == [
        "東京 & Co", "Köln", "東京 & Co",
      ])
    let deleted = try fixture.change(added, .removeRow(2))
    let expected = try AuthoringTests.part(source, path).replacingOccurrences(
      of: #"count="4""#, with: #"count="3""#)
    #expect(try AuthoringTests.part(deleted, path) == expected)
    let wider = try fixture.change(
      deleted, .insertColumn(2, [.text("Qty"), .number(1), .number(2)]))
    #expect(try AuthoringTests.part(wider, fixture.sheet).contains(#"spans="1:4""#))
    #expect(try AuthoringParts(wider).xml(fixture.table).one("table").attributes["ref"] == "A1:D3")
  }

  @Test(arguments: ["-1", "2", "x", "99999999999999999999"])
  func invalidReferences(_ index: String) throws {
    let source = try example(index: index)
    #expect(throws: Authoring.Failure.self) { try fixture.change(source, .removeRow(2)) }
  }
}
