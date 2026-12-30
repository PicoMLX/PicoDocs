import Foundation
import Testing

@testable import PicoDocs

struct AuthoringGridReviewTests {
  @Test func relocatedChart() throws {
    let data = try Authoring.xlsx(.init([.init("Grid", rows: [[.text("A")], [.number(1)]])]))
    var parts = try AuthoringParts(data)
    let path = "[Content_Types].xml"
    let xml = try AuthoringTests.part(data, path)
    let declaration =
      #"<Override PartName="/figures/item.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/>"#
    parts.files[path] = Data(
      xml.replacingOccurrences(of: "</Types>", with: declaration + "</Types>").utf8)
    parts.files["figures/item.xml"] = Data("<chart><f>Grid!A2</f></chart>".utf8)
    let workbook = try parts.data()
    #expect(throws: Authoring.Failure.self) {
      try Authoring.apply(.grid(sheet: "Grid", change: .insertRow(2, [.number(2)])), to: workbook)
    }
  }
}

extension AuthoringGridReviewTests {
  @Test func consolidationOnAnotherSheet() throws {
    let data = try Authoring.xlsx(
      .init([
        .init("Grid", rows: [[.number(1), .number(2)], [.number(3), .number(4)]]),
        .init("Totals", rows: [[.number(10)]]),
      ]))
    let changes: [Authoring.GridEdit] = [
      .insertRow(1, [.number(5), .number(6)]), .removeColumn(1),
    ]
    let path = "xl/worksheets/sheet2.xml"
    let xml = try AuthoringTests.part(data, path)
    let source =
      #"<dataConsolidate function="sum"><dataRefs count="1"><dataRef ref="A1:B2" sheet="Grid"/></dataRefs></dataConsolidate>"#
    var parts = try AuthoringParts(data)
    parts.files[path] = Data(
      xml.replacingOccurrences(
        of: "</sheetData>", with: "</sheetData>" + source
      ).utf8)
    let workbook = try parts.data()
    for change in changes {
      _ = try Authoring.apply(.grid(sheet: "Grid", change: change), to: data)
      #expect(throws: Authoring.Failure.self) {
        try Authoring.apply(.grid(sheet: "Grid", change: change), to: workbook)
      }
    }
  }
}
