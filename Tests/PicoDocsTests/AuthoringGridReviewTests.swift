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
