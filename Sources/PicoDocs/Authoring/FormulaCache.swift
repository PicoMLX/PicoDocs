import Foundation

struct FormulaLabelsRequired: Error {}

extension Authoring.Workbook {
  func resolvingStoredFormulas(tables: TableReferences, uses1904: Bool, labelsLoaded: Bool) throws -> Self {
    let cache = try FormulaCache(self, stored: true, tables: tables)
    cache.uses1904 = uses1904
    cache.labelsLoaded = labelsLoaded
    return try cache.resolve()
  }

  /// Return an export snapshot. Retain the original workbook for future recalculation.
  /// Explicit caller-provided formula caches are trusted numeric inputs.
  public func resolvingFormulas() throws -> Self {
    try FormulaCache(self).resolve()
  }
}

/// A single transaction. Discover dependencies, then evaluate in dependency order
/// without using the thread stack for chains of cell references.
private final class FormulaCache {
  typealias Address = LocalFormula.Address
  typealias Failure = Authoring.Failure
  fileprivate var labelsLoaded = true
  fileprivate var uses1904 = false
  private var book: Authoring.Workbook
  private let tables: TableReferences
  private var names: [String: Int] = [:]
  private var remaining = 2_000_000
  private var sourceBudget = 16_000_000
  private var bounds: [(width: Int, height: Int)] = []
  private var projection = 1_000_000

  init(_ book: Authoring.Workbook, stored: Bool = false, tables: TableReferences? = nil) throws {
    self.book = book
    self.tables = try tables ?? TableReferences(book)
    guard (1...64).contains(book.sheets.count) else { throw Failure.limit("Use 1–64 worksheets") }
    for (index, sheet) in book.sheets.enumerated() {
      let name = sheet.name
      guard !name.isEmpty, name == XLSXExporter.sanitizeSheetName(name),
        names.updateValue(index, forKey: name.lowercased()) == nil
      else {
        throw Failure.invalid("Use distinct legal worksheet names up to 31 characters")
      }
      guard sheet.rows.count <= 100000 else { throw Failure.limit("Use up to 100,000 rows") }
      let width = sheet.rows.map(\.count).max() ?? 0
      try XLSXExporter.validateDimensions(rows: sheet.rows.count, columns: width)
      if stored {
        bounds.append((width, sheet.rows.count))
        projection -= width * sheet.rows.count
        guard projection >= 0 else {
          throw Failure.limit("Use at most one million projected cells")
        }
      }
    }
  }

  func resolve() throws -> Authoring.Workbook {
    var cellBudget = 2_000_000
    let original = book.sheets
    for s in original.indices {
      for r in book.sheets[s].rows.indices {
        try Task.checkCancellation()
        let columns = book.sheets[s].rows[r].indices
        cellBudget -= columns.count
        guard cellBudget >= 0 else { throw Failure.limit("Use at most two million cells") }
        for c in columns {
          let address = Address(sheet: s, row: r, column: c)
          let input = original[s].rows[r][c]
          guard input.numeric?.isFinite != false else {
            throw Failure.invalid("Nonfinite number at \(address.a1)")
          }
          switch input {
          case .formula(let source, let value, let format):
            var parser = try parser(source, at: address, calculating: false) { _, _ in nil }
            _ = try parser.run()
            let stored = try parser.storedSource(source)
            if stored != source {
              book.sheets[s].rows[r][c] = .formula(stored, cached: value, format: format)
            }
          case .calculated: try calculate(address)
          default: break
          }
        }
      }
    }
    return book
  }

  private func parser(
    _ source: String, at address: Address, calculating: Bool,
    lookup: @escaping LocalFormula.Lookup
  ) throws -> LocalFormula {
    sourceBudget -= source.utf8.count
    guard sourceBudget >= 0 else { throw Failure.limit("Formula processing exceeds 16 MB") }
    var parser = try LocalFormula(
      source, at: address, names: names, calculating: calculating, tables: tables
    ) {
      target, aggregate in
      self.remaining -= 1
      guard self.remaining >= 0 else { throw Failure.limit("Too many formula references") }
      if self.remaining.isMultiple(of: 1024) { try Task.checkCancellation() }
      return try lookup(target, aggregate)
    }
    parser.uses1904 = uses1904
    parser.textAt = { address in
      let value = try self.cell(address)
      if case .empty = value { return "" }
      guard case .text(let text) = value else { throw Failure.unsupported("Use a literal text cell with LEN or FIND") }
      guard self.labelsLoaded else { throw FormulaLabelsRequired() }
      self.sourceBudget -= text.utf8.count
      guard self.sourceBudget >= 0 else { throw Failure.limit("Formula processing exceeds 16 MB") }
      return text
    }
    return parser
  }

  private func cell(_ address: Address) throws -> Authoring.Cell {
    let rows = book.sheets[address.sheet].rows
    guard rows.indices.contains(address.row), rows[address.row].indices.contains(address.column)
    else {
      // XLSX omits empty cells, including trailing blanks in referenced ranges.
      // Count the implied rectangle but do not allocate or serialize the blanks.
      if !bounds.isEmpty {
        let old = bounds[address.sheet]
        let width = max(old.width, address.column + 1)
        let height = max(old.height, address.row + 1)
        guard height <= 100_000, height <= (projection + old.width * old.height) / width else {
          throw Failure.limit("Formula references exceed the worksheet projection budget")
        }
        projection -= width * height - old.width * old.height
        bounds[address.sheet] = (width, height)
        return .empty
      }
      throw Failure.invalid(
        "Reference \(address.a1) outside supplied grid in \(book.sheets[address.sheet].name)")
    }
    return rows[address.row][address.column]
  }

  private func calculate(_ root: Address) throws {
    var stack = [(root, false)]
    var active: Set<Address> = []
    while let (address, ready) = stack.popLast() {
      try Task.checkCancellation()
      guard case .calculated(let source, let format) = try cell(address) else { continue }
      if ready {
        var parser = try parser(source, at: address, calculating: true) { ref, aggregate in
          let input = try self.cell(ref)
          if let value = input.numeric { return value }
          if aggregate { return nil }
          switch input {
          case .empty: return 0
          case .boolean(let flag): return flag ? 1 : 0
          default: throw Failure.invalid("Expected numeric input at \(ref.a1) for \(address.a1)")
          }
        }
        let result = try parser.run()
        book.sheets[address.sheet].rows[address.row][address.column] = .formula(
          try parser.storedSource(source), cached: result, format: format)
        active.remove(address)
      } else {
        guard active.insert(address).inserted else {
          throw Failure.invalid(
            "Circular dependency at \(book.sheets[address.sheet].name)!\(address.a1)")
        }
        guard active.count <= 512 else { throw Failure.limit("Formula chain exceeds 512 cells") }
        stack.append((address, true))
        var dependencies: [Address] = []
        var parser = try parser(source, at: address, calculating: false) { ref, _ in
          if case .calculated = try self.cell(ref) { dependencies.append(ref) }
          return nil
        }
        _ = try parser.run()
        for dependency in dependencies.reversed() { stack.append((dependency, false)) }
      }
    }
  }
}
