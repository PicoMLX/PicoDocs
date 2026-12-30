import Foundation
import Testing

@testable import PicoDocs

struct WorksheetPlanningTests {
  typealias A = Authoring
  @Test func numericCriteriaAndText() throws {
    let formulas = [
      #"SUMIFS(B1:B3,A1:A3,">1",B1:B3,"<=40")"#,
      #"COUNTIFS(B1:B3,">=30",A1:A3,2)"#,
      #"AVERAGEIFS(B1:B3,A1:A3,2)"#,
      "XLOOKUP(2,A1:A3,B1:B3,0,0,-1)", "XLOOKUP(9,A1:A3,B1:B3,-1)",
      "LEN(C1)", #"FIND("京",C1)"#, #"LEN("A1")"#,
    ]
    var rows: [[A.Cell]] = [
      [.number(1), .number(20), .text("東京")], [.number(2), .number(30)], [.number(2), .number(40)],
    ]
    rows += formulas.map { [.calculated($0)] }
    let data = try A.xlsx(.init([.init("Plan", rows: rows)]))
    func caches(_ file: Data) throws -> [Double] {
      try A.formulaTargets(in: file).compactMap {
        if case .formula = $0.content { return $0.cached }
        return nil
      }
    }
    #expect(try caches(data) == [70, 2, 35, 40, -1, 2, 2, 2])
    let edited = try A.editFormulas(
      [.init(sheet: "Plan", cell: "B2", expected: .number(30), value: .number(50))], in: data)
    #expect(try caches(edited) == [40, 2, 45, 40, -1, 2, 2, 2])
    let shifted = try A.apply(
      .grid(sheet: "Plan", change: .insertRow(1, [.number(1), .number(1), .text("x")])), to: edited)
    #expect(try caches(shifted) == [40, 2, 45, 40, -1, 2, 2, 2])
  }
  @Test func rulesAndSheets() throws {
    let sheet = A.Sheet(
      "Budget", rows: [[.text("Cost")], [.number(50)]],
      rules: [
        .emphasizeAbove(column: 1, threshold: 40),
        .decimalBetween(column: 1, minimum: 0, maximum: 100),
      ])
    let book = try A.Workbook([sheet]).applying(.add(.init("Next", rows: [[.number(1)]]))).applying(
      .move("Next", to: 1)
    ).applying(.rename("Next", to: "First"))
    #expect(book.sheets.map(\.name) == ["First", "Budget"])
    let result = try A.xlsx(book.applying(.remove("First")))
    let xml = try AuthoringParts(result).xml("xl/worksheets/sheet1.xml")
    #expect(try xml.one("conditionalFormatting").attributes["sqref"] == "A2:A2")
    #expect(try xml.one("dataValidation").attributes["type"] == "decimal")
    #expect(throws: A.Failure.self) { try book.applying(.rename("First", to: "Budget")) }
  }
  @Test(arguments: [
    "SUMIFS(B1:B3,A1:A2,1)", "COUNTIFS(A1:A3,1,B1:B3)", "FIND(\"X\",\"abc\")", "LEN(A1)",
  ])
  func invalid(_ expression: String) {
    #expect(throws: A.Failure.self) { try A.xlsx(ExcelFunctionTests().workbook([expression])) }
  }
}
