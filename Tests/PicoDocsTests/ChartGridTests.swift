import Foundation
import Testing

@testable import PicoDocs

struct ChartGridTests {
  typealias A = Authoring
  let name = "O'Brien & Co"
  let chart = "xl/charts/chart1.xml"
  let drawing = "xl/drawings/drawing1.xml"
  let table = "xl/tables/table1.xml"
  let sheet = "xl/worksheets/sheet1.xml"

  func example() throws -> Data {
    try A.xlsx(
      .init([
        .init(
          name,
          rows: [
            [.text("Market"), .text("Units"), .text("Revenue")],
            [.text("Zürich"), .number(8), .calculated("B2*2", format: .currency)],
            [.text("Japan"), .number(9), .calculated("B3*2", format: .currency)],
          ], widths: [18, 15, 14], frozenHeader: true, table: true, chart: .init("Sales", values: 3)
        ),
        .init(
          "Other",
          rows: [
            [.text("Area"), .text("Units"), .text("Sales")],
            [.text("A"), .number(3), .number(12)],
            [.text("B"), .number(4), .number(16)],
          ]),
      ]))
  }
  func change(_ data: Data, _ edit: A.GridEdit, on target: String? = nil) throws -> Data {
    let op = try JSONDecoder().decode(A.GridEdit.self, from: JSONEncoder().encode(edit))
    return try A.apply(.grid(sheet: target ?? name, change: op), to: data)
  }
  func modify(_ data: Data, _ path: String, _ source: String, _ value: String) throws -> Data {
    var parts = try AuthoringParts(data)
    let xml = try AuthoringTests.part(data, path)
    try #require(xml.contains(source))
    parts.files[path] = Data(xml.replacingOccurrences(of: source, with: value).utf8)
    return try parts.data()
  }

  @Test func combinedRoundTrip() throws {
    let input = try example()
    let added = try change(input, .insertRow(3, [.text("Éire & 北京"), .number(1), .number(100)]))
    let wider = try change(
      added, .insertColumn(2, [.text("Owner"), .text("A"), .text("B"), .text("C")]))
    let parts = try AuthoringParts(wider)
    let xml = try parts.xml(chart)
    let inserted = try parts.xml(sheet).all("c").first { $0.attributes["r"] == "D3" }
    #expect(inserted?.attributes["s"] == "1")
    #expect(try parts.xml(table).one("table").attributes["ref"] == "A1:D4")
    #expect(try AuthoringTests.part(wider, drawing).contains("<xdr:row>6</xdr:row>"))
    #expect(try AuthoringTests.part(wider, chart).contains("$D$2:$D$4"))
    #expect(try AuthoringTests.part(wider, sheet).contains("<f>C4*2</f>"))
    #expect(xml.all("c:ptCount").compactMap { $0.attributes["val"] } == ["3", "3"])
    #expect(xml.all("c:pt").compactMap { $0.attributes["idx"] } == ["0", "1", "2", "0", "1", "2"])
    #expect(
      xml.all("c:v").map(\.text) == ["Zürich", "Éire & 北京", "Japan", "16.0", "100.0", "18.0"])
    let edited = try A.editFormulas(
      [.init(sheet: name, cell: "C4", expected: .number(9), value: .number(7))], in: wider)
    #expect(try AuthoringParts(edited).xml(chart).all("c:v").last?.text == "14.0")
    let back = try change(try change(wider, .removeColumn(2)), .removeRow(3))
    let original = try AuthoringParts(input)
    let restored = try AuthoringParts(back)
    for path in [
      chart, table, sheet, drawing, "xl/styles.xml", "xl/worksheets/sheet2.xml",
      "xl/worksheets/_rels/sheet1.xml.rels", "xl/drawings/_rels/drawing1.xml.rels",
    ] {
      #expect(restored.files[path] == original.files[path], "Changed \(path)")
    }
  }

  @Test func chartOnDifferentSheet() throws {
    let input = try modify(example(), chart, "'O''Brien &amp; Co'!", "'Other'!")
    let result = try change(
      input, .insertRow(4, [.text("C"), .number(10), .number(55)]), on: "Other")
    let parts = try AuthoringParts(result)
    #expect(try parts.xml(chart).all("c:v").map(\.text) == ["A", "B", "C", "12.0", "16.0", "55.0"])
    #expect(try AuthoringTests.part(result, chart).contains("$C$2:$C$4"))
    #expect(try AuthoringTests.part(result, drawing) == AuthoringTests.part(input, drawing))
    let first = try change(result, .removeRow(2), on: "Other")
    #expect(
      try AuthoringParts(first).xml(chart).all("c:v").map(\.text) == ["B", "C", "16.0", "55.0"])
    let single = try change(first, .removeRow(3), on: "Other")
    #expect(throws: A.Failure.self) { try change(single, .removeRow(2), on: "Other") }
  }

  @Test func chartOnlyAndTwoCellAnchor() throws {
    let input = try A.xlsx(
      .init([
        .init(
          name,
          rows: [
            [.text("Name"), .text("Total")], [.text("A"), .number(1)], [.text("B"), .number(2)],
          ], chart: .init("Values"))
      ]))
    let converted = try modify(input, drawing, "oneCellAnchor", "twoCellAnchor")
    let two = try modify(
      converted, drawing, #"<xdr:ext cx="6200000" cy="3487500"/>"#,
      "<xdr:to><xdr:col>5</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>15</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>"
    )
    let moved = try change(two, .insertColumn(1, [.text("ID"), .number(1), .number(2)]))
    let source = try AuthoringTests.part(moved, drawing)
    #expect(source.contains("<xdr:col>1</xdr:col>") && source.contains("<xdr:col>6</xdr:col>"))
    let first = try change(moved, .insertRow(2, [.number(3), .text("C"), .number(5)]))
    #expect(
      try AuthoringParts(first).xml(chart).all("c:v").map(\.text) == [
        "C", "A", "B", "5.0", "1.0", "2.0",
      ])
    #expect(try AuthoringTests.part(first, chart).contains("$B$2:$B$4"))
    #expect(try AuthoringTests.part(first, chart).contains("$C$2:$C$4"))
  }

  @Test func preserveCategoryLineEndings() throws {
    let input = try example()
    let label = "A\rB\nC"
    let added = try change(input, .insertRow(3, [.text(label), .number(1), .number(4)]))
    #expect(try AuthoringParts(added).xml(chart).all("c:v")[1].text == label)
    #expect(try AuthoringTests.part(added, chart).contains("A&#13;B"))
  }

  @Test func anchorWithinOneCell() throws {
    let converted = try modify(example(), drawing, "oneCellAnchor", "twoCellAnchor")
    let anchor =
      "<xdr:to><xdr:col>0</xdr:col><xdr:colOff>400</xdr:colOff><xdr:row>5</xdr:row><xdr:rowOff>600</xdr:rowOff></xdr:to>"
    let small = try modify(converted, drawing, #"<xdr:ext cx="6200000" cy="3487500"/>"#, anchor)
    let moved = try change(small, .insertRow(3, [.text("Q"), .number(1), .number(2)]))
    #expect(
      try AuthoringTests.part(moved, drawing).contains(
        anchor.replacingOccurrences(of: ">5<", with: ">6<")))
    let flat = try modify(small, drawing, ">600</xdr:rowOff>", ">0</xdr:rowOff>")
    #expect(throws: A.Failure.self) { try change(flat, .removeRow(2)) }
  }

  @Test func invalidChanges() throws {
    let data = try example()
    for edit in [
      A.GridEdit.removeColumn(1), .removeColumn(3),
      .insertRow(3, [.number(4), .number(1), .number(3)]),
      .insertRow(4, [.text("Test"), .number(1), .text("n/a")]),
    ] {
      #expect(throws: A.Failure.self) { try change(data, edit) }
    }
    for (path, source, replacement) in [
      (chart, "</c:pt>", "<c:extra/></c:pt>"),
      (chart, "$C$2:$C$3", "$C$2:$D$3"),
      (chart, "<c:pt idx=\"1\">", "<c:pt idx=\"9\">"),
      (chart, "</c:chartSpace>", "<c:externalData r:id=\"link\"/></c:chartSpace>"),
      (drawing, "<xdr:row>5", "<xdr:row>-1"),
      (
        "xl/drawings/_rels/drawing1.xml.rels", "../charts/chart1.xml",
        "https://example.invalid/chart.xml"
      ),
    ] {
      let bad = try modify(data, path, source, replacement)
      #expect(throws: (any Error).self) {
        try change(bad, .insertRow(3, [.text("C"), .number(10), .number(20)]))
      }
    }
  }
}
