import Foundation
import Testing

@testable import PicoDocs

struct AuthoringFormulaTests {
  typealias A = Authoring

  @Test func arithmetic() throws {
    let formulas = [
      "1+2*3-8/4", "-(2+4)*3", "ABS(-5)", "ROUND(1.005,2)", "ROUND(-125,-1)",
      "IF(1<>2,100*15%,1/0)", "IF(1>=2,1/0,IF(3<4,2,0))",
      "SUM($A$1:C1,MIN(A1,B1))", "MAX($A1:B$1,12)", "AVERAGE(B1:E1)", "COUNT(A1:E1)",
      "E1+1", "SUM(A1,A1+1,B1*2)", "2*($A$1+$B1)",
    ]
    let book = A.Workbook([
      .init(
        "Results",
        rows: [
          [.number(2), .number(4), .text("note"), .empty, .boolean(true)],
          formulas.map { .calculated($0) },
        ])
    ])
    let resolved = try book.resolvingFormulas()
    #expect(
      resolved.sheets[0].rows[1].compactMap(\.numeric) == [
        5, -18, 5, 1.01, -130, 15, 2, 8, 12, 4, 2, 2, 13, 12,
      ])
    #expect(book.sheets[0].rows[1].first?.numeric == nil)
    #expect(throws: A.Failure.self) {
      try A.Sheet("One", rows: [[.calculated("1")]]).applying(.insertRow(1, [.empty]))
    }
  }
  @Test func references() throws {
    let book = A.Workbook([
      .init(
        "Out", rows: [[.calculated("SUM('O''Brien 計画'!$A1:B1)+Inputs!A1"), .calculated("A1*2")]]),
      .init("O'Brien 計画", rows: [[.calculated("Inputs!A1*2"), .calculated("A1+1")]]),
      .init("Inputs", rows: [[.formula("2+3", cached: 5)]]),
    ])
    #expect(try book.resolvingFormulas().sheets[0].rows[0].compactMap(\.numeric) == [26, 52])
    let bytes = try A.xlsx(book)
    #expect(try AuthoringTests.part(bytes, "xl/worksheets/sheet1.xml").contains("<v>52.0</v>"))
  }
  @Test(arguments: [
    "A1", "SUM(A1:B1)", "Missing!A1", "'[/tmp/a.xlsx]Sheet'!B2", "'https://example.org'!A1",
    "A1!A2", "B2", "1/0", "A0", "SUM(A1:XFD1048576)", "=SUM(1,2)", "SUM(1,)", "ABS(1,2)",
    "ROUND(1,17)", "IF(1,1,WEBSERVICE(2))", "XFE1", "DDE(1)", "IF(1,1)", "COUNT()", "1+",
    "SUM(A1:B1+1)", String(repeating: "1+", count: 1024) + "1",
  ])
  func rejected(_ source: String) throws {
    #expect(throws: A.Failure.self) {
      try A.xlsx(.init([.init("Data", rows: [[.calculated(source), .number(1)]])]))
    }
  }
  @Test func dependencyGuards() throws {
    let cycle = A.Workbook([
      .init("Left", rows: [[.calculated("Right!A1")]]),
      .init("Right", rows: [[.calculated("Left!A1")]]),
    ])
    #expect(throws: A.Failure.self) { try cycle.resolvingFormulas() }
    let chain: [[A.Cell]] = (1...600).map { [.calculated("A\($0+1)")] }
    #expect(throws: A.Failure.self) {
      try A.Workbook([.init("Chain", rows: chain + [[.number(0)]])]).resolvingFormulas()
    }
    let text = A.Workbook([.init("Input", rows: [[.text("x"), .calculated("A1+1")]])])
    #expect(throws: A.Failure.self) { try text.resolvingFormulas() }
    let explicit = A.Workbook([.init("Input", rows: [[.formula("Unknown!A1", cached: 0)]])])
    #expect(throws: A.Failure.self) { try A.xlsx(explicit) }
  }

  @Test func purchaseExample() throws {
    let book = A.Workbook([
      .init(
        "Comparison",
        rows: [
          [
            .text("Model"), .text("Purchase"), .text("Service per year"), .text("Total cost"),
            .text("Per month"),
          ],
          [
            .text("Compact"), .number(640, format: .currency), .number(90, format: .currency),
            .calculated("B2+C2*Inputs!$B$2", format: .currency),
            .calculated("ROUND(D2/(Inputs!$B$2*12),2)", format: .currency),
          ],
          [
            .text("Pro"), .number(920, format: .currency), .number(140, format: .currency),
            .calculated("B3+C3*Inputs!$B$2", format: .currency),
            .calculated("ROUND(D3/(Inputs!$B$2*12),2)", format: .currency),
          ],
        ], widths: [17, 17, 22, 18, 17], rowHeight: 26, frozenHeader: true, table: true,
        chart: .init("Ownership cost in USD", values: 4)),
      .init(
        "Inputs",
        rows: [
          [.text("Planning assumption"), .text("Value")],
          [.text("Years of ownership"), .number(3)],
          [
            .text("Savings with Compact"),
            .calculated("Comparison!D3-Comparison!D2", format: .currency),
          ],
          [
            .text("Savings rate"),
            .calculated("IF(Comparison!D3>0,B3/Comparison!D3,0)", format: .percent),
          ],
        ], widths: [32, 19], rowHeight: 26, frozenHeader: true),
    ])
    let json = try JSONEncoder().encode(book)
    let data = try A.xlsx(JSONDecoder().decode(A.Workbook.self, from: json))
    let sheet = try AuthoringTests.part(data, "xl/worksheets/sheet1.xml")
    #expect(sheet.contains("<f>B2+C2*Inputs!$B$2</f><v>910.0</v>"))
    #expect(sheet.contains("<v>25.28</v>"))
    let chart = try AuthoringTests.part(data, "xl/charts/chart1.xml")
    #expect(chart.contains("<c:v>910.0</c:v>") && chart.contains("<c:v>1340.0</c:v>"))
    #expect(try AuthoringTests.part(data, "xl/worksheets/sheet2.xml").contains("<v>430.0</v>"))
    #if os(macOS)
      if let dir = ProcessInfo.processInfo.environment["PICODOCS_OFFICE_EXAMPLES"] {
        let folder = URL(fileURLWithPath: dir)
        try data.write(to: folder.appendingPathComponent("Formulas.xlsx"))
        try json.write(to: folder.appendingPathComponent("Formulas.json"))
      }
    #endif
  }
}
