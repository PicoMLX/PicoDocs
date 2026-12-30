import Foundation

/// Structural edits change both the source range and the number of points.
/// A chart can reference a worksheet other than its drawing's owner.
struct GridChart {
  static let namespace = "http://schemas.openxmlformats.org/drawingml/2006/chart"
  private static let invalid = Authoring.Failure.unsupported(
    "Use ordinary category/value series with complete vertical text and numeric caches")
  private typealias Element = PartXML.Element
  private typealias Splice = OOXMLSourceXML.Splice

  let book: Authoring.Workbook
  let shift: GridShift
  private var remaining = 100_000
  private var byteBudget = 16 << 20

  init(book: Authoring.Workbook, shift: GridShift) {
    self.book = book
    self.shift = shift
  }

  mutating func update(_ path: String, in parts: inout AuthoringParts) throws {
    let invalid = Self.invalid
    guard let data = parts.files[path] else { throw invalid }
    let xml = try PartXML(data, textElements: ["f", "v"])
    let series = xml.elements.filter { $0.name == "ser" }
    guard (1...32).contains(series.count), xml.elements.last?.name == "chartSpace",
      xml.elements.last?.namespace == Self.namespace,
      !xml.elements.contains(where: {
        [
          "externalData", "pivotSource", "multiLvlStrRef", "numLit", "strLit", "extLst",
          "dPt", "dLbl", "errBars", "AlternateContent",
        ].contains($0.name)
      })
    else { throw invalid }

    var edits: [Splice] = []
    var formulas = 0
    var indices = Set<UInt32>()
    var orders = Set<UInt32>()
    for item in series {
      try Task.checkCancellation()
      let index = try xml.one(item.qualified("idx"), in: item)
      let order = try xml.one(item.qualified("order"), in: item)
      guard item.namespace == Self.namespace,
        let id = index.attributes["val"].flatMap(UInt32.init), indices.insert(id).inserted,
        let position = order.attributes["val"].flatMap(UInt32.init),
        orders.insert(position).inserted
      else { throw invalid }
      let titles = xml.all(item.qualified("tx"), in: item)
      guard titles.count <= 1 else { throw invalid }
      if let title = titles.first, !xml.all(title.qualified("strRef"), in: title).isEmpty {
        _ = try rewrite(title, kind: "str", xml: xml, edits: &edits, heading: true)
        formulas += 1
      }
      let category = try xml.one(item.qualified("cat"), in: item)
      let values = try xml.one(item.qualified("val"), in: item)
      let labels = try rewrite(category, kind: "str", xml: xml, edits: &edits)
      let numbers = try rewrite(values, kind: "num", xml: xml, edits: &edits)
      guard labels == numbers else {
        throw Authoring.Failure.unsupported(
          "Chart categories and values must cover the same rows before and after the edit")
      }
      formulas += 2
    }
    guard xml.elements.filter({ $0.name == "f" }).count == formulas else { throw invalid }
    if !edits.isEmpty { try parts.patch(path, edits) }
  }

  private struct Span: Equatable {
    let sheet: Int
    let original, updated: ClosedRange<Int>
  }

  private mutating func rewrite(
    _ parent: Element, kind: String, xml: PartXML,
    edits: inout [Splice], heading: Bool = false
  ) throws -> Span {
    let invalid = Self.invalid
    let ref = try xml.one(parent.qualified(kind + "Ref"), in: parent)
    let formula = try xml.one(ref.qualified("f"), in: ref)
    let cache = try xml.one(ref.qualified(kind + "Cache"), in: ref)
    let count = try xml.one(cache.qualified("ptCount"), in: cache)
    let points = xml.all(cache.qualified("pt"), in: cache)
    let values = xml.all(cache.qualified("v"), in: cache)
    // Replacing contiguous points must never discard point-specific formatting.
    let members = xml.elements.filter { cache.body.contains($0.opening.lowerBound) }
    let formats = xml.all(cache.qualified("formatCode"), in: cache)
    guard formats.count <= 1, members.count == 1 + formats.count + 2 * points.count,
      cache.qualifiedName.utf8.count <= 128,
      [parent, ref, formula, cache, count].allSatisfy({ $0.namespace == Self.namespace }),
      points.count == values.count, count.attributes["val"] == String(points.count),
      let firstPoint = points.first, let lastPoint = points.last,
      count.range.upperBound <= firstPoint.range.lowerBound,
      formats.allSatisfy({ $0.range.upperBound <= count.range.lowerBound }),
      formula.text.utf8.count <= 512, let bang = formula.text.lastIndex(of: "!")
    else { throw invalid }
    let prefix = String(formula.text[...bang])
    var name = String(prefix.dropLast())
    if name.first == "'", name.last == "'" {
      name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
    }
    let refs = formula.text[formula.text.index(after: bang)...].components(separatedBy: ":")
    guard let s = book.sheets.firstIndex(where: { $0.name.lowercased() == name.lowercased() }),
      refs.count == (heading ? 1 : 2),
      let a = SpreadsheetCellAddress(reference: refs[0].replacingOccurrences(of: "$", with: "")),
      let b = SpreadsheetCellAddress(
        reference: refs[refs.count - 1].replacingOccurrences(of: "$", with: "")),
      a.column == b.column, a.row <= b.row, points.count == Int(b.row - a.row) + 1
    else { throw invalid }
    let source = book.sheets[s].rows
    var col = a.column + 1
    var start = Int(a.row)
    var end = Int(b.row)
    func cell(_ spelling: String, _ row: Int) -> String {
      let fixedColumn = spelling.first == "$"
      let fixedRow = spelling.dropFirst().contains("$")
      return (fixedColumn ? "$" : "") + XLSXExporter.columnName(col) + (fixedRow ? "$" : "")
        + String(row)
    }
    guard refs[0] == cell(refs[0], start), heading || refs[1] == cell(refs[1], end) else {
      throw invalid
    }
    let original = start...end
    if shift.sheet == s {
      let n = shift.index
      if shift.rows {
        let oldHeight = shift.oldHeight
        guard end <= oldHeight else { throw invalid }
        if shift.delta > 0 {
          // Extend a full data series at either edge, keeping its header out.
          let fullData =
            !heading
            && ((start == 2 && end == oldHeight)
              || shift.tables.contains {
                $0.columns.contains(col) && $0.rows.lowerBound + 1 == start
                  && $0.rows.upperBound == end
              })
          if n < start || (n == start && !fullData) {
            start += 1
            end += 1
          } else if !heading && (n <= end || (end == oldHeight && n == end + 1)) {
            end += 1
          }
        } else if n < start {
          start -= 1
          end -= 1
        } else if n <= end {
          guard start < end else { throw Authoring.Failure.invalid("Keep a chart data point") }
          end -= 1
        }
      } else if n <= col {
        guard n != col || shift.delta > 0 else {
          throw Authoring.Failure.invalid("Keep the chart's label and value columns")
        }
        col += shift.delta
      }
    }
    guard end <= source.count, col <= 16_384 else { throw invalid }
    let next = prefix + cell(refs[0], start) + (heading ? "" : ":" + cell(refs[1], end))
    if next != formula.text {
      edits.append(.init(range: formula.body, replacement: OOXMLPackageWriter.escape(next)))
    }
    let size = end - start + 1
    remaining -= size
    guard remaining >= 0 else { throw Authoring.Failure.limit("Too many chart points") }
    for (i, pt) in points.enumerated() {
      guard pt.attributes.count == 1, pt.attributes["idx"] == String(i),
        pt.body.contains(values[i].opening.lowerBound), pt.namespace == Self.namespace,
        values[i].namespace == Self.namespace, values[i].attributes.isEmpty
      else { throw invalid }
    }
    let pt = cache.qualified("pt")
    let v = cache.qualified("v")
    var changed = size != points.count
    var replacement = ""
    for (i, r) in (start...end).enumerated() {
      guard col <= source[r - 1].count else { throw invalid }
      let cell = source[r - 1][col - 1]
      let value: String
      if kind == "str" {
        guard let label = cell.label, label.utf8.count <= 4096 else { throw invalid }
        value = label
        if !changed { changed = !values[i].text.utf8.elementsEqual(label.utf8) }
      } else {
        guard let n = cell.numeric, n.isFinite else { throw invalid }
        value = String(n)
        if !changed { changed = Double(values[i].text) != n }
      }
      let point =
        #"<\#(pt) idx="\#(i)"><\#(v)>\#(OOXMLPackageWriter.escape(value))</\#(v)></\#(pt)>"#
      byteBudget -= point.utf8.count
      guard byteBudget >= 0 else { throw Authoring.Failure.limit("Chart caches exceed 16 MiB") }
      replacement += point
    }
    if changed {
      edits.append(try xml.attribute("val", String(size), on: count))
      edits.append(
        .init(
          range: firstPoint.range.lowerBound..<lastPoint.range.upperBound,
          replacement: replacement))
    }
    return Span(sheet: s, original: original, updated: start...end)
  }
}
