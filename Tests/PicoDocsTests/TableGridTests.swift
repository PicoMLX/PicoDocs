import Foundation
import Testing

@testable import PicoDocs

struct TableGridTests {
  typealias A = Authoring
  let sheet = "xl/worksheets/sheet1.xml"
  let table = "xl/tables/table1.xml"
  let links = "xl/worksheets/_rels/sheet1.xml.rels"

  func example() throws -> Data {
    try A.xlsx(
      .init([
        .init(
          "Costs",
          rows: [
            [.text("Region"), .text("Amount"), .text("Tax")],
            [.text("Québec"), .number(20), .calculated("B2*0.1")],
            [.text("東京"), .number(30), .calculated("B3*0.1")],
          ], widths: [22, 12, 17], frozenHeader: true, table: true),
        .init("Summary", rows: [[.text("Total")], [.calculated("SUM(Costs!C2:C3)")]], table: true),
      ]))
  }

  func edit(_ data: Data, _ edit: A.GridEdit) throws -> Data {
    try A.apply(.grid(sheet: "Costs", change: edit), to: data)
  }

  @Test func rowsAndFormulas() throws {
    let original = try example()
    let result = try edit(original, .insertRow(3, [.text("서울"), .number(40), .number(4)]))
    let xml = try AuthoringParts(result).xml(table)
    #expect(try xml.one("table").attributes["ref"] == "A1:C4")
    #expect(try xml.one("autoFilter").attributes["ref"] == "A1:C4")
    #expect(try A.formulaTargets(in: result).last?.cached == 9)
    let appended = try edit(result, .insertRow(5, [.text("Oslo"), .number(100), .number(10)]))
    #expect(try AuthoringParts(appended).xml(table).one("table").attributes["ref"] == "A1:C5")
    let restored = try edit(try edit(appended, .removeRow(5)), .removeRow(3))
    let before = try AuthoringParts(original)
    let after = try AuthoringParts(restored)
    for path in [table, links, "xl/tables/table2.xml", sheet, "xl/styles.xml"] {
      #expect(before.files[path] == after.files[path])
    }
  }

  @Test func columnIdentityAndWidth() throws {
    let original = try example()
    let result = try edit(
      original, .insertColumn(2, [.text("R&D <新> _x0041_"), .number(1), .number(2)]))
    let parts = try AuthoringParts(result)
    let cols = try parts.xml(table).all("tableColumn")
    #expect(cols.compactMap { $0.attributes["id"] } == ["1", "4", "2", "3"])
    #expect(SpreadsheetMLText.decode(try #require(cols[1].attributes["name"])) == "R&D <新> _x0041_")
    let xml = try parts.xml(sheet)
    #expect(xml.all("col").compactMap { $0.attributes["min"] } == ["1", "3", "4"])
    #expect(xml.all("c")[1].attributes["s"] == "5")
    #expect(try xml.one("pane").attributes["topLeftCell"] == "A2")
    #expect(try A.formulaTargets(in: result).last?.cached == 5)
    #expect(try AuthoringTests.part(result, "xl/worksheets/sheet2.xml").contains("Costs!D2:D3"))
    let back = try edit(result, .removeColumn(2))
    #expect(try AuthoringTests.part(back, table) == AuthoringTests.part(original, table))
    #expect(try AuthoringTests.part(back, sheet) == AuthoringTests.part(original, sheet))
    let appended = try edit(original, .insertColumn(4, [.text("Owner"), .text("A"), .text("B")]))
    #expect(try AuthoringParts(appended).xml(table).one("tableColumns").attributes["count"] == "4")
  }

  @Test func rejectAmbiguityAndDamage() throws {
    let original = try example()
    for bad in [
      A.Cell.text("AMOUNT"), .text(" "), .number(0), .text(String(repeating: "a", count: 256)),
    ] {
      #expect(throws: A.Failure.self) {
        try edit(original, .insertColumn(1, [bad, .number(0), .number(1)]))
      }
    }
    #expect(throws: A.Failure.self) { try edit(original, .removeRow(1)) }
    let small = try A.xlsx(
      .init([.init("Costs", rows: [[.text("X")], [.number(1)]], table: true)]))
    #expect(throws: A.Failure.self) { try edit(small, .removeRow(2)) }
    for (path, find, replacement) in [
      (links, "../tables/table1.xml", "../../../../outside.xml"),
      (links, "../tables/table1.xml", "../tables/table2.xml"),
      (table, "Region", "Wrong header"),
      (links, "Target=", "TargetMode=\"External\" Target="),
      (table, "totalsRowShown=\"0\"", "totalsRowCount=\"1\""),
      (table, "<tableColumns count=\"3\"", "<tableColumns count=\"2\""),
      (table, "</table>", "<sortState ref=\"A2:A3\"/></table>"),
      (table, "<autoFilter ref=\"A1:C3\"/>", "<autoFilter ref=\"A1:C2\"/>"),
    ] {
      var parts = try AuthoringParts(original)
      let xml = try AuthoringTests.part(original, path)
      try #require(xml.contains(find))
      parts.files[path] = Data(xml.replacingOccurrences(of: find, with: replacement).utf8)
      let bytes = try parts.data()
      #expect(throws: (any Error).self) { try edit(bytes, .removeColumn(1)) }
    }
  }

  @Test func sheetAutoFilter() throws {
    let data = try A.xlsx(
      .init([
        .init("Costs", rows: [[.text("X"), .text("Y")], [.number(1), .number(2)]], filter: true)
      ]))
    let out = try edit(data, .insertRow(3, [.number(2), .number(4)]))
    #expect(try AuthoringParts(out).xml(sheet).one("autoFilter").attributes["ref"] == "A1:B3")
  }
}

extension TableGridTests {
  @Test func additionsAboveHeaderAndAtLeftEdge() throws {
    let original = try A.xlsx(.init([
      .init("Costs", rows: [[.text("Product")], [.text("A")]], table: true)
    ]))
    let moved = try edit(original, .insertRow(1, [.text("Quarterly report")]))
    let expanded = try edit(moved, .insertColumn(1, [.text("Q1"), .text("Area"), .text("North")]))
    let result = try AuthoringParts(expanded).xml(table)
    #expect(try result.one("table").attributes["ref"] == "A2:B3")
    #expect(result.all("tableColumn").compactMap { $0.attributes["name"] } == ["Area", "Product"])
    let restored = try edit(try edit(expanded, .removeColumn(1)), .removeRow(1))
    #expect(try AuthoringTests.part(restored, table) == AuthoringTests.part(original, table))
  }
}
