import Foundation

extension Authoring {
  public enum CellFormat: String, Codable, Sendable, CaseIterable {
    case general, currency, percent, date, decimal, header
  }
  public enum Cell: Codable, Sendable {
    case text(String)
    case number(Double, format: CellFormat? = nil)
    case boolean(Bool)
    case formula(String, cached: Double, format: CellFormat? = nil)
    case calculated(String, format: CellFormat? = nil)
    case empty
  }
  public struct Chart: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case column, bar, line }
    public var kind: Kind?
    public var title: String
    public var labels, values: Int
    /// One-based numeric columns after the primary series. Series names come from the header.
    public var additionalValues: [Int]?
    public init(_ title: String, labels: Int = 1, values: Int = 2, additionalValues: [Int]? = nil, kind: Kind? = nil) {
      self.kind = kind
      self.additionalValues = additionalValues
      self.title = title
      self.labels = labels
      self.values = values
    }
  }
  public struct Sheet: Codable, Sendable {
    public var name: String
    public var rows: [[Cell]]
    public var widths: [Double]?
    public var rowHeight: Double?
    public var frozenHeader, table, filter: Bool?
    public var rules: [ColumnRule]?
    public var chart: Chart?
    public init(
      _ name: String, rows: [[Cell]], widths: [Double]? = nil, rowHeight: Double? = nil,
      frozenHeader: Bool? = nil, table: Bool? = nil, filter: Bool? = nil, chart: Chart? = nil, rules: [ColumnRule]? = nil
    ) {
      self.name = name
      self.rows = rows
      self.widths = widths
      self.rowHeight = rowHeight
      self.frozenHeader = frozenHeader
      self.table = table
      self.filter = filter
      self.rules = rules
      self.chart = chart
    }
  }
  public struct Workbook: Codable, Sendable {
    public var sheets: [Sheet]
    public var theme: Theme?
    public init(_ sheets: [Sheet], theme: Theme? = nil) {
      self.sheets = sheets
      self.theme = theme
    }
    public init(markdown: String) throws {
      try checkText(markdown, limit: 4_000_000)
      var sheets: [Sheet] = []
      for case .table(let rows) in MarkdownBlockParser.parse(markdown) {
        sheets.append(
          .init(
            "Sheet\(sheets.count+1)",
            rows: rows.map {
              $0.map { .text(MarkdownInlineParser.parse($0, tableCell: true).plainText) }
            }))
      }
      guard !sheets.isEmpty else { throw Failure.invalid("Include a Markdown table") }
      self.init(sheets)
    }
  }
  public enum GridEdit: Codable, Sendable {
    case insertRow(Int, [Cell])
    case removeRow(Int)
    case insertColumn(Int, [Cell])
    case removeColumn(Int)
  }
}

extension Authoring.Sheet {
  /// Structural edits operate before serialization. Refuse to leave stale formula references.
  public func applying(_ edit: Authoring.GridEdit) throws -> Self {
    guard rules?.isEmpty != false else { throw Authoring.Failure.unsupported("Apply column rules after grid changes") }
    guard let first = rows.first, !first.isEmpty, rows.allSatisfy({ $0.count == first.count }),
      rows.allSatisfy({ row in
        !row.contains {
          if case .formula = $0 { return true }
          if case .calculated = $0 { return true }
          return false
        }
      })
    else { throw Authoring.Failure.unsupported("Edit a rectangular grid before adding formulas") }
    var result = self
    let invalid = Authoring.Failure.invalid("Check one-based index and number of cells")
    switch edit {
    case .insertRow(let n, let row):
      guard (1...rows.count + 1).contains(n), row.count == first.count else { throw invalid }
      result.rows.insert(row, at: n - 1)
    case .removeRow(let n):
      guard (1...rows.count).contains(n), rows.count > 1 else { throw invalid }
      result.rows.remove(at: n - 1)
    case .insertColumn(let n, let column):
      guard (1...first.count + 1).contains(n), column.count == rows.count else { throw invalid }
      for i in rows.indices { result.rows[i].insert(column[i], at: n - 1) }
      if let count = widths?.count, n <= count { result.widths?.insert(16, at: n - 1) }
      if var chart {
        chart.additionalValues = chart.additionalValues?.map {
          $0 >= n && $0 < Int.max ? $0 + 1 : $0
        }
        if chart.values >= n && chart.values < Int.max { chart.values += 1 }
        if chart.labels >= n && chart.labels < Int.max { chart.labels += 1 }
        result.chart = chart
      }
    case .removeColumn(let n):
      guard (1...first.count).contains(n), first.count > 1, chart?.values != n, chart?.labels != n,
        chart?.additionalValues?.contains(n) != true
      else { throw invalid }
      for i in rows.indices { result.rows[i].remove(at: n - 1) }
      if let count = widths?.count, n <= count { result.widths?.remove(at: n - 1) }
      if var chart {
        chart.additionalValues = chart.additionalValues?.map { $0 > n ? $0 - 1 : $0 }
        if chart.values > n { chart.values -= 1 }
        if chart.labels > n { chart.labels -= 1 }
        result.chart = chart
      }
    }
    return result
  }
}

extension Authoring.Cell {
  var numeric: Double? {
    switch self {
    case .number(let n, _), .formula(_, let n, _): n
    default: nil
    }
  }
  var label: String? {
    if case .text(let s) = self { return s }
    return nil
  }
  func xml(_ address: String, header: Bool, includeStyle: Bool = true) throws -> String {
    let escape = OOXMLPackageWriter.escape
    var style: Authoring.CellFormat = .general
    let value: String
    let type: String
    switch self {
    case .empty: return ""
    case .text(let string):
      try Authoring.checkText(string, limit: 131068)
      guard string.utf16.count <= 32767 else {
        throw Authoring.Failure.limit("Cell \(address) exceeds 32,767 characters")
      }
      type = "inlineStr"
      value = "<is><t xml:space=\"preserve\">\(SpreadsheetMLText.literal(string))</t></is>"
    case .boolean(let flag):
      type = "b"
      value = "<v>\(flag ? 1:0)</v>"
    case .number(let n, let format):
      style = format ?? .general
      type = "n"
      value = "<v>\(n)</v>"
    case .calculated: throw Authoring.Failure.invalid("Resolve the workbook before exporting")
    case .formula(let formula, let n, let format):
      // Workbook.resolvingFormulas has already parsed and validated this expression.
      style = format ?? .general
      type = "n"
      value = "<f>\(escape(formula))</f><v>\(n)</v>"
    }
    guard numeric?.isFinite != false else {
      throw Authoring.Failure.invalid("Nonfinite number at \(address)")
    }
    if header { style = .header }
    let index = Authoring.CellFormat.allCases.firstIndex(of: style) ?? 0
    let styleAttribute = includeStyle ? #" s="\#(index)""# : ""
    return #"<c r="\#(address)"\#(styleAttribute) t="\#(type)">\#(value)</c>"#
  }
}
