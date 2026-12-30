import Foundation
import Testing

@testable import PicoDocs

struct AuthoringFormulaEditTests {
  typealias A = Authoring
  let path = "xl/worksheets/sheet1.xml"
  let chart = "xl/charts/chart1.xml"
  let years = "Inputs!$B$2"
  let update = A.FormulaEdit(sheet: "Inputs", cell: "B2", expected: .number(2), value: .number(3))
  func workbook() throws -> Data {
    try A.xlsx(
      .init([
        .init(
          "Equipment",
          rows: [
            [.text("Model"), .text("Purchase"), .text("Yearly service"), .text("Ownership cost")],
            [
              .text("Compact"), .number(640, format: .currency), .number(90, format: .currency),
              .calculated("B2+C2*" + years, format: .currency),
            ],
            [
              .text("Pro"), .number(920, format: .currency), .number(140, format: .currency),
              .number(1200, format: .currency),
            ],
          ], widths: [20, 18, 22, 24], rowHeight: 26, frozenHeader: true, table: true,
          chart: .init("Cost of ownership in USD", values: 4)),
        .init(
          "Inputs",
          rows: [
            [.text("Assumption"), .text("Value")],
            [.text("Ownership in years"), .number(2)],
            [
              .text("Savings with Compact"),
              .calculated("Equipment!D3-Equipment!D2", format: .currency),
            ],
            [.text("Savings rate"), .calculated("B3/Equipment!D3", format: .percent)],
          ], widths: [28, 18], frozenHeader: true),
      ]))
  }

  @Test func recalculate() throws {
    let before = try workbook()
    let edit = A.Edit.formulas([
      update,
      .init(
        sheet: "Equipment", cell: "D3", expected: .number(1200), value: .formula("B3+C3*" + years)),
    ])
    let json = try JSONEncoder().encode(edit)
    let data = try A.apply(JSONDecoder().decode(A.Edit.self, from: json), to: before)
    let targets = try A.formulaTargets(in: data)
    func value(_ sheet: String, _ cell: String) -> Double? {
      targets.first { $0.sheet == sheet && $0.cell == cell }?.cached
    }
    #expect(value("Equipment", "D2") == 910)
    #expect(value("Equipment", "D3") == 1340)
    #expect(value("Inputs", "B3") == 430)
    #expect(value("Inputs", "B4") == 430.0 / 1340)
    let source = try AuthoringParts(before)
    let result = try AuthoringParts(data)
    for (key, bytes) in source.files where ![path, "xl/worksheets/sheet2.xml", chart].contains(key)
    {
      #expect(result.files[key] == bytes)
    }
    let xml = try result.xml(path)
    #expect(xml.all("c").first { $0.attributes["r"] == "D3" }?.attributes["s"] == "1")
    let plot = try result.xml(chart)
    #expect(plot.all("c:v", in: try plot.one("c:numCache")).map(\.text) == ["910.0", "1340.0"])
    #expect(throws: A.Failure.self) { try A.apply(edit, to: data) }
    #if os(macOS)
      if let folder = ProcessInfo.processInfo.environment["PICODOCS_OFFICE_EXAMPLES"] {
        let url = URL(fileURLWithPath: folder)
        try before.write(to: url.appendingPathComponent("Original.xlsx"))
        try data.write(to: url.appendingPathComponent("Recalculated.xlsx"))
        try json.write(to: url.appendingPathComponent("Changes.json"))
      }
    #endif
  }

  @Test func formulaToFormulaAndLiteral() throws {
    let first = try A.editFormulas(
      [
        .init(
          sheet: "Equipment", cell: "D2", expected: .formula("B2+C2*" + years),
          value: .formula("IF(B2<700,B2,700)"))
      ], in: workbook())
    let xml = try AuthoringTests.part(first, path)
    #expect(xml.contains("IF(B2&lt;700,B2,700)</f><v>640.0</v>"))
    let second = try A.editFormulas(
      [
        .init(
          sheet: "Equipment", cell: "D2", expected: .formula("IF(B2<700,B2,700)"),
          value: .number(500))
      ], in: first)
    #expect(try AuthoringParts(second).xml(path).all("f").isEmpty)
    #expect(
      try A.formulaTargets(in: second).first { $0.sheet == "Inputs" && $0.cell == "B3" }?.cached
        == 700)
  }
  @Test func invalidBatch() throws {
    let data = try workbook()
    for change in [
      update,
      .init(sheet: "Equipment", cell: "B2", expected: .number(640), value: .formula("D2")),
      .init(
        sheet: "Equipment", cell: "B2", expected: .number(640), value: .formula("WEBSERVICE(1)")),
      .init(sheet: "Equipment", cell: "B2", expected: .number(640), value: .number(.infinity)),
      .init(sheet: "Equipment", cell: "B2", expected: .number(650), value: .number(0)),
      .init(sheet: "Equipment", cell: "A2", expected: .number(0), value: .number(1)),
    ] {
      #expect(throws: A.Failure.self) { try A.editFormulas([update, change], in: data) }
    }
    #expect(
      try A.formulaTargets(in: data).first { $0.sheet == "Inputs" && $0.cell == "B2" }?.cached == 2)
  }
  @Test func uncachedFormulaInUnlockedWorkbook() throws {
    let original = try A.xlsx(
      .init([.init("Quotes", rows: [[.number(30), .number(5), .calculated("A1*B1")]])]))
    var parts = try AuthoringParts(original)
    let workbook = "xl/workbook.xml"
    let xml = try AuthoringTests.part(original, workbook)
    parts.files[workbook] = Data(
      xml.replacingOccurrences(of: "<sheets>", with: "<workbookProtection/><sheets>").utf8)
    let sheet = try AuthoringTests.part(original, path)
    parts.files[path] = Data(sheet.replacingOccurrences(of: "<v>150.0</v>", with: "<v></v>").utf8)
    let data = try parts.data()
    #expect(try A.formulaTargets(in: data).last?.cached == nil)
    let result = try A.editFormulas(
      [.init(sheet: "Quotes", cell: "B1", expected: .number(5), value: .number(8))], in: data)
    #expect(try A.formulaTargets(in: result).last?.cached == 240)
  }
  @Test func projectedBlanks() throws {
    let book = A.Workbook([.init("Data", rows: [[.number(2), .calculated("A1+C1"), .empty]])])
    let source = try A.xlsx(book)
    let data = try A.editFormulas(
      [.init(sheet: "Data", cell: "A1", expected: .number(2), value: .number(3))], in: source)
    #expect(try A.formulaTargets(in: data).last?.cached == 3)
    #expect(try AuthoringParts(data).xml(path).all("c").count == 2)
    let range = try A.editFormulas(
      [
        .init(
          sheet: "Data", cell: "B1", expected: .formula("A1+C1"), value: .formula("SUM(A1,A2:D20)"))
      ], in: data)
    #expect(try A.formulaTargets(in: range).last?.cached == 3)
    #expect(throws: A.Failure.self) {
      try A.editFormulas(
        [
          .init(
            sheet: "Data", cell: "B1", expected: .formula("A1+C1"), value: .formula("XFD100000"))
        ], in: data)
    }
  }
  @Test func unusedEmptyTab() throws {
    let original = try A.xlsx(
      .init([
        .init("Unused", rows: [[.number(0)]]),
        .init("Inputs", rows: [[.number(1), .number(2), .calculated("A1+B1")]]),
      ]))
    var parts = try AuthoringParts(original)
    let sheet = try parts.xml(path)
    try parts.patch(
      path, [.init(range: try sheet.one("sheetData").range, replacement: "<sheetData/>")])
    let data = try parts.data()
    #expect(try A.formulaTargets(in: data).count == 3)
    let result = try A.editFormulas(
      [.init(sheet: "Inputs", cell: "B1", expected: .number(2), value: .number(8))], in: data)
    #expect(try A.formulaTargets(in: result).last?.cached == 9)
    #expect(try AuthoringParts(result).files[path] == parts.files[path])
  }
  @Test(arguments: ["EQUIPMENT", "'eQuIpMeNt'"])
  func chartSheetCase(_ spelling: String) throws {
    let source = try workbook()
    var parts = try AuthoringParts(source)
    let xml = try AuthoringTests.part(source, chart)
    parts.files[chart] = Data(
      xml.replacingOccurrences(of: "'Equipment'!", with: spelling + "!").utf8)
    let change = A.FormulaEdit(sheet: "INPUTS", cell: "B2", expected: .number(2), value: .number(3))
    let result = try A.editFormulas([change], in: parts.data())
    let output = try AuthoringTests.part(result, chart)
    #expect(output.contains(spelling + "!$D$2:$D$3"))
    #expect(output.contains("<c:v>910.0</c:v>"))
    #expect(throws: A.Failure.self) { try A.editFormulas([change, update], in: source) }
  }

  @Test func linkedSeriesTitle() throws {
    let source = try workbook()
    var parts = try AuthoringParts(source)
    let xml = try AuthoringTests.part(source, chart)
    let label =
      #"<c:tx><c:strRef><c:f>Equipment!$D$1</c:f><c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>Ownership cost</c:v></c:pt></c:strCache></c:strRef></c:tx>"#
    let order = #"<c:order val="0"/>"#
    parts.files[chart] = Data(xml.replacingOccurrences(of: order, with: order + label).utf8)
    let data = try A.editFormulas([update], in: parts.data())
    let output = try AuthoringTests.part(data, chart)
    #expect(output.contains(label))
    #expect(output.contains("<c:v>910.0</c:v>"))
  }
  @Test func unsupportedSources() throws {
    let data = try workbook()
    for (part, find, replace) in [
      (path, "</sheetData>", "</sheetData><sheetProtection/>"),
      (path, "<f>", "<f t=\"shared\" si=\"1\">"),
      (path, "</sheetData>", "</sheetData><mergeCells/>"),
      (path, "r=\"B2\"", "r=\"B3\""),
      (chart, "$D$2:$D$3", "$D$2:$E$3"),
      ("xl/workbook.xml", "<sheets>", "<workbookProtection lockStructure=\"1\"/><sheets>"),
    ] {
      var parts = try AuthoringParts(data)
      let xml = try AuthoringTests.part(data, part)
      try #require(xml.contains(find))
      parts.files[part] = Data(xml.replacingOccurrences(of: find, with: replace).utf8)
      #expect(throws: (any Error).self) { try A.editFormulas([update], in: parts.data()) }
    }
  }
}
