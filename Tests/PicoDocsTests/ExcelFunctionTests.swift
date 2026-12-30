import Foundation
import Testing

@testable import PicoDocs

struct ExcelFunctionTests {
  typealias A = Authoring
  let functions = [
    #"COUNTIF(A1:A3,">=2")"#, #"SUMIF(A1:A3,"<3",B1:B3)"#, "AVERAGEIF(A1:A3,2,B1:B3)",
    "SUMPRODUCT(A1:A3,B1:B3)", "XLOOKUP(2,A1:A3,B1:B3)", "DATE(1970,1,1)", "YEAR(59)", "DAY(60)",
    "MONTH(61)", "DAY(DATE(2024,2,29))",
  ]
  func workbook(_ formulas: [String]) -> A.Workbook {
    .init([
      .init(
        "Costs",
        rows: [[.number(1), .number(20)], [.number(2), .number(30)], [.number(3), .number(40)]]),
      .init(
        "Analysis",
        rows: formulas.map {
          [
            .calculated(
              $0.replacingOccurrences(of: "A1:A3", with: "Costs!A1:A3").replacingOccurrences(
                of: "B1:B3", with: "Costs!B1:B3"))
          ]
        }),
    ])
  }
  @Test func recalculate() throws {
    let bytes = try A.xlsx(workbook(functions))
    func results(_ data: Data) throws -> [Double] {
      try A.formulaTargets(in: data).filter { $0.sheet == "Analysis" }.compactMap(\.cached)
    }
    #expect(try results(bytes) == [2, 50, 30, 200, 30, 25569, 1900, 29, 3, 29])
    #expect(try AuthoringTests.part(bytes, "xl/worksheets/sheet2.xml").contains("_xlfn.XLOOKUP("))
    let updated = try A.editFormulas(
      [.init(sheet: "Costs", cell: "B2", expected: .number(30), value: .number(50))], in: bytes)
    #expect(try results(updated) == [2, 70, 50, 240, 50, 25569, 1900, 29, 3, 29])
    let extended = try A.apply(
      .grid(sheet: "Costs", change: .insertRow(2, [.number(2), .number(4)])), to: updated)
    #expect(try results(extended) == [3, 74, 27, 248, 4, 25569, 1900, 29, 3, 29])
  }
  @Test(arguments: [
    "DATE(99999,1,2)", "DATE(2023,2,29)", "SUMPRODUCT(A1:A3,B1:B2)", "XLOOKUP(9,A1:A3,B1:B3)",
    #"COUNTIF(A1:A3,">bad")"#, "YEAR(-1)",
  ])
  func invalid(_ source: String) {
    #expect(throws: A.Failure.self) { try A.xlsx(workbook([source])) }
  }
}

extension ExcelFunctionTests {
  @Test func quotedSheetNameIn1904Workbook() throws {
    let source = try A.xlsx(
      .init([
        .init("YEAR(", rows: [[.number(3)]]),
        .init("Results", rows: [[.calculated("'YEAR('!A1+1")]]),
      ]))
    let input = try ChartGridTests().modify(
      source, "xl/workbook.xml", "<sheets>", #"<workbookPr date1904="1"/><sheets>"#)
    let output = try A.editFormulas(
      [.init(sheet: "YEAR(", cell: "A1", expected: .number(3), value: .number(8))], in: input)
    #expect(try A.formulaTargets(in: output).last?.cached == 9)
    #expect(throws: A.Failure.self) {
      try A.editFormulas(
        [.init(sheet: "YEAR(", cell: "A1", expected: .number(3), value: .formula("YEAR(365)"))],
        in: input)
    }
  }
}
