import Foundation
import Testing

@testable import PicoDocs

struct MultiSeriesGridTests {
  typealias A = Authoring
  let fixture = ChartGridTests()
  let data = [
    [A.Cell.text("Region"), .text("Q1"), .text("Q2")],
    [.text("Paris"), .number(1), .number(2)],
    [.text("北京"), .number(4), .number(8)],
  ]
  @Test func countEscapedCategoryBytesAcrossSeries() throws {
    let chart = A.Chart("Trend", additionalValues: [3, 4, 5, 6, 7])
    let header = (1...7).map { A.Cell.text("Column \($0)") }
    let row =
      [A.Cell.text(String(repeating: "\r", count: 1024))]
      + Array(repeating: A.Cell.number(1), count: 6)
    // Six copies of each escaped label cost 30,720 bytes. 410 rows exceed 12 MiB.
    var sheet = A.Sheet("Data", rows: [header] + Array(repeating: row, count: 409))
    _ = try ChartWriter(sheet, chart: chart, theme: .grove)
    // The 1,000-row case would also exceed the reader's 16 MiB XML limit.
    for count in [410, 1000] {
      sheet.rows = [header] + Array(repeating: row, count: count)
      #expect(throws: A.Failure.limit("Reduce the repeated chart labels to 12 MiB")) {
        try ChartWriter(sheet, chart: chart, theme: .grove)
      }
    }
  }

  @Test func createAndEdit() throws {
    let chart = A.Chart("Revenue", values: 2, additionalValues: [3])
    let sheet = A.Sheet("Sales", rows: data, table: true, chart: chart)
    let decoded = try JSONDecoder().decode(A.Sheet.self, from: JSONEncoder().encode(sheet))
    let source = try A.xlsx(.init([decoded]))
    if let folder = ProcessInfo.processInfo.environment["PICODOCS_SAMPLE_DIRECTORY"] {
      try source.write(to: URL(fileURLWithPath: folder).appendingPathComponent("Quarterly.xlsx"))
    }
    let input = try AuthoringParts(source).xml(fixture.chart)
    #expect(input.all("c:ser").count == 2)
    #expect(input.all("c:legend").count == 1)
    #expect(
      input.all("c:v").map(\.text) == [
        "Q1", "Paris", "北京", "1.0", "4.0", "Q2", "Paris", "北京", "2.0", "8.0",
      ])
    let extra: [A.Cell] = [.text("Product"), .text("A"), .text("B")]
    let wider = try fixture.change(source, .insertColumn(3, extra), on: "Sales")
    let view = try decoded.applying(.insertColumn(3, extra))
    #expect(view.chart?.additionalValues == [4])
    #expect(throws: A.Failure.self) { try view.applying(.removeColumn(4)) }
    let updated = try AuthoringTests.part(wider, fixture.chart)
    #expect(updated.contains("'Sales'!$D$1") && updated.contains("'Sales'!$D$2:$D$3"))
    let smaller = try fixture.change(wider, .removeColumn(3), on: "Sales")
    #expect(
      try AuthoringTests.part(smaller, fixture.chart) == AuthoringTests.part(source, fixture.chart))
    #expect(throws: A.Failure.self) { try fixture.change(source, .removeColumn(3), on: "Sales") }
    let damaged = try fixture.modify(
      source, fixture.chart, #"<c:idx val="1"/>"#, #"<c:idx val="0"/>"#)
    #expect(throws: A.Failure.self) { try fixture.change(damaged, .removeRow(2), on: "Sales") }
  }

  // XlsxWriter fixture with a shared string table, two linked chart titles,
  // structured references, two omitted rows and an aggregate below the table.
  @Test func doNotSplitPairedRangesAtTableBoundary() throws {
    let source = try Fixture.data("xlsxwriter-markets", "xlsx")
    // Only the numeric range is in the table. The first data-row insertion
    // would extend it while moving the equally long outside category range.
    let moved = try fixture.modify(source, fixture.table, "A1:D4", "B1:D4")
    let metadata = try fixture.modify(
      moved, fixture.table, #"<tableColumns count="4">"#, #"<tableColumns count="3">"#)
    let externalLabels = try fixture.modify(
      metadata, fixture.table, #"<tableColumn id="1" name="Market"/>"#, "")
    let safe = try fixture.change(
      externalLabels, .insertRow(3, [.text("KR"), .number(2), .number(5), .number(10)]),
      on: "Markets")
    #expect(try A.formulaTargets(in: safe).last?.cached == 200)
    #expect(throws: A.Failure.self) {
      try fixture.change(
        externalLabels, .insertRow(2, [.text("KR"), .number(2), .number(5), .number(10)]),
        on: "Markets")
    }
  }

  @Test func importedWorkbook() throws {
    let input = try Fixture.data("xlsxwriter-markets", "xlsx")
    let more = try fixture.change(
      input, .insertRow(2, [.text("Seoul"), .number(8), .number(5), .number(40)]), on: "Markets")
    let calculated = try A.editFormulas(
      [
        .init(
          sheet: "Markets", cell: "D2", expected: .number(40),
          value: .formula("Sales[[#This Row],[Units]]*Sales[[#This Row],[Price]]"))
      ], in: more)
    let out = try fixture.change(
      calculated,
      .insertColumn(
        3,
        [.text("Code"), .text("KR"), .text("FR"), .text("JP"), .text("IE"), .empty, .empty, .empty]),
      on: "Markets")
    let zip = try AuthoringParts(out)
    #expect(try zip.xml(fixture.table).one("table").attributes["ref"] == "A1:E5")
    #expect(try A.formulaTargets(in: out).last?.cached == 230)
    let xml = try PartXML(try #require(zip.files[fixture.chart]), textElements: ["f", "v"])
    #expect(
      xml.all("c:f").map(\.text) == [
        "Markets!$D$1", "Markets!$A$2:$A$5", "Markets!$D$2:$D$5", "Markets!$E$1",
        "Markets!$A$2:$A$5", "Markets!$E$2:$E$5",
      ])
    let values = xml.all("c:numCache").map { cache in
      xml.all("c:v", in: cache).compactMap { Double($0.text) }
    }
    #expect(values == [[5, 10, 20, 22], [40, 20, 60, 110]])
    #expect(
      try zip.xml(fixture.sheet).all("row").compactMap { $0.attributes["r"] } == [
        "1", "2", "3", "4", "5", "8",
      ])
    let back = try fixture.change(out, .removeRow(2), on: "Markets")
    #expect(try A.formulaTargets(in: back).last?.cached == 190)
    if let folder = ProcessInfo.processInfo.environment["PICODOCS_SAMPLE_DIRECTORY"] {
      try out.write(to: URL(fileURLWithPath: folder).appendingPathComponent("Markets-Edited.xlsx"))
    }
  }

  @Test(arguments: [[2], [1], [4], [0], [-1], [Int.max]])
  func rejectInvalidSeries(_ columns: [Int]) throws {
    let sheet = A.Sheet("Data", rows: data, chart: .init("Sales", additionalValues: columns))
    #expect(throws: A.Failure.self) { try A.xlsx(.init([sheet])) }
  }
}
