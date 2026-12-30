import Foundation
import Testing

@testable import PicoDocs

struct FormulaGridTests {
  typealias A = Authoring

  @Test func rangeAcrossSheets() throws {
    let original = try A.xlsx(
      .init([
        .init("日 Sales", rows: [[.number(2)], [.number(5)]]),
        .init("Totals", rows: [[.calculated("SUM('日 Sales'!$A$1:A2)"), .calculated("A1*2")]]),
      ]))
    let inserted = try A.apply(
      .grid(sheet: "日 Sales", change: .insertRow(2, [.number(7)])), to: original)
    let targets = try A.formulaTargets(in: inserted)
    #expect(targets.suffix(2).map(\.cached) == [14, 28])
    #expect(try AuthoringTests.part(inserted, "xl/worksheets/sheet2.xml").contains("$A$1:A3"))
    let back = try A.apply(.grid(sheet: "日 Sales", change: .removeRow(2)), to: inserted)
    #expect(try A.formulaTargets(in: back).last?.cached == 14)
    #expect(throws: A.Failure.self) {
      try A.apply(.grid(sheet: "日 Sales", change: .removeRow(1)), to: inserted)
    }
  }

  @Test func columnReferencesAndSpeculativeParse() throws {
    let data = try A.xlsx(
      .init([
        .init(
          "Data",
          rows: [
            [.number(3), .number(7), .calculated("SUM($B1*2,A$1)+IF(A1>0,$B$1,0)")]
          ])
      ]))
    let edit = try A.apply(.grid(sheet: "Data", change: .insertColumn(2, [.number(40)])), to: data)
    let target = try #require(A.formulaTargets(in: edit).last)
    #expect(target.cell == "D1" && target.cached == 24)
    guard case .formula(let source) = target.content else {
      Issue.record("Missing formula")
      return
    }
    #expect(source == "SUM($C1*2,A$1)+IF(A1>0,$C$1,0)")
    let back = try A.apply(.grid(sheet: "Data", change: .removeColumn(2)), to: edit)
    #expect(try A.formulaTargets(in: back).last?.cached == 24)
  }

  @Test func unsupportedAndHiddenReferences() throws {
    let original = try A.xlsx(
      .init([.init("Data", rows: [[.number(1), .formula("IF(1,3,A1)", cached: 3)]])]))
    let path = "xl/worksheets/sheet1.xml"
    var parts = try AuthoringParts(original)
    let xml = try AuthoringTests.part(original, path)
    parts.files[path] = Data(xml.replacingOccurrences(of: "IF(1,3,A1)", with: "UNKNOWN(A1)").utf8)
    for data in [original, try parts.data()] {
      #expect(throws: A.Failure.self) {
        try A.apply(.grid(sheet: "Data", change: .removeColumn(1)), to: data)
      }
    }
  }
}
