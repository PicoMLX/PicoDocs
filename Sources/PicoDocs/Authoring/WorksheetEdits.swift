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
      "Grid changes require a dense, unprotected workbook without drawings, shared strings, ranges or column metadata"
    )
    var parts = try AuthoringParts(data)
    let package = try SpreadsheetPackage(
      archive: Archive(data: data, accessMode: .read, pathEncoding: nil))
    let matches = package.sheets.filter { $0.name == name }
    guard matches.count == 1, let part = matches.first?.partPath else {
      throw EditError.unknownWorksheet
    }
    let workbook = try parts.xml(package.workbookPath)
    guard !package.isSigned, package.sharedStringsPath == nil, package.sheets.count <= 64,
      Set(package.sheets.map(\.partPath)).count == package.sheets.count,
      !workbook.elements.contains(where: {
        ["definedNames", "workbookProtection", "externalReferences", "pivotCaches", "extLst"]
          .contains($0.name)
      }),
      workbook.elements.filter({ $0.name == "sheet" }).count == package.sheets.count
    else { throw unsupported }

    // A chart, table or drawing can live anywhere in an OPC package. Reject
    // reference-bearing content types even in parts with nonstandard names.
    let contentTypes = try parts.xml("[Content_Types].xml")
    for declaration in contentTypes.elements
    where ["Default", "Override"].contains(declaration.name) {
      guard let type = declaration.attributes["ContentType"]?.lowercased(),
        ![
          "chart", "drawing", "table", "pivot", "externallink", "macroenabled",
          "vbaproject", "calcchain", "comments",
        ].contains(where: { type.contains($0) })
      else { throw unsupported }
    }
    // A simple workbook only needs the package and workbook relationship
    // parts. Reject worksheet relationships, even for relocated worksheets.
    let path = package.workbookPath as NSString
    let base = path.deletingLastPathComponent
    let workbookRels =
      (base.isEmpty ? "" : base + "/") + "_rels/" + path.lastPathComponent + ".rels"
    for path in parts.files.keys {
      guard !path.lowercased().hasSuffix(".bin") else { throw unsupported }
      guard path.lowercased().hasSuffix(".rels") else { continue }
      guard path == "_rels/.rels" || path == workbookRels else { throw unsupported }
      for link in try parts.xml(path).elements where link.name == "Relationship" {
        guard let type = link.attributes["Type"]?.split(separator: "/").last,
          [
            "officeDocument", "core-properties", "extended-properties", "custom-properties",
            "worksheet", "styles", "theme",
          ].contains(String(type))
        else { throw unsupported }
      }
    }
    var formulas = false
    for sheet in package.sheets where sheet.partPath != part {
      let other = try parts.xml(sheet.partPath)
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
    let allowed: Set<String> = [
      "worksheet", "f", "sheetData", "row", "c", "v", "is", "t", "r", "rPr", "b", "i", "u", "color",
      "rFont", "sz", "family", "charset", "scheme", "pageMargins", "sheetFormatPr", "dimension",
    ]
    guard
      xml.elements.allSatisfy({
        allowed.contains($0.qualifiedName)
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
    var budget = 8_000_000
    func literal(_ cell: Authoring.Cell, _ column: Int, _ row: Int) throws -> String {
      switch cell {
      case .text, .number(_, nil), .boolean: break
      default: throw Authoring.Failure.invalid("Insert plain text, Boolean or numeric values")
      }
      let fragment = try cell.xml(
        XLSXExporter.columnName(column) + String(row), header: false, includeStyle: false)
      budget -= fragment.utf8.count
      guard budget >= 0 else { throw Authoring.Failure.limit("Inserted values exceed 8 MB") }
      return fragment
    }
    var changes: [OOXMLSourceXML.Splice] = []
    if rowChange && insert {
      let point = index > rows.count ? body.body.upperBound : rows[index - 1].range.lowerBound
      let content = try values.enumerated().map { try literal($0.element, $0.offset + 1, index) }
        .joined()
      changes.append(
        .init(range: point..<point, replacement: "<row r=\"\(index)\">\(content)</row>"))
    }
    for (offset, row) in rows.enumerated() {
      try Task.checkCancellation()
      let r = offset + 1
      let removeRow = rowChange && !insert && r == index
      guard row.attributes["r"] == String(r), row.attributes["spans"] == nil else {
        throw unsupported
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
          ["inlineStr", "b", "n", "d"].contains(cell.attributes["t"] ?? "n")
        else { throw unsupported }
        if removeRow { continue }
        if !rowChange && !insert && c == index {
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
    let output = try parts.data()
    guard formulas || !xml.all("f").isEmpty else { return output }
    guard let sheet = package.sheets.firstIndex(where: { $0.partPath == part }) else {
      throw unsupported
    }
    return try Authoring.translateGrid(
      .init(sheet: sheet, index: index, delta: delta, rows: rowChange), in: output)
  }
}
