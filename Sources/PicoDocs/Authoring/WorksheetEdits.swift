import Foundation
import ZIPFoundation

struct GridShift {
  let sheet, index, delta: Int
  let rows: Bool
}

extension XLSXCellEditor {
  /// Change a dense rectangular grid in an existing workbook.
  /// Preserve original cell XML and styles. Reject reference-bearing features
  /// instead of guessing how Excel would translate their ranges.
  public func applying(_ edit: Authoring.GridEdit, sheet name: String, to data: Data) throws -> Data
  {
    let unsupported = Authoring.Failure.unsupported(
      "Grid changes require a dense, unprotected workbook without merged cells or unsupported drawings"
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
        ["definedNames", "workbookProtection", "externalReferences", "pivotCaches", "extLst"]
          .contains($0.name)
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
      "autoFilter",
      "worksheet", "f", "sheetData", "row", "c", "v", "is", "t", "r", "rPr", "b", "i", "u", "color",
      "rFont", "sz", "family", "charset", "scheme", "pageMargins", "sheetFormatPr", "dimension",
    ]
    guard
      xml.elements.allSatisfy({
        allowed.contains($0.qualifiedName) && ($0.name != "f" || $0.attributes.isEmpty)
          && $0.namespace == "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
      })
    else { throw unsupported }
    let body = try xml.one("sheetData")
    let rows = xml.all("row", in: body)
    let cells = xml.all("c", in: body)
    guard !rows.isEmpty, !cells.isEmpty, cells.count % rows.count == 0 else { throw unsupported }
    let width = cells.count / rows.count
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
    let extent = rowChange ? rows.count : width
    guard index >= 1, index <= extent + (insert ? 1 : 0),
      insert ? values.count == (rowChange ? width : rows.count) : extent > 1
    else {
      throw Authoring.Failure.invalid("Check one-based row or column and number of inserted values")
    }
    let delta = insert ? 1 : -1
    let newWidth = width + (rowChange ? 0 : delta)
    let newHeight = rows.count + (rowChange ? delta : 0)
    try XLSXExporter.validateDimensions(rows: newHeight, columns: newWidth)
    guard let sheet = package.sheets.firstIndex(where: { $0.partPath == part }) else {
      throw unsupported
    }
    let shift = GridShift(sheet: sheet, index: index, delta: delta, rows: rowChange)
    var changes = try shift.sheetMetadata(xml, width: width, height: rows.count)
    let tables = try shift.updateTables(
      linked.tables[part] ?? [], parts: &parts, width: width,
      height: rows.count, values: values, source: xml, shared: shared)
    if let drawing = linked.drawings[part] {
      try shift.moveChartAnchors(drawing, parts: &parts)
    }
    let adjacentRow = min(index, rows.count)
    let rowTables = tables.regions.filter {
      rowChange && index > $0.rows.lowerBound && $0.rows.contains(adjacentRow)
    }
    var budget = 8_000_000
    func literal(_ cell: Authoring.Cell, _ column: Int, _ row: Int) throws -> String {
      switch cell {
      case .text, .number(_, nil), .boolean: break
      default: throw Authoring.Failure.invalid("Insert plain text, Boolean or numeric values")
      }
      var fragment = try cell.xml(
        XLSXExporter.columnName(column) + String(row), header: false, includeStyle: false)
      // Inherit only the style ID, never a neighboring formula or value.
      var template: PartXML.Element?
      if let sourceColumn = tables.headers[row] {
        template = cells[(row - 1) * width + sourceColumn - 1]
      } else if rowTables.contains(where: { $0.columns.contains(column) }) {
        let next = cells[(adjacentRow - 1) * width + column - 1]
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
    if rowChange && insert {
      let point = index > rows.count ? body.body.upperBound : rows[index - 1].range.lowerBound
      let content = try values.enumerated().map { try literal($0.element, $0.offset + 1, index) }
        .joined()
      var height = ""
      if !rowTables.isEmpty, let h = rows[adjacentRow - 1].attributes["ht"].flatMap(Double.init),
        h > 0, h <= 409
      {
        height = " ht=\"\(h)\" customHeight=\"1\""
      }
      changes.append(
        .init(range: point..<point, replacement: "<row r=\"\(index)\"\(height)>\(content)</row>"))
    }
    for (offset, row) in rows.enumerated() {
      try Task.checkCancellation()
      let r = offset + 1
      let removeRow = rowChange && !insert && r == index
      guard row.attributes["r"] == String(r) else {
        throw unsupported
      }
      // Excel writes optional block-wide bounds. Keep them valid as cells move.
      if !removeRow, row.attributes["spans"] != nil {
        changes.append(try xml.attribute("spans", "1:\(newWidth)", on: row))
      }
      let updatedRow = r + (rowChange && r >= index ? delta : 0)
      if removeRow {
        changes.append(.init(range: row.range, replacement: ""))
      } else if updatedRow != r {
        changes.append(try xml.attribute("r", String(updatedRow), on: row))
      }
      if !rowChange && insert {
        let point =
          index > width ? row.body.upperBound : cells[offset * width + index - 1].range.lowerBound
        changes.append(
          .init(range: point..<point, replacement: try literal(values[offset], index, r)))
      }
      for c in 1...width {
        let cell = cells[offset * width + c - 1]
        guard row.body.contains(cell.opening.lowerBound),
          cell.attributes["r"] == XLSXExporter.columnName(c) + String(r),
          ["inlineStr", "s", "b", "n", "d"].contains(cell.attributes["t"] ?? "n")
        else { throw unsupported }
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
        if updatedRow != r || updatedColumn != c {
          let address = XLSXExporter.columnName(updatedColumn) + String(updatedRow)
          changes.append(try xml.attribute("r", address, on: cell))
        }
      }
    }
    for dimension in xml.all("dimension") {
      changes.append(
        try xml.attribute(
          "ref", "A1:" + XLSXExporter.columnName(newWidth) + String(newHeight), on: dimension))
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
