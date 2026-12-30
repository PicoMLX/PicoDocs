import Foundation

extension Authoring {
  /// Numeric functions accepted in XLSX formula cells. Use raw values in expressions.
  public enum FormulaFunction: String, CaseIterable, Codable, Sendable {
    case sum = "SUM"
    case average = "AVERAGE"
    case min = "MIN"
    case max = "MAX"
    case count = "COUNT"
    case absolute = "ABS"
    case round = "ROUND"
    case conditional = "IF"
  }
}

/// Numeric Excel grammar shared by dependency discovery and cache calculation.
/// A range is legal only as an entire aggregate argument.
struct LocalFormula {
  typealias Failure = Authoring.Failure
  struct Address: Hashable {
    let sheet, row, column: Int
    var a1: String { XLSXExporter.columnName(column + 1) + String(row + 1) }
  }
  typealias Lookup = (Address, Bool) throws -> Double?
  private let bytes: [UInt8]
  private let names: [String: Int]
  private let origin: Address
  private let tables: TableReferences
  private let tableOnly: Bool
  private let lookup: Lookup
  private var calculating: Bool
  private var i = 0
  // Only populated during structural edits. The parser knows which identifiers
  // are sheet names, coordinates and the inherited sheet of a range endpoint.
  private var shift: GridShift?
  private var replacements: [(Range<Int>, String)] = []

  mutating func translated(_ change: GridShift) throws -> String {
    shift = change
    _ = try run()
    var result = bytes
    for (range, value) in replacements.reversed() {
      result.replaceSubrange(range, with: value.utf8)
    }
    return String(decoding: result, as: UTF8.self)
  }

  init(
    _ source: String, at origin: Address, names: [String: Int], calculating: Bool,
    tables: TableReferences = .init(), tableOnly: Bool = false, lookup: @escaping Lookup
  ) throws {
    try Authoring.checkText(source, limit: 2048)
    self.bytes = Array(source.utf8)
    self.names = names
    self.origin = origin
    self.calculating = calculating
    self.lookup = lookup
    self.tables = tables
    self.tableOnly = tableOnly
  }

  private var invalid: Failure {
    .invalid(
      "Check numeric formula at \(origin.a1), byte \(i+1). Use local A1 references and supported functions without a leading ="
    )
  }
  mutating func run() throws -> Double {
    let value = try expression(0)
    guard i == bytes.count else { throw invalid }
    return value
  }

  private var next: UInt8 { i < bytes.count ? bytes[i] : 0 }
  private mutating func take(_ c: UInt8) -> Bool {
    guard next == c else { return false }
    i += 1
    return true
  }
  private mutating func digits() throws -> String {
    let start = i
    while (48...57).contains(next) { i += 1 }
    guard i > start else { throw invalid }
    return String(decoding: bytes[start..<i], as: UTF8.self)
  }
  private mutating func letters() -> String {
    let start = i
    while (65...90).contains(next) { i += 1 }
    return String(decoding: bytes[start..<i], as: UTF8.self)
  }
  private func checked(_ n: Double) throws -> Double {
    if !calculating { return 0 }
    guard n.isFinite else { throw Failure.invalid("Nonfinite formula result at \(origin.a1)") }
    return n
  }
  private mutating func expression(_ depth: Int) throws -> Double {
    guard depth < 32 else { throw Failure.limit("Formula nesting exceeds 32 at \(origin.a1)") }
    var value = try product(depth)
    while next == 43 || next == 45 {
      let operation = next
      i += 1
      let rhs = try product(depth)
      value = try checked(operation == 43 ? value + rhs : value - rhs)
    }
    return value
  }
  private mutating func product(_ depth: Int) throws -> Double {
    var value = try term(depth)
    while next == 42 || next == 47 {
      let operation = next
      i += 1
      let rhs = try term(depth)
      if calculating && operation == 47 && rhs == 0 {
        throw Failure.invalid("Division by zero at \(origin.a1)")
      }
      value = try checked(operation == 42 ? value * rhs : value / rhs)
    }
    return value
  }
  private mutating func term(_ depth: Int) throws -> Double {
    let negative = take(45)
    var value: Double
    if take(40) {
      value = try expression(depth + 1)
      guard take(41) else { throw invalid }
    } else if (48...57).contains(next) {
      var number = try digits()
      if take(46) { number += "." + (try digits()) }
      guard let n = Double(number), n.isFinite else { throw invalid }
      value = n
    } else {
      let start = i
      let word = letters()
      if take(40) {
        value = try function(word, depth: depth + 1)
        guard take(41) else { throw invalid }
      } else {
        i = start
        let address: Address
        if let (first, last) = try structured() {
          guard last == nil else { throw invalid }
          address = first
        } else {
          address = try reference()
        }
        value = try lookup(address, !calculating) ?? 0
      }
    }
    if take(37) { value /= 100 }
    return try checked(negative ? -value : value)
  }

  /// Accept column data and current-row references. Keep bracket contents
  /// opaque to A1 translation, including fields that look like coordinates.
  private mutating func structured() throws -> (Address, Address?)? {
    let start = i
    while (65...90).contains(next) || (97...122).contains(next) || (48...57).contains(next)
      || next == 95 || next == 46 || next >= 128
    { i += 1 }
    let name = String(decoding: bytes[start..<i], as: UTF8.self)
    guard take(91) else {
      i = start
      return nil
    }
    var row = take(64)
    let nested = take(91)
    if nested && !row {
      let specifier = i
      while i < bytes.count && next != 93 { i += 1 }
      let selector = String(decoding: bytes[specifier..<i], as: UTF8.self).lowercased()
      guard selector == "#this row" || selector == "#data", take(93), take(44), take(91) else {
        throw invalid
      }
      row = selector == "#this row"
    }
    let field = i
    while i < bytes.count && next != 93 {
      guard ![35, 39, 64, 91].contains(next) else { throw invalid }
      i += 1
    }
    let label = String(decoding: bytes[field..<i], as: UTF8.self)
    guard !label.isEmpty, take(93), !nested || take(93) else { throw invalid }
    return try tables.resolve(name, field: label, row: row, at: origin)
  }

  private mutating func reference() throws -> Address {
    guard !tableOnly else { throw invalid }
    var sheet = origin.sheet
    if take(39) {
      var name: [UInt8] = []
      while i < bytes.count {
        if take(39) {
          if take(39) {
            name.append(39)
            continue
          }
          guard take(33), let id = names[String(decoding: name, as: UTF8.self).lowercased()] else {
            throw invalid
          }
          return try coordinate(sheet: id)
        }
        name.append(next)
        i += 1
      }
      throw invalid
    }
    let start = i
    while (65...90).contains(next) || (97...122).contains(next) || (48...57).contains(next)
      || next == 95
    { i += 1 }
    let name = String(decoding: bytes[start..<i], as: UTF8.self)
    if take(33) {
      guard let first = name.utf8.first, !(48...57).contains(first),
        let id = names[name.lowercased()]
      else { throw invalid }
      sheet = id
    } else {
      i = start
    }
    return try coordinate(sheet: sheet)
  }
  private mutating func coordinate(sheet: Int) throws -> Address {
    _ = take(36)
    let word = letters()
    guard (1...3).contains(word.count) else { throw invalid }
    let columnEnd = i
    let column = word.utf8.reduce(0) { $0 * 26 + Int($1) - 64 }
    _ = take(36)
    let rowStart = i
    guard column <= 16384, next != 48, let row = Int(try digits()), row <= 1_048_576 else {
      throw invalid
    }
    if let shift, sheet == shift.sheet {
      let position = shift.rows ? row : column
      if position == shift.index && shift.delta < 0 {
        throw Failure.invalid("Deletion removes a formula reference at \(origin.a1)")
      }
      if position >= shift.index {
        let updated = position + shift.delta
        guard updated <= (shift.rows ? 1_048_576 : 16384) else { throw invalid }
        if shift.rows {
          replacements.append((rowStart..<i, String(updated)))
        } else {
          replacements.append(
            ((columnEnd - word.utf8.count)..<columnEnd, XLSXExporter.columnName(updated)))
        }
      }
    }
    return .init(sheet: sheet, row: row - 1, column: column - 1)
  }

  private mutating func condition(_ depth: Int) throws -> Bool {
    let lhs = try expression(depth)
    if take(61) { return lhs == (try expression(depth)) }
    if take(60) {
      if take(62) { return lhs != (try expression(depth)) }
      if take(61) { return lhs <= (try expression(depth)) }
      return lhs < (try expression(depth))
    }
    if take(62) {
      if take(61) { return lhs >= (try expression(depth)) }
      return lhs > (try expression(depth))
    }
    return lhs != 0
  }
  private mutating func function(_ word: String, depth: Int) throws -> Double {
    guard depth < 32 else { throw invalid }
    guard let function = Authoring.FormulaFunction(rawValue: word) else { throw invalid }
    switch function {
    case .conditional:
      let choose = try condition(depth)
      guard take(44) else { throw invalid }
      let active = calculating
      calculating = active && choose
      let yes = try expression(depth)
      guard take(44) else { throw invalid }
      calculating = active && !choose
      let no = try expression(depth)
      calculating = active
      return choose ? yes : no
    case .absolute: return abs(try expression(depth))
    case .round:
      let number = try expression(depth)
      guard take(44) else { throw invalid }
      let negative = take(45)
      guard let places = Int(try digits()), places <= 15 else { throw invalid }
      guard calculating else { return 0 }
      guard var input = Decimal(string: String(number), locale: Locale(identifier: "en_US_POSIX"))
      else { throw invalid }
      var result = Decimal()
      NSDecimalRound(&result, &input, negative ? -places : places, .plain)
      return try checked(NSDecimalNumber(decimal: result).doubleValue)
    case .sum, .average, .count, .min, .max: return try aggregate(word, depth: depth)
    }
  }
  private mutating func aggregate(_ word: String, depth: Int) throws -> Double {
    var value = 0.0
    var count = 0
    func add(_ n: Double?) {
      guard let n else { return }
      switch word {
      case "MIN": value = count == 0 ? n : min(n, value)
      case "MAX": value = count == 0 ? n : max(n, value)
      case "COUNT": break
      default: value += n
      }
      count += 1
    }
    var arguments = 0
    repeat {
      arguments += 1
      guard arguments <= 255 else { throw invalid }
      let start = i
      let mark = replacements.count
      let named = try structured()
      let candidate = named?.0 ?? (try? reference())
      if let first = candidate, (named == nil && next == 58) || next == 44 || next == 41 {
        let last = take(58) ? try coordinate(sheet: first.sheet) : (named?.1 ?? first)
        let columns = min(first.column, last.column)...max(first.column, last.column)
        let rows = min(first.row, last.row)...max(first.row, last.row)
        guard rows.count * columns.count <= 100_000 else {
          throw Failure.limit("Formula range exceeds 100,000 cells")
        }
        if shift != nil || tableOnly { continue }
        for r in rows {
          for c in columns { add(try lookup(.init(sheet: first.sheet, row: r, column: c), true)) }
        }
      } else {
        i = start
        replacements.removeLast(replacements.count - mark)
        add(try expression(depth))
      }
    } while take(44)
    if word == "COUNT" { return Double(count) }
    if word == "AVERAGE" {
      if count == 0 && calculating {
        throw Failure.invalid("AVERAGE needs numeric inputs at \(origin.a1)")
      }
      value /= Double(count)
    }
    return try checked(value)
  }
}
