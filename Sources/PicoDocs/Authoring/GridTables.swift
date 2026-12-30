import Foundation

/// One-based rectangular table/filter coordinates. An insertion just outside
/// an embedded range belongs to the surrounding sheet. At the edge of the
/// entire grid, appending extends the data instead.
struct GridRegion: Equatable {
  let columns, rows: ClosedRange<Int>
  static let unsupported = Authoring.Failure.unsupported(
    "Use rectangular tables with one header row and no totals, active criteria or calculated columns"
  )

  init(_ ref: String?, width: Int, height: Int) throws {
    guard let ref, ref.utf8.count <= 21 else { throw Self.unsupported }
    let ends = ref.components(separatedBy: ":")
    guard ends.count == 2, let a = SpreadsheetCellAddress(reference: ends[0]),
      let b = SpreadsheetCellAddress(reference: ends[1]),
      a.column <= b.column, b.column < width, a.row <= b.row, b.row <= height
    else { throw Self.unsupported }
    columns = (a.column + 1)...(b.column + 1)
    rows = Int(a.row)...Int(b.row)
  }

  private init(_ columns: ClosedRange<Int>, _ rows: ClosedRange<Int>) {
    self.columns = columns
    self.rows = rows
  }

  var ref: String {
    XLSXExporter.columnName(columns.lowerBound) + String(rows.lowerBound) + ":"
      + XLSXExporter.columnName(columns.upperBound) + String(rows.upperBound)
  }

  func moved(_ shift: GridShift, width: Int, height: Int) throws -> Self {
    let span = shift.rows ? rows : columns
    let extent = shift.rows ? height : width
    let start = span.lowerBound
    let end = span.upperBound
    let insert = shift.delta == 1
    let n = shift.index
    let result: ClosedRange<Int>
    if n < start || (insert && n == start && (shift.rows || start != 1 || end != extent)) {
      result = (start + shift.delta)...(end + shift.delta)
    } else if n <= end || (insert && n == end + 1 && end == extent) {
      guard insert || (span.count > 1 && (!shift.rows || n != start)) else {
        throw Authoring.Failure.invalid("Keep the header and at least one column")
      }
      result = start...(end + shift.delta)
    } else {
      result = span
    }
    return shift.rows ? Self(columns, result) : Self(result, rows)
  }
}

extension GridShift {
  typealias Splice = OOXMLSourceXML.Splice

  func sheetMetadata(_ xml: PartXML, width: Int, height: Int) throws -> [Splice] {
    let unsupported = Authoring.Failure.unsupported(
      "Use plain column widths, an unfiltered range and at most one frozen header")
    var changes: [Splice] = []
    if !xml.all("sheetViews").isEmpty || !xml.all("pane").isEmpty || !xml.all("sheetView").isEmpty {
      let views = try xml.one("sheetViews")
      let view = try xml.one("sheetView")
      guard views.body.contains(view.opening.lowerBound), view.attributes["topLeftCell"] == nil
      else {
        throw unsupported
      }
      if !xml.all("pane").isEmpty {
        let pane = try xml.one("pane")
        guard view.body.contains(pane.opening.lowerBound), pane.attributes["state"] == "frozen",
          pane.attributes["ySplit"] == "1", pane.attributes["xSplit"] == nil,
          pane.attributes["topLeftCell"] == "A2", !(rows && index == 1)
        else { throw unsupported }
      }
    }
    let selections = xml.all("selection")
    guard selections.count <= 4 else { throw unsupported }
    let selectedView = xml.all("sheetView").first
    for selection in selections {
      guard let view = selectedView, view.body.contains(selection.opening.lowerBound)
      else { throw unsupported }
      for key in ["activeCell", "sqref"] {
        guard let ref = selection.attributes[key] else { continue }
        guard ref.utf8.count <= 10, let cell = SpreadsheetCellAddress(reference: ref) else {
          throw unsupported
        }
        var col = cell.column + 1
        var row = Int(cell.row)
        let value = rows ? row : col
        if value > index || (value == index && delta > 0) {
          if rows { row += delta } else { col += delta }
          guard col <= 16384, row <= 1_048_576 else { throw unsupported }
          changes.append(
            try xml.attribute(key, XLSXExporter.columnName(col) + String(row), on: selection))
        }
      }
    }
    let filters = xml.all("autoFilter")
    guard filters.count <= 1 else { throw unsupported }
    for filter in filters {
      let region = try GridRegion(filter.attributes["ref"], width: width, height: height)
      let next = try region.moved(self, width: width, height: height)
      if next != region { changes.append(try xml.attribute("ref", next.ref, on: filter)) }
    }
    let columns = xml.all("col")
    if !columns.isEmpty || !xml.all("cols").isEmpty {
      let parent = try xml.one("cols")
      var last = 0
      for col in columns {
        guard parent.body.contains(col.opening.lowerBound),
          let a = col.attributes["min"].flatMap(Int.init),
          let b = col.attributes["max"].flatMap(Int.init),
          last < a, a <= b, b <= 16384
        else { throw unsupported }
        last = b
        guard !rows, index <= b else { continue }
        if delta < 0 && a == b && a == index {
          changes.append(
            .init(range: columns.count == 1 ? parent.range : col.range, replacement: ""))
          continue
        }
        if index < a || (index == a && delta == 1) {
          changes.append(try xml.attribute("min", String(a + delta), on: col))
        }
        guard b + delta <= 16384 else { throw unsupported }
        changes.append(try xml.attribute("max", String(b + delta), on: col))
      }
    }
    return changes
  }

  func updateTables(
    _ paths: [String], parts: inout AuthoringParts, width: Int, height: Int,
    values: [Authoring.Cell], source: PartXML, shared: [String: String]
  ) throws -> (headers: [Int: Int], regions: [GridRegion]) {
    guard !paths.isEmpty else { return ([:], []) }
    // Elements are in closing order. Collect a single literal per header
    // candidate without repeatedly scanning the sheet for each column.
    var labels = shared
    var text: [PartXML.Element] = []
    for e in source.elements {
      if e.name == "t" { text.append(e) }
      if e.name == "c" {
        if e.attributes["t"] == "inlineStr", let ref = e.attributes["r"],
          text.count == 1, let item = text.first, e.body.contains(item.opening.lowerBound)
        {
          labels[ref] = SpreadsheetMLText.decode(item.text)
        }
        text.removeAll(keepingCapacity: true)
      }
    }
    var headerStyles: [Int: Int] = [:]
    let unsupported = GridRegion.unsupported
    var regions: [GridRegion] = []
    for path in paths {
      try Task.checkCancellation()
      let xml = try parts.xml(path)
      let tags: Set<String> = [
        "table", "autoFilter", "tableColumns", "tableColumn", "tableStyleInfo",
        "calculatedColumnFormula",
      ]
      guard
        xml.elements.allSatisfy({
          $0.namespace == GridParts.main && tags.contains($0.qualifiedName)
        })
      else { throw unsupported }
      let table = try xml.one("table")
      let list = try xml.one("tableColumns")
      let columns = xml.all("tableColumn")
      let filters = xml.all("autoFilter")
      let range = try GridRegion(table.attributes["ref"], width: width, height: height)
      guard range.rows.count >= 2,
        !regions.contains(where: {
          $0.rows.overlaps(range.rows) && $0.columns.overlaps(range.columns)
        }),
        (table.attributes["headerRowCount"] ?? "1") == "1",
        (table.attributes["totalsRowCount"] ?? "0") == "0",
        !["1", "true"].contains(table.attributes["totalsRowShown"] ?? "0"),
        (table.attributes["tableType"] ?? "worksheet") == "worksheet",
        table.attributes["connectionId"] == nil, filters.count <= 1,
        table.body.contains(list.opening.lowerBound),
        columns.count == range.columns.count, list.attributes["count"] == String(columns.count)
      else { throw unsupported }
      regions.append(range)
      let next = try range.moved(self, width: width, height: height)
      guard next.rows.count >= 2 else {
        throw Authoring.Failure.invalid("Keep at least one data row in each table")
      }
      var ids = Set<UInt32>()
      var names = Set<String>()
      for (position, col) in columns.enumerated() {
        let address =
          XLSXExporter.columnName(range.columns.lowerBound + position)
          + String(range.rows.lowerBound)
        guard list.body.contains(col.opening.lowerBound),
          let id = col.attributes["id"].flatMap(UInt32.init), id > 0, ids.insert(id).inserted,
          let name = col.attributes["name"], !name.isEmpty,
          let label = labels[address], label == SpreadsheetMLText.decode(name),
          label.utf16.count <= 255, names.insert(label.lowercased()).inserted,
          col.attributes["totalsRowFunction"] == nil, col.attributes["queryTableFieldId"] == nil
        else { throw unsupported }
      }
      var changes: [Splice] = []
      for element in [table] + filters {
        guard element.attributes["ref"] == table.attributes["ref"] else { throw unsupported }
        if next != range { changes.append(try xml.attribute("ref", next.ref, on: element)) }
      }
      if next.columns.count != columns.count {
        let offset = index - range.columns.lowerBound
        changes.append(try xml.attribute("count", String(next.columns.count), on: list))
        if delta == 1 {
          guard let name = values[range.rows.lowerBound - 1].label,
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf16.count <= 255,
            !names.contains(name.lowercased())
          else {
            throw Authoring.Failure.invalid("Insert a distinct table header of 1–255 UTF-16 units")
          }
          headerStyles[range.rows.lowerBound] = range.columns.lowerBound
          var id: UInt32 = 1
          while ids.contains(id) { id += 1 }
          let point =
            offset < columns.count ? columns[offset].range.lowerBound : list.body.upperBound
          let tag = #"<tableColumn id="\#(id)" name="\#(SpreadsheetMLText.attribute(name))"/>"#
          changes.append(.init(range: point..<point, replacement: tag))
        } else {
          changes.append(.init(range: columns[offset].range, replacement: ""))
        }
      }
      if !changes.isEmpty { try parts.patch(path, changes) }
    }
    return (headerStyles, regions)
  }
}
