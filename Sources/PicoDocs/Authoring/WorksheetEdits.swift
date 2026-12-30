import Foundation
import ZIPFoundation

struct GridShift {
  let sheet, index, delta: Int
  let rows: Bool
  let oldHeight: Int
  var tables: [GridRegion] = []
}

extension XLSXCellEditor {
  /// Change rows and columns in an existing workbook.
  /// Preserve original cell XML and styles. Reject reference-bearing features
  /// instead of guessing how Excel would translate their ranges.
  public func applying(_ edit: Authoring.GridEdit, sheet name: String, to data: Data) throws -> Data
  {
    let unsupported = Authoring.Failure.unsupported(
      "Grid changes require an unprotected workbook without merged cells or unsupported drawings"
    )
    var parts = try AuthoringParts(data)
    let package = try SpreadsheetPackage(
      archive: Archive(data: data, accessMode: .read, pathEncoding: nil))
    let matches = package.sheets.filter { $0.name == name }
    guard matches.count == 1, let part = matches.first?.partPath else {
      throw EditError.unknownWorksheet
    }
    let workbook = try parts.xml(package.workbookPath)
    guard !package.isSigned, package.sheets.count <= 64,
      Set(package.sheets.map(\.partPath)).count == package.sheets.count,
      !workbook.elements.contains(where: {
        (["definedNames", "workbookProtection"].contains($0.name)
          && (!$0.body.isEmpty || !$0.attributes.isEmpty))
          || ["externalReferences", "pivotCaches", "extLst"].contains($0.name)
      }),
      workbook.elements.filter({ $0.name == "sheet" }).count == package.sheets.count
    else { throw unsupported }

    var strings = try GridStrings(package, parts: parts)
    var linked = try GridParts(parts, package: package)
    var formulas = false
    for sheet in package.sheets where sheet.partPath != part {
      let other = try parts.xml(sheet.partPath)
      _ = try strings.scan(other)
      try linked.visit(sheet.partPath, xml: other, package: package, parts: parts)
      formulas = formulas || !other.all("f").isEmpty
      guard
        !other.elements.contains(where: {
          [
            "formula", "formula1", "formula2", "hyperlink", "extLst",
            "dataConsolidate", "dataRefs", "dataRef",
          ].contains($0.name)
        })
      else { throw unsupported }
    }
    let xml = try parts.xml(part)
    try linked.visit(part, xml: xml, package: package, parts: parts)
    try linked.check()
    let shared = try strings.scan(xml, collect: true)
    let allowed: Set<String> = [
      "drawing", "tableParts", "tablePart", "cols", "col", "sheetViews", "sheetView", "pane",
      "autoFilter", "selection", "sheetPr", "pageSetUpPr", "outlinePr",
      "worksheet", "f", "sheetData", "row", "c", "v", "is", "t", "r", "rPr", "b", "i", "u", "color",
      "rFont", "sz", "family", "charset", "scheme", "pageMargins", "sheetFormatPr", "dimension",
    ]
    guard
      xml.elements.allSatisfy({
        allowed.contains($0.qualifiedName) && ($0.name != "f" || $0.attributes.isEmpty)
          && $0.namespace == "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
      })
    else { throw unsupported }
    guard
      xml.all("sheetPr").allSatisfy({
        $0.attributes["syncRef"] == nil && $0.attributes["filterMode"] == nil
      })
    else { throw unsupported }
    let grid = try WorksheetIndex(xml)
    let width = grid.width
    var rowChange = false
    var insert = false
    var index = 0
    var values: [Authoring.Cell] = []
    switch edit {
    case .insertColumn(let n, let column):
      index = n
      insert = true
      values = column
    case .insertRow(let n, let row):
      index = n
      insert = true
      rowChange = true
      values = row
    case .removeRow(let n):
      index = n
      rowChange = true
    case .removeColumn(let n): index = n
    }
    let extent = rowChange ? grid.height : width
    guard index >= 1, index <= extent + (insert ? 1 : 0),
      insert ? values.count == (rowChange ? width : grid.height) : extent > 1
    else {
      throw Authoring.Failure.invalid("Check one-based row or column and number of inserted values")
    }
    let delta = insert ? 1 : -1
    let newWidth = width + (rowChange ? 0 : delta)
    let newHeight = grid.height + (rowChange ? delta : 0)
    guard newHeight <= 100_000 else { throw Authoring.Failure.limit("Use at most 100,000 rows") }
    try XLSXExporter.validateDimensions(rows: newHeight, columns: newWidth)
    guard let sheet = package.sheets.firstIndex(where: { $0.partPath == part }) else {
      throw unsupported
    }
    var shift = GridShift(
      sheet: sheet, index: index, delta: delta, rows: rowChange, oldHeight: grid.height)
    var changes = try shift.sheetMetadata(xml, width: width, height: grid.height)
    let tables = try shift.updateTables(
      linked.tables[part] ?? [], parts: &parts, width: width,
      height: grid.height, values: values, source: xml, shared: shared)
    shift.tables = tables.regions
    if let drawing = linked.drawings[part] {
      try shift.moveChartAnchors(drawing, parts: &parts)
    }
    let adjacentRow = min(index, grid.height)
    let rowTables = tables.regions.filter {
      rowChange && index > $0.rows.lowerBound && $0.rows.contains(adjacentRow)
    }
    let adjacent = Dictionary(
      uniqueKeysWithValues: (grid.rows[adjacentRow]?.cells ?? []).map { ($0.column, $0.element) })
    var firstRow = newHeight
    var firstColumn = newWidth
    var lastRow = 0
    var lastColumn = 0
    func include(_ row: Int, _ column: Int) {
      firstRow = min(firstRow, row)
      firstColumn = min(firstColumn, column)
      lastRow = max(lastRow, row)
      lastColumn = max(lastColumn, column)
    }
    var budget = 8_000_000
    func literal(_ cell: Authoring.Cell, _ column: Int, _ row: Int) throws -> String {
      switch cell {
      case .empty: return ""
      case .text, .number(_, nil), .boolean: break
      default: throw Authoring.Failure.invalid("Insert plain text, Boolean or numeric values")
      }
      include(row, column)
      var fragment = try cell.xml(
        XLSXExporter.columnName(column) + String(row), header: false, includeStyle: false)
      // Inherit only the style ID, never a neighboring formula or value.
      var template: PartXML.Element?
      if let sourceColumn = tables.headers[row] {
        template = grid.rows[row]?.cells.first { $0.column == sourceColumn }?.element
      } else if let next = adjacent[column],
        rowTables.contains(where: { $0.columns.contains(column) })
      {
        switch (cell, next.attributes["t"] ?? "n") {
        case (.number, "n"), (.text, "inlineStr"), (.text, "s"), (.boolean, "b"): template = next
        default: break
        }
      }
      if let style = template?.attributes["s"].flatMap(UInt32.init) {
        fragment = "<c s=\"\(style)\"" + fragment.dropFirst(2)
      }
      budget -= fragment.utf8.count
      guard budget >= 0 else { throw Authoring.Failure.limit("Inserted values exceed 8 MB") }
      return fragment
    }
    func insertRows(_ fragment: String, at point: Int) {
      if grid.body.selfClosing {
        let end = grid.body.opening.upperBound
        changes.append(.init(range: (end - 2)..<end, replacement: ">\(fragment)</sheetData>"))
      } else {
        changes.append(.init(range: point..<point, replacement: fragment))
      }
    }
    if rowChange && insert {
      lastRow = index
      let point = grid.insertionPoint(before: index)
      let content = try values.enumerated().map { try literal($0.element, $0.offset + 1, index) }
        .joined()
      var height = ""
      if !rowTables.isEmpty,
        let h = grid.rows[adjacentRow]?.element.attributes["ht"].flatMap(Double.init),
        h > 0, h <= 409
      {
        height = " ht=\"\(h)\" customHeight=\"1\""
      }
      insertRows("<row r=\"\(index)\"\(height)>\(content)</row>", at: point)
    }
    var missing = ""
    func flush(before point: Int) {
      if !missing.isEmpty {
        insertRows(missing, at: point)
        missing = ""
      }
    }
    for r in 1...grid.height {
      try Task.checkCancellation()
      let inserted = !rowChange && insert ? try literal(values[r - 1], index, r) : ""
      guard let stored = grid.rows[r] else {
        if !inserted.isEmpty { missing += "<row r=\"\(r)\">\(inserted)</row>" }
        continue
      }
      let row = stored.element
      flush(before: row.range.lowerBound)
      let removeRow = rowChange && !insert && r == index
      if !removeRow, row.attributes["spans"] != nil {
        changes.append(try xml.attribute("spans", "1:\(newWidth)", on: row))
      }
      let updatedRow = r + (rowChange && r >= index ? delta : 0)
      if !removeRow { lastRow = max(lastRow, updatedRow) }
      if removeRow {
        changes.append(.init(range: row.range, replacement: ""))
      } else if updatedRow != r {
        changes.append(try xml.attribute("r", String(updatedRow), on: row))
      }
      if !inserted.isEmpty {
        if row.selfClosing {
          let end = row.opening.upperBound
          changes.append(.init(range: (end - 2)..<end, replacement: ">\(inserted)</row>"))
        } else {
          let point =
            stored.cells.first { $0.column >= index }?.element.range.lowerBound
            ?? row.body.upperBound
          changes.append(.init(range: point..<point, replacement: inserted))
        }
      }
      for (c, cell) in stored.cells {
        if removeRow {
          strings.removed(cell)
          continue
        }
        if !rowChange && !insert && c == index {
          strings.removed(cell)
          changes.append(.init(range: cell.range, replacement: ""))
          continue
        }
        let updatedColumn = c + (!rowChange && c >= index ? delta : 0)
        include(updatedRow, updatedColumn)
        if updatedRow != r || updatedColumn != c {
          let address = XLSXExporter.columnName(updatedColumn) + String(updatedRow)
          changes.append(try xml.attribute("r", address, on: cell))
        }
      }
    }
    flush(before: grid.body.body.upperBound)
    let ref =
      XLSXExporter.columnName(firstColumn) + String(firstRow) + ":"
      + XLSXExporter.columnName(newWidth) + String(newHeight)
    if let dimension = grid.dimension {
      changes.append(try xml.attribute("ref", ref, on: dimension))
    } else if lastColumn < newWidth || lastRow < newHeight {
      // The next edit must be able to recover bounds even if the last cell disappeared.
      let worksheet = try xml.one("worksheet")
      let properties = xml.all("sheetPr")
      let point = properties.first?.range.upperBound ?? worksheet.opening.upperBound
      guard properties.count <= 1, point <= grid.body.opening.lowerBound else { throw unsupported }
      changes.append(.init(range: point..<point, replacement: "<dimension ref=\"\(ref)\"/>"))
    }
    try parts.patch(part, changes)
    try strings.finish(&parts)
    let output = try parts.data()
    guard
      formulas || !linked.drawings.isEmpty || !xml.all("f").isEmpty
        || !linked.tables.values.allSatisfy({ $0.isEmpty })
    else { return output }
    return try Authoring.translateGrid(shift, in: output, shared: strings.items)
  }
}
