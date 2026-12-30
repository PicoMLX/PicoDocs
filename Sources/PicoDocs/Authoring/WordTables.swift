import Foundation

extension Authoring {
  public struct WordTableStyle: Codable, Sendable {
    public var columnWeights: [Int]?
    public var banded, repeatHeader: Bool?
    public init(columnWeights: [Int]? = nil, banded: Bool? = nil, repeatHeader: Bool? = nil) {
      self.columnWeights = columnWeights
      self.banded = banded
      self.repeatHeader = repeatHeader
    }
    func validate(columns: Int) throws {
      if let weights = columnWeights {
        guard weights.count == columns, weights.allSatisfy({ (1...100).contains($0) }) else {
          throw Failure.invalid("Use one Word column weight from 1 to 100 per column")
        }
      }
    }
    func widths(_ count: Int) -> [Int] {
      let weights = columnWeights ?? Array(repeating: 1, count: count)
      let total = weights.reduce(0, +)
      var widths = weights.map { 9360 * $0 / total }
      widths[0] += 9360 - widths.reduce(0, +)
      return widths
    }
    func definition(_ t: Theme) -> String {
      let stripe =
        banded == false
        ? ""
        : #"<w:tblStylePr w:type="band1Horz"><w:tcPr><w:shd w:val="clear" w:fill="\#(t.tint)"/></w:tcPr></w:tblStylePr>"#
      return
        #"<w:style w:type="table" w:styleId="PicoReport"><w:name w:val="Pico report"/>\#(stripe)</w:style>"#
    }
    func opening(_ widths: [Int], _ t: Theme) -> String {
      let grid = widths.map { #"<w:gridCol w:w="\#($0)"/>"# }.joined()
      return
        #"<w:tbl><w:tblPr><w:tblStyle w:val="PicoReport"/><w:tblW w:w="9360" w:type="dxa"/><w:tblBorders><w:bottom w:val="single" w:sz="8" w:color="\#(t.accent)"/><w:insideH w:val="single" w:sz="4" w:color="\#(t.tint)"/></w:tblBorders><w:tblLayout w:type="fixed"/><w:tblCellMar><w:top w:w="90" w:type="dxa"/><w:left w:w="120" w:type="dxa"/><w:bottom w:w="40" w:type="dxa"/><w:right w:w="120" w:type="dxa"/></w:tblCellMar><w:tblLook w:val="\#(banded == false ? "0620" : "0420")" w:firstRow="1" w:noHBand="\#(banded == false ? 1:0)" w:noVBand="1"/></w:tblPr><w:tblGrid>\#(grid)</w:tblGrid>"#
    }
    func cell(_ width: Int, _ row: Int, _ t: Theme) -> String {
      let shading = row == 0 ? #"<w:shd w:val="clear" w:fill="\#(t.tint)"/>"# : ""
      return #"<w:tc><w:tcPr><w:tcW w:w="\#(width)" w:type="dxa"/>\#(shading)</w:tcPr>"#
    }
  }
}

extension AuthoringParts {
  mutating func changeRow(table: Int, row: Int, expected: [String], insert: [String]?) throws {
    let path = WordEditor.documentPath
    let xml = try xml(path)
    let index = try WordBlocks(xml)
    let tables = index.body.children.filter { $0.tag == "tbl" }
    guard table > 0, table <= tables.count else { throw Failure.invalid("Check Word table number") }
    let target = tables[table - 1]
    let rows = target.children.filter { $0.tag == "tr" }
    guard row > 0, row <= rows.count else { throw Failure.invalid("Check Word row number") }
    let source = rows[row - 1]
    let cells = source.children.filter { $0.tag == "tc" }
    guard !cells.isEmpty, cells.count <= 64,
      !target.contains([
        "bookmarkStart", "bookmarkEnd", "tblPrChange", "trPrChange", "tcPrChange", "cellIns",
        "cellDel", "cellMerge", "tblGridChange",
      ]),
      rows.allSatisfy({ $0.children.filter { $0.tag == "tc" }.count == cells.count }),
      let items = WordBlocks.cells(target, table: table), items.count == rows.count * cells.count
    else { throw Failure.unsupported("Edit a simple rectangular Word table") }
    let start = (row - 1) * cells.count
    let selected = items[start..<(start + cells.count)]
    guard expected.count == cells.count,
      zip(selected, expected).allSatisfy({ $0.target.text.utf8.elementsEqual($1.utf8) })
    else {
      throw Failure.stale("Refresh the Word row values")
    }
    guard let values = insert else {
      guard rows.count > 1 else { throw Failure.invalid("Retain at least one row") }
      return try patch(path, [.init(range: source.element.range, replacement: "")])
    }
    guard values.count == cells.count, rows.count < 10000 else {
      throw Failure.invalid("Check inserted row width and 10,000 row limit")
    }
    // Inherit only formatting. Never copy row or paragraph IDs, links or visible text.
    let reference = source.contains(["tblHeader"]) && row < rows.count ? rows[row] : source
    var out = "<w:tr>"
    func copy(_ node: WordNode?) -> String { node.map { xml.string($0.element.range) } ?? "" }
    for (cell, text) in zip(reference.children.filter({ $0.tag == "tc" }), values) {
      try Authoring.checkText(text)
      let p = cell.first("p")
      out += "<w:tc>" + copy(cell.first("tcPr")) + "<w:p>" + copy(p?.first("pPr"))
      out +=
        "<w:r>" + copy(p?.first("r")?.first("rPr")) + Authoring.wordText(text)
        + "</w:r></w:p></w:tc>"
    }
    let point = source.element.range.upperBound
    try patch(path, [.init(range: point..<point, replacement: out + "</w:tr>")])
  }
}
