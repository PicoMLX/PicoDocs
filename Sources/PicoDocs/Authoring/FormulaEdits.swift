import Foundation
import ZIPFoundation

extension Authoring {
  public enum NumericCell: Codable, Sendable {
    case number(Double)
    case formula(String)
    fileprivate var cell: Cell {
      switch self {
      case .number(let n): .number(n)
      case .formula(let source): .calculated(source)
      }
    }
    fileprivate func matches(_ other: NumericCell) -> Bool {
      switch (self, other) {
      case (.number(let a), .number(let b)): a == b
      case (.formula(let a), .formula(let b)): a.utf8.elementsEqual(b.utf8)
      default: false
      }
    }
  }
  public struct FormulaTarget: Codable, Sendable {
    public let sheet, cell: String
    public let content: NumericCell
    public let cached: Double?
  }
  public struct FormulaEdit: Codable, Sendable {
    public var sheet, cell: String
    public var expected, value: NumericCell
    public init(sheet: String, cell: String, expected: NumericCell, value: NumericCell) {
      self.sheet = sheet
      self.cell = cell
      self.expected = expected
      self.value = value
    }
  }

  static func translateGrid(_ shift: GridShift, in data: Data, shared: [String]) throws -> Data {
    var doc = try FormulaDocument(data, shared: shared)
    return try doc.translate(shift)
  }

  static func worksheetTargets(in data: Data) throws -> ([FormulaTarget], [OfficeTarget]) {
    let doc = try FormulaDocument(data)
    return (doc.targets, try doc.textTargets())
  }

  static func replaceWorksheetText(
    sheet: String, cell: String, expected: String, text: String, in data: Data
  ) throws -> Data {
    let doc = try FormulaDocument(data)
    guard doc.permitsText else {
      throw Failure.unsupported("Use a literal workbook without charts or tables")
    }
    do {
      return try XLSXCellEditor().applyEdits(
        [
          .init(
            address: .init(sheetName: sheet, cell: cell), expected: .text(expected),
            replacement: .text(text))
        ], to: data)
    } catch XLSXCellEditor.EditError.staleValue {
      throw Failure.stale("Refresh the worksheet text target")
    } catch XLSXCellEditor.EditError.invalidReplacement {
      throw Failure.invalid("Use up to 32,767 UTF-16 units of cell text")
    }
  }

  public static func formulaTargets(in data: Data) throws -> [FormulaTarget] {
    try FormulaDocument(data).targets
  }

  /// Apply changes against one snapshot. Recalculate the entire supported numeric graph
  /// before touching the source package, including dependent charts.
  public static func editFormulas(_ changes: [FormulaEdit], in data: Data) throws -> Data {
    guard (1...256).contains(changes.count) else {
      throw Failure.invalid("Supply 1–256 formula edits")
    }
    var doc = try FormulaDocument(data)
    return try doc.apply(changes)
  }
}

private struct FormulaDocument {
  typealias A = Authoring
  typealias Failure = A.Failure
  typealias Address = LocalFormula.Address
  typealias Splice = OOXMLSourceXML.Splice
  private struct Location {
    let address: Address
    let body: Range<Int>
    let target: A.FormulaTarget
  }
  private var parts: AuthoringParts
  private let package: SpreadsheetPackage
  private var book = A.Workbook([])
  private var locations: [Location] = []
  private var charts: [String] = []
  private var hasTables = false
  private var uses1904 = false
  private var references = TableReferences()
  private var usesStructured = false
  // The literal editor cannot synchronize chart labels, table headers or dependent caches.
  var permitsText: Bool {
    !hasTables && charts.isEmpty
      && !locations.contains {
        if case .formula = $0.target.content { return true }
        return false
      }
  }

  func textTargets() throws -> [A.OfficeTarget] {
    guard permitsText else { return [] }
    var result: [A.OfficeTarget] = []
    var budget = 32 << 20
    var strings: XLSXCellEditor.StringTable?
    for (index, sheet) in package.sheets.enumerated() {
      try Task.checkCancellation()
      var addresses: [SpreadsheetCellAddress] = []
      for (row, cells) in book.sheets[index].rows.enumerated() {
        for (column, cell) in cells.enumerated() {
          if case .text = cell {
            addresses.append(.init(row: UInt(row + 1), column: column))
          }
        }
      }
      guard !addresses.isEmpty, let source = parts.files[sheet.partPath] else { continue }
      // The projection pass rejects protected sheets, merges and ranged formulas.
      let xml = try XLSXWorksheetSource(source, targets: Set(addresses))
      for address in addresses {
        guard let cell = xml.cells[address], !xml.blocked.contains(address) else { continue }
        do {
          let value = try XLSXCellEditor.resolveValue(
            cell, in: xml.bytes, package: package, strings: &strings)
          guard case .text(let text) = value else { continue }
          let cost = text.utf8.count + sheet.name.utf8.count + 128
          guard cost <= budget else { throw Failure.limit("Worksheet text targets exceed 32 MiB") }
          budget -= cost
          let label = XLSXExporter.columnName(address.column + 1) + String(address.row)
          result.append(.worksheetText(sheet: sheet.name, cell: label, expected: text))
        } catch XLSXCellEditor.EditError.unsupportedCell {
          continue
        }
      }
    }
    return result
  }

  var targets: [A.FormulaTarget] { locations.map(\.target) }
  private static let unsupported = Failure.unsupported(
    "Use ordinary unprotected XLSX numeric cells and local scalar formulas")
  private static let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

  init(_ data: Data, shared: [String]? = nil) throws {
    parts = try AuthoringParts(data)
    package = try SpreadsheetPackage(
      archive: Archive(data: data, accessMode: .read, pathEncoding: nil))
    let root = try parts.xml(package.workbookPath)
    uses1904 = root.all("workbookPr").contains {
      !["0","false"].contains($0.attributes["date1904"] ?? "0")
    }
    let sheets = package.sheets
    guard !package.isSigned, (1...64).contains(sheets.count),
      Set(sheets.map(\.partPath)).count == sheets.count,
      Set(sheets.map { $0.name.lowercased() }).count == sheets.count,
      root.elements.filter({ $0.name == "sheet" }).count == sheets.count,
      !root.elements.contains(where: {
        // openpyxl emits an empty workbookProtection even without locks.
        ($0.name == "workbookProtection" && (!$0.attributes.isEmpty || !$0.body.isEmpty))
          || ["externalReferences", "pivotCaches", "extLst"].contains($0.name)
      })
    else { throw Self.unsupported }
    var references = Set<String>()
    for declaration in try parts.xml(AuthoringParts.types).elements {
      guard let type = declaration.attributes["ContentType"]?.lowercased() else { continue }
      guard
        ![
          "calcchain", "macroenabled", "vbaproject", "externallink", "pivot", "chartsheet",
          "chartex",
        ].contains(where: { type.contains($0) })
      else { throw Self.unsupported }
      if type.hasSuffix("drawingml.chart+xml") || type.hasSuffix("spreadsheetml.table+xml") {
        guard let name = declaration.attributes["PartName"], name.hasPrefix("/") else {
          throw Self.unsupported
        }
        let path = String(name.dropFirst())
        guard references.insert(path).inserted, references.count <= 1024 else {
          throw Self.unsupported
        }
        if type.hasSuffix("spreadsheetml.table+xml") { hasTables = true }
        if type.hasSuffix("drawingml.chart+xml") {
          charts.append(path)
        } else {
          for e in try parts.xml(path).elements {
            if e.name == "totalsRowFormula" { throw Self.unsupported }
            if e.name == "calculatedColumnFormula" { usesStructured = true }
          }
        }
      }
    }
    guard charts.count <= 64, Set(charts).count == charts.count else { throw Self.unsupported }
    guard
      !parts.files.keys.contains(where: { path in
        let key = path.lowercased()
        return key == "xl/calcchain.xml"
          || ((key.hasPrefix("xl/charts/chart") || key.hasPrefix("xl/tables/table"))
            && key.hasSuffix(".xml") && !references.contains(path))
      })
    else { throw Self.unsupported }
    var budget = 1_000_000
    for (s, sheet) in sheets.enumerated() {
      guard let source = parts.files[sheet.partPath], source.count <= PartXML.defaultLimit else {
        throw Self.unsupported
      }
      let rows = try Self.read(
        source, s, sheet.name, &budget, &locations, shared: charts.isEmpty ? nil : shared)
      book.sheets.append(.init(sheet.name, rows: rows))
    }
    usesStructured =
      usesStructured
      || locations.contains {
        if case .formula(let source) = $0.target.content { return source.contains("[") }
        return false
      }
    if usesStructured { self.references = try TableReferences(parts, package: package) }
  }

  // Parse source addresses once, in physical order. Reserve the rectangular
  // projection before allocation so sparse cells cannot amplify a small ZIP.
  private static func read(
    _ data: Data, _ s: Int, _ name: String, _ budget: inout Int, _ locations: inout [Location],
    shared: [String]?
  ) throws -> [[A.Cell]] {
    let labels = shared != nil
    var entries: [(Address, A.Cell)] = []
    var found: [Location] = []
    var row = 0
    var column = -1
    var width = 0
    var address: Address?
    var value: String?
    var formula: String?
    var inlineLabel: String?
    var seen = false
    var nodes = 0
    try OOXMLSourceXML.scan(
      data, unsupported: unsupported, textElements: labels ? ["f", "v", "t"] : ["f", "v"]
    ) {
      e, ancestors, closing in
      let depth = ancestors.count
      if !closing {
        nodes += 1
        guard nodes <= 150000 else { throw Failure.limit("Too many worksheet nodes") }
        guard
          ![
            "sheetProtection", "mergeCells", "extLst", "dataConsolidate", "legacyDrawing",
            "oleObjects", "controls",
          ].contains(e.name)
        else { throw unsupported }
        if depth == 0 {
          guard e.qualifiedName == "worksheet", e.namespace == main else { throw unsupported }
        }
        if ["sheetData", "row", "c", "v", "f"].contains(e.name) {
          guard e.qualifiedName == e.name, e.namespace == main else { throw unsupported }
        }
        switch e.name {
        case "sheetData":
          guard depth == 1, !seen else { throw unsupported }
          seen = true
        case "row":
          guard depth == 2, ancestors.last?.name == "sheetData",
            let n = e.attributes["r"].flatMap(Int.init), n > row, n <= 100000
          else { throw unsupported }
          row = n
          column = -1
        case "c":
          guard depth == 3, ancestors.last?.name == "row", let label = e.attributes["r"],
            let pos = SpreadsheetCellAddress(reference: label), pos.row == UInt(row),
            pos.column > column,
            e.attributes["cm"] == nil, e.attributes["vm"] == nil
          else { throw unsupported }
          column = pos.column
          width = max(width, column + 1)
          address = Address(sheet: s, row: row - 1, column: column)
          value = nil
          formula = nil
          inlineLabel = nil
        case "f", "v":
          guard depth == 4, ancestors.last?.name == "c", e.attributes.isEmpty else {
            throw unsupported
          }
        default:
          if address != nil, depth == 4 {
            guard e.name == "is", ancestors.last?.attributes["t"] == "inlineStr" else {
              throw unsupported
            }
          }
          if ancestors.last?.name == "v" || ancestors.last?.name == "f" { throw unsupported }
        }
        return
      }
      if labels, e.name == "t", address != nil {
        guard depth == 5, ancestors.last?.name == "is", e.namespace == main, inlineLabel == nil
        else {
          throw Failure.unsupported("Use plain inline text labels in chart workbooks")
        }
        inlineLabel = SpreadsheetMLText.decode(e.text)
      }
      if e.name == "f" {
        guard value == nil, formula == nil, !e.text.isEmpty, e.text.utf8.count <= 2048 else {
          throw unsupported
        }
        formula = e.text
      }
      if e.name == "v" {
        guard value == nil else { throw unsupported }
        value = e.text
      }
      guard e.name == "c", let a = address else { return }
      address = nil
      let kind = e.attributes["t"] ?? "n"
      guard kind == "n" || formula == nil else { throw unsupported }
      let cell: A.Cell
      switch kind {
      case "s":
        cell = .text(try shared.map { try GridStrings.label(value, in: $0) } ?? "")
      case "inlineStr":
        guard !labels || inlineLabel != nil else { throw unsupported }
        cell = .text(inlineLabel ?? "")
      case "b":
        guard value == "0" || value == "1" else { throw unsupported }
        cell = .boolean(value == "1")
      case "n":
        let cache = value.flatMap(Double.init)
        if let value, !value.isEmpty, cache == nil { throw unsupported }
        let content: A.NumericCell
        if let formula {
          content = .formula(formula)
        } else if let cache, cache.isFinite {
          content = .number(cache)
        } else if value?.isEmpty != false {
          return
        } else {
          throw unsupported
        }
        guard cache?.isFinite != false else { throw unsupported }
        found.append(
          .init(
            address: a, body: e.body,
            target: .init(sheet: name, cell: a.a1, content: content, cached: cache)))
        cell = content.cell
      default: throw unsupported
      }
      entries.append((a, cell))
    }
    guard seen else { throw unsupported }
    guard width > 0 else { return [] }
    guard row > 0, row <= budget / width else {
      throw Failure.limit("Use at most one million projected cells")
    }
    budget -= row * width
    locations += found
    var rows = Array(repeating: Array(repeating: A.Cell.empty, count: width), count: row)
    for (a, cell) in entries { rows[a.row][a.column] = cell }
    return rows
  }

  mutating func translate(_ shift: GridShift) throws -> Data {
    var names: [String: Int] = [:]
    for (s, sheet) in book.sheets.enumerated() { names[sheet.name.lowercased()] = s }
    for item in locations {
      guard case .formula(let source) = item.target.content else { continue }
      try Task.checkCancellation()
      let a = item.address
      var parser = try LocalFormula(
        source, at: a, names: names, calculating: false, tables: references
      ) { _, _ in nil }
      book.sheets[a.sheet].rows[a.row][a.column] = .calculated(try parser.translated(shift))
    }
    return try apply([], shift: shift)
  }

  mutating func apply(_ changes: [A.FormulaEdit], shift: GridShift? = nil) throws -> Data {
    var pending: [Address: A.FormulaEdit] = [:]
    for edit in changes {
      let sheetName = edit.sheet.lowercased()
      guard let s = book.sheets.firstIndex(where: { $0.name.lowercased() == sheetName }),
        edit.cell.utf8.count <= 10,
        let pos = SpreadsheetCellAddress(reference: edit.cell)
      else { throw Failure.invalid("Check worksheet name and A1 address") }
      let a = Address(sheet: s, row: Int(pos.row) - 1, column: pos.column)
      guard pending.updateValue(edit, forKey: a) == nil else {
        throw Failure.invalid("Duplicate edit at \(a.a1)")
      }
    }
    for item in locations {
      let a = item.address
      guard let change = pending.removeValue(forKey: a) else { continue }
      guard item.target.content.matches(change.expected) else {
        throw Failure.stale("Refresh \(item.target.sheet)!\(a.a1)")
      }
      book.sheets[a.sheet].rows[a.row][a.column] = change.value.cell
    }
    guard pending.isEmpty else {
      throw Failure.invalid("Select an existing numeric or formula cell")
    }
    if !usesStructured
      && changes.contains(where: {
        if case .formula(let source) = $0.value { return source.contains("[") }
        return false
      })
    {
      references = try TableReferences(parts, package: package)
    }
    // Ordinary numeric edits don't decode labels. Only require plain labels
    // when a text formula actually needs string values for recalculation.
    let snapshot: A.Workbook
    do {
      snapshot = try book.resolvingStoredFormulas(
        tables: references, uses1904: uses1904, labelsLoaded: false)
    } catch is FormulaLabelsRequired {
      let strings = try GridStrings(package, parts: parts).items
      var budget = 1_000_000
      for (s, sheet) in package.sheets.enumerated() {
        guard let data = parts.files[sheet.partPath] else { throw Self.unsupported }
        var ignored = [Location]()
        let rows = try Self.read(data,s,sheet.name,&budget,&ignored,shared:strings)
        for r in rows.indices {
          for c in rows[r].indices {
            if case .text = rows[r][c] { book.sheets[s].rows[r][c] = rows[r][c] }
          }
        }
      }
      snapshot = try book.resolvingStoredFormulas(
        tables: references, uses1904: uses1904, labelsLoaded: true)
    }
    var edits: [[Splice]] = Array(repeating: [], count: book.sheets.count)
    for item in locations {
      let a = item.address
      let cell = snapshot.sheets[a.sheet].rows[a.row][a.column]
      let expression: String
      let current: A.NumericCell
      switch cell {
      case .formula(let source, _, _):
        current = .formula(source)
        expression = "<f>" + OOXMLPackageWriter.escape(source) + "</f>"
      case .number(let n, _):
        current = .number(n)
        expression = ""
      default: throw Self.unsupported
      }
      guard let number = cell.numeric else { throw Self.unsupported }
      if current.matches(item.target.content) && item.target.cached == number { continue }
      edits[a.sheet].append(.init(range: item.body, replacement: expression + "<v>\(number)</v>"))
    }
    for (index, changes) in edits.enumerated() where !changes.isEmpty {
      try parts.patch(package.sheets[index].partPath, changes)
    }
    if let shift {
      var updater = GridChart(book: snapshot, shift: shift)
      for path in charts { try updater.update(path, in: &parts) }
    } else {
      for path in charts { try parts.refreshChart(path, from: snapshot) }
    }
    let path = package.workbookPath
    if let source = parts.files[path],
      let update = try XLSXCellEditor.requestRecalculation(in: source)
    {
      parts.files[path] = update
    }
    return try parts.data()
  }
}

extension AuthoringParts {
  /// Refresh complete one-column chart caches. Reject ambiguous references
  /// instead of leaving a chart that contradicts the worksheet.
  fileprivate mutating func refreshChart(_ path: String, from book: Authoring.Workbook) throws {
    let unsupported = Failure.unsupported(
      "Use local single-column chart ranges with complete numeric caches")
    guard let data = files[path], data.count <= PartXML.defaultLimit else { throw unsupported }
    var changes: [OOXMLSourceXML.Splice] = []
    var range: String?
    var points: [OOXMLSourceXML.Element] = []
    var active: String?
    var count: Int?
    var work = 0
    try OOXMLSourceXML.scan(data, unsupported: unsupported, textElements: ["f", "v"]) {
      e, ancestors, end in
      if !end {
        guard !["externalData", "multiLvlStrRef", "pivotSource"].contains(e.name) else {
          throw unsupported
        }
        if e.name == "numRef" || e.name == "strRef" {
          guard active == nil else { throw unsupported }
          active = e.name
          points = []
          range = nil
          count = nil
        }
        return
      }
      guard let kind = active else { return }
      switch e.name {
      case "f":
        guard range == nil, e.text.utf8.count <= 512 else { throw unsupported }
        range = e.text
      case "ptCount":
        guard count == nil, let n = e.attributes["val"].flatMap(Int.init) else { throw unsupported }
        count = n
      case "v":
        guard let point = ancestors.last, point.name == "pt",
          point.attributes["idx"] == String(points.count)
        else { throw unsupported }
        points.append(e)
      case kind:
        active = nil
        guard let reference = range, let separator = reference.lastIndex(of: "!") else {
          throw unsupported
        }
        var sheet = String(reference[..<separator])
        if sheet.first == "'", sheet.last == "'" {
          sheet = String(sheet.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        let cells = reference[reference.index(after: separator)...].replacingOccurrences(
          of: "$", with: ""
        ).components(separatedBy: ":")
        let sheetName = sheet.lowercased()
        guard let source = book.sheets.first(where: { $0.name.lowercased() == sheetName }),
          (1...2).contains(cells.count),
          let first = SpreadsheetCellAddress(reference: cells[0]),
          let last = SpreadsheetCellAddress(reference: cells[cells.count - 1]),
          first.column == last.column, first.row <= last.row, last.row <= UInt(source.rows.count),
          points.count == Int(last.row - first.row) + 1, count == points.count
        else { throw unsupported }
        work += points.count
        guard work <= 100000 else { throw Failure.limit("Too many chart points") }
        for (i, point) in points.enumerated() {
          let row = source.rows[Int(first.row) - 1 + i]
          guard first.column < row.count else { throw unsupported }
          let cell = row[first.column]
          if kind == "strRef" {
            guard case .text = cell else { throw unsupported }
          } else {
            guard let n = cell.numeric, !point.selfClosing else { throw unsupported }
            if Double(point.text) != n {
              changes.append(.init(range: point.body, replacement: String(n)))
            }
          }
        }
      default: break
      }
    }
    if !changes.isEmpty { try patch(path, changes) }
  }
}

extension Authoring {
  static func checkFormulaCaches(_ data: Data, report: inout QualityReport) throws {
    var doc = try FormulaDocument(data)
    guard doc.targets.contains(where: { if case .formula = $0.content { return true }; return false }) else { return }
    let recalculated = try FormulaDocument(doc.apply([])).targets
    let original = doc.targets
    guard original.count == recalculated.count else { throw Failure.unsupported("Formula targets changed") }
    for (before,after) in zip(original,recalculated) where before.cached != after.cached {
      report.add(.staleFormula,before.sheet+"!"+before.cell)
    }
  }
}
