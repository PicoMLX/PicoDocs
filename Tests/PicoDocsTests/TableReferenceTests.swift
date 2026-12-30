import Foundation
import Testing

@testable import PicoDocs

struct TableReferenceTests {
  typealias A = Authoring
  let fixture = ChartGridTests()
  func book(_ first: String = "[@Qty]*[@[Unit price]]") -> A.Workbook {
    .init([
      .init(
        "Sales",
        rows: [
          [.text("商品"), .text("Qty"), .text("Unit price"), .text("Amount")],
          [.text("A"), .number(2), .number(10), .calculated(first)],
          [.text("B"), .number(3), .number(5), .calculated("Table1[[#This Row],[Qty]]*C3")],
        ], table: true, chart: .init("Sales", values: 4)),
      .init(
        "Report",
        rows: [
          [
            .calculated("SUM(Table1[Amount])"), .calculated("AVERAGE(table1[[#Data],[qty]])"),
            .calculated("COUNT(Table1[商品])"),
          ]
        ]),
    ])
  }
  func totals(_ data: Data) throws -> [Double] {
    try A.formulaTargets(in: data).filter { $0.sheet == "Report" }.compactMap(\.cached)
  }
  @Test func preserveNamesAndMoveA1() throws {
    let original = try A.xlsx(book())
    #expect(try totals(original) == [35, 2.5, 0])
    let wide = try fixture.change(
      original, .insertColumn(3, [.text("New"), .number(4), .number(5)]), on: "Sales")
    let xml = try AuthoringTests.part(wide, fixture.sheet)
    #expect(xml.contains("Table1[[#This Row],[Qty]]*D3"))
    #expect(xml.contains("[@Qty]*[@[Unit price]]"))
    let more = try fixture.change(
      wide, .insertRow(3, [.text("C"), .number(4), .number(0), .number(2), .number(8)]), on: "Sales"
    )
    #expect(try totals(more) == [43, 3, 0])
    let edited = try A.editFormulas(
      [.init(sheet: "Sales", cell: "B2", expected: .number(2), value: .number(5))], in: more)
    #expect(try totals(edited) == [73, 4, 0])
    let fewer = try fixture.change(edited, .removeRow(2), on: "Sales")
    #expect(try totals(fewer) == [23, 3.5, 0])
    #expect(throws: A.Failure.self) { try fixture.change(fewer, .removeColumn(5), on: "Sales") }
  }

  @Test func externalColumnMetadata() throws {
    let input = try A.xlsx(book())
    let file = fixture.table
    let tag = #"<tableColumn id="4" name="Amount"/>"#
    func template(_ expression: String) throws -> Data {
      try fixture.modify(
        input, file, tag,
        #"<tableColumn id="4" name="Amount"><calculatedColumnFormula>\#(expression)</calculatedColumnFormula></tableColumn>"#
      )
    }
    let valid = try template("Table1[[#This Row],[Qty]]*[@[Unit price]]")
    let moved = try fixture.change(
      valid, .insertColumn(1, [.text("ID"), .number(1), .number(2)]), on: "Sales")
    #expect(try totals(moved) == [35, 2.5, 0])
    #expect(
      try AuthoringTests.part(moved, file).contains(
        "<calculatedColumnFormula>Table1[[#This Row],[Qty]]"))
    for bad in ["B2*C2", "[@Missing]", "[X.xlsx]Sales!A1"] {
      let damaged = try template(bad)
      #expect(throws: A.Failure.self) { try fixture.change(damaged, .removeRow(3), on: "Sales") }
    }
  }

  @Test(arguments: [
    "[@Amount]", "Table1[Qty]*5", "Missing[@Qty]", "[@Bad]", "SUM(Table1[[#Totals],[Qty]])",
    "[External.xlsx]Sheet!A1",
  ])
  func unsafe(_ formula: String) throws {
    #expect(throws: A.Failure.self) { try A.xlsx(book(formula)) }
  }
}
