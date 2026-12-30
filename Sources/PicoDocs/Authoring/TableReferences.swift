import Foundation

/// Resolve names against the current table definitions, not a text substitution
/// in the formula. Addresses here use the formula evaluator's zero-based grid.
struct TableReferences {
  typealias Address = LocalFormula.Address
  struct Table {
    let sheet: Int
    let rows, columns: ClosedRange<Int>
    let fields: [String: Int]
    func contains(_ a: Address) -> Bool {
      sheet == a.sheet && rows.contains(a.row) && columns.contains(a.column)
    }
  }
  private var tables: [String: Table] = [:]
  private static let invalid = Authoring.Failure.unsupported(
    "Use uniquely named tables with ordinary headers and one or more data rows")
  init() {}

  private mutating func add(
    _ name: String, sheet: Int, rows: ClosedRange<Int>, first: Int, labels: [String]
  ) throws {
    guard !labels.isEmpty, !name.isEmpty, name.utf16.count <= 255,
      tables[name.lowercased()] == nil
    else { throw Self.invalid }
    var fields = [String: Int]()
    for (offset, label) in labels.enumerated() {
      guard !label.isEmpty, label.utf16.count <= 255,
        fields.updateValue(first + offset, forKey: label.lowercased()) == nil
      else { throw Self.invalid }
    }
    let columns = first...(first + labels.count - 1)
    guard
      !tables.values.contains(where: {
        $0.sheet == sheet && $0.rows.overlaps(rows) && $0.columns.overlaps(columns)
      })
    else { throw Self.invalid }
    tables[name.lowercased()] = Table(sheet: sheet, rows: rows, columns: columns, fields: fields)
  }

  init(_ book: Authoring.Workbook) throws {
    for (index, sheet) in book.sheets.enumerated() where sheet.table == true {
      guard let row = sheet.rows.first, sheet.rows.count >= 2 else { throw Self.invalid }
      let labels = row.compactMap(\.label)
      guard labels.count == row.count else { throw Self.invalid }
      try add(
        "Table\(index+1)", sheet: index, rows: 1...(sheet.rows.count - 1), first: 0, labels: labels)
    }
  }

  init(_ parts: AuthoringParts, package: SpreadsheetPackage) throws {
    var links = try GridParts(parts, package: package)
    var templates: [(Address, String)] = []
    for (s, sheet) in package.sheets.enumerated() {
      try Task.checkCancellation()
      let path = sheet.partPath
      try links.visit(path, xml: parts.xml(path), package: package, parts: parts)
      for file in links.tables[path] ?? [] {
        guard let data = parts.files[file] else { throw Self.invalid }
        let xml = try PartXML(data, textElements: ["calculatedColumnFormula"])
        let table = try xml.one("table")
        let list = try xml.one("tableColumns", in: table)
        let cols = xml.all("tableColumn", in: list)
        let area = try GridRegion(table.attributes["ref"], width: 16384, height: 100_000)
        guard let name = table.attributes["displayName"], table.namespace == GridParts.main,
          table.attributes["name"] ?? name == name, area.rows.count > 1,
          (table.attributes["headerRowCount"] ?? "1") == "1",
          (table.attributes["totalsRowCount"] ?? "0") == "0",
          cols.count == area.columns.count, list.attributes["count"] == String(cols.count)
        else { throw Self.invalid }
        let labels = cols.compactMap { $0.attributes["name"].map(SpreadsheetMLText.decode) }
        guard labels.count == cols.count else { throw Self.invalid }
        try add(
          name, sheet: s, rows: area.rows.lowerBound...(area.rows.upperBound - 1),
          first: area.columns.lowerBound - 1, labels: labels)
        var formula: PartXML.Element?
        for e in xml.elements {
          if e.name == "calculatedColumnFormula" {
            guard formula == nil, e.attributes.isEmpty, e.text.utf8.count <= 2048 else {
              throw Self.invalid
            }
            formula = e
          }
          if e.name == "tableColumn", let item = formula {
            guard e.body.contains(item.opening.lowerBound), let field = e.attributes["name"],
              let col = tables[name.lowercased()]?.fields[
                SpreadsheetMLText.decode(field).lowercased()],
              templates.count < 4096
            else { throw Self.invalid }
            templates.append((Address(sheet: s, row: area.rows.lowerBound, column: col), item.text))
            formula = nil
          }
        }
        guard formula == nil else { throw Self.invalid }
      }
    }
    try links.check()
    // Templates apply to future rows too. Reject A1 sources in this metadata
    // since translating the stored cells alone would leave a stale template.
    for (address, formula) in templates {
      var parser = try LocalFormula(
        formula, at: address, names: [:], calculating: false, tables: self, tableOnly: true
      ) { _, _ in nil }
      _ = try parser.run()
    }
  }

  func resolve(_ name: String, field: String, row: Bool, at origin: Address) throws -> (
    Address, Address?
  ) {
    let table =
      name.isEmpty ? tables.values.first(where: { $0.contains(origin) }) : tables[name.lowercased()]
    guard let table, let column = table.fields[field.lowercased()] else {
      throw Authoring.Failure.invalid("Check table and column names at \(origin.a1)")
    }
    if row {
      guard table.sheet == origin.sheet, table.rows.contains(origin.row) else {
        throw Authoring.Failure.invalid("Current-row reference outside table rows at \(origin.a1)")
      }
      return (Address(sheet: table.sheet, row: origin.row, column: column), nil)
    }
    return (
      Address(sheet: table.sheet, row: table.rows.lowerBound, column: column),
      Address(sheet: table.sheet, row: table.rows.upperBound, column: column)
    )
  }
}
