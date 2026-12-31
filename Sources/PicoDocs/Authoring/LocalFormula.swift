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
    case conditionalSum = "SUMIF"
    case conditionalCount = "COUNTIF"
    case conditionalAverage = "AVERAGEIF"
    case sumIfs = "SUMIFS"
    case countIfs = "COUNTIFS"
    case averageIfs = "AVERAGEIFS"
    case length = "LEN"
    case find = "FIND"
    case sumProduct = "SUMPRODUCT"
    case xlookup = "XLOOKUP"
    case date = "DATE"
    case year = "YEAR"
    case month = "MONTH"
    case day = "DAY"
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
  var uses1904 = false
  var textAt: ((Address) throws -> String)?
  private let lookup: Lookup
  private var calculating: Bool
  private var i = 0
  private var prefixes: [Int] = []

  /// Add the OOXML compatibility prefix only at parsed function tokens.
  func storedSource(_ source: String) throws -> String {
    if prefixes.isEmpty { return source }
    guard bytes.count + prefixes.count * 6 <= 2048 else {
      throw Failure.limit("Stored formula exceeds 2048 bytes")
    }
    var result = bytes
    for point in prefixes.reversed() { result.insert(contentsOf: "_xlfn.".utf8, at: point) }
    return String(decoding: result, as: UTF8.self)
  }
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
      let prefixed = bytes[i...].starts(with: "_xlfn.XLOOKUP(".utf8)
      if prefixed { i += 6 }
      let word = letters()
      if take(40) {
        if !prefixed && word == "XLOOKUP" { prefixes.append(start) }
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
    case .sumIfs, .countIfs, .averageIfs: return try multiple(function, depth)
    case .length, .find: return try textFunction(function)
    case .conditionalSum, .conditionalCount, .conditionalAverage, .sumProduct, .xlookup:
      return try rangeFunction(function, depth: depth)
    case .date, .year, .month, .day:
      guard !uses1904 else {
        throw Failure.unsupported("Date formulas require the Excel 1900 date system")
      }
      return try dateFunction(function, depth: depth)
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

extension LocalFormula {
  private struct Region {
    let start: Address
    let width, height: Int
    func address(_ i: Int) -> Address {
      .init(sheet: start.sheet, row: start.row + i / width, column: start.column + i % width)
    }
  }

  private mutating func region() throws -> Region {
    let a: Address
    let b: Address
    if let field = try structured() {
      a = field.0
      b = field.1 ?? field.0
    } else {
      a = try reference()
      b = take(58) ? try coordinate(sheet: a.sheet) : a
    }
    guard a.column <= b.column, a.row <= b.row else { throw invalid }
    let rect = Region(start: a, width: b.column - a.column + 1, height: b.row - a.row + 1)
    guard rect.width * rect.height <= 100_000 else {
      throw Failure.limit("Formula range exceeds 100,000 cells")
    }
    return rect
  }

  private mutating func rangeFunction(_ fn: Authoring.FormulaFunction, depth: Int) throws -> Double
  {
    var threshold = 0.0
    if fn == .xlookup {
      threshold = try expression(depth)
      guard take(44) else { throw invalid }
    }
    let lhs = try region()
    guard take(44) else { throw invalid }
    var op = "="
    var rhs: Region?
    if fn == .xlookup || fn == .sumProduct {
      rhs = try region()
      if fn == .xlookup && lhs.width != 1 && lhs.height != 1 { throw invalid }
    } else {
      (op, threshold) = try criterion(depth)
      if fn != .conditionalCount && take(44) { rhs = try region() }
    }
    var fallback: Double?
    var reverse = false
    if fn == .xlookup, take(44) {
      // A literal fallback has no side effects or eager dependencies on a match.
      let negative = take(45)
      var literal = try digits()
      if take(46) { literal += "." + (try digits()) }
      guard let number = Double(literal), number.isFinite else { throw invalid }
      fallback = negative ? -number : number
      if take(44) {
        guard take(48) else { throw invalid }
        if take(44) {
          reverse = take(45)
          guard take(49) else { throw invalid }
        }
      }
    }
    if let rhs, rhs.width != lhs.width || rhs.height != lhs.height { throw invalid }
    if shift != nil || tableOnly { return 0 }
    var total = 0.0
    var count = 0
    var matched: Double?
    for offset in 0..<(lhs.width * lhs.height) {
      let index = reverse ? lhs.width * lhs.height - offset - 1 : offset
      let a = try lookup(lhs.address(index), true)
      let b = try rhs.map { try lookup($0.address(index), true) } ?? a
      guard calculating else { continue }
      if fn == .sumProduct {
        total += (a ?? 0) * (b ?? 0)
        continue
      }
      guard let a else { throw Failure.unsupported("Use a numeric lookup or criteria range") }
      if satisfies(a, op, threshold) {
        if fn == .xlookup, matched == nil {
          guard let b else { throw Failure.unsupported("Select a numeric lookup result") }
          matched = b
        }
        if let b {
          count += 1
          total += b
        }
      }
    }
    guard calculating else { return 0 }
    switch fn {
    case .xlookup:
      guard let matched = matched ?? fallback else {
        throw Failure.invalid("No exact XLOOKUP match")
      }
      return matched
    case .conditionalCount: return Double(count)
    case .conditionalAverage:
      guard count > 0 else { throw Failure.invalid("AVERAGEIF needs a matching number") }
      return try checked(total / Double(count))
    default: return try checked(total)
    }
  }

  private mutating func dateFunction(_ fn: Authoring.FormulaFunction, depth: Int) throws -> Double {
    let first = try expression(depth)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    if fn == .date {
      guard take(44) else { throw invalid }
      let month = try expression(depth)
      guard take(44) else { throw invalid }
      let day = try expression(depth)
      guard calculating else { return 0 }
      guard (1900..<10000).contains(first), (1..<13).contains(month), (1..<32).contains(day) else {
        throw invalid
      }
      if Int(first) == 1900 && Int(month) == 2 && Int(day) == 29 { return 60 }
      let parts = DateComponents(year: Int(first), month: Int(month), day: Int(day))
      guard parts.isValidDate(in: calendar), let date = calendar.date(from: parts) else {
        throw invalid
      }
      let serial = (date.timeIntervalSince1970 / 86400).rounded() + 25569
      return serial <= 60 ? serial - 1 : serial
    }
    guard calculating else { return 0 }
    guard first >= 1, first < 2_958_466 else { throw invalid }
    let serial = first.rounded(.down)
    if serial == 60 { return fn == .year ? 1900 : fn == .month ? 2 : 29 }
    let date = Date(timeIntervalSince1970: (serial + (serial < 60 ? 1 : 0) - 25569) * 86400)
    return Double(
      calendar.component(fn == .year ? .year : fn == .month ? .month : .day, from: date))
  }
}

extension LocalFormula {
  private mutating func criterion(_ depth: Int) throws -> (String, Double) {
    var op = "="
    let threshold: Double
    if take(34) {
      if take(60) {
        op = take(61) ? "<=" : take(62) ? "<>" : "<"
      } else if take(62) {
        op = take(61) ? ">=" : ">"
      } else {
        _ = take(61)
      }
      let negative = take(45)
      var value = try digits()
      if take(46) { value += "." + (try digits()) }
      guard take(34), let n = Double(value), n.isFinite else { throw invalid }
      threshold = negative ? -n : n
    } else {
      threshold = try expression(depth)
    }
    return (op, threshold)
  }

  private func satisfies(_ a: Double, _ op: String, _ threshold: Double) -> Bool {
    switch op {
    case "<": return a < threshold
    case ">": return a > threshold
    case "<=": return a <= threshold
    case ">=": return a >= threshold
    case "<>": return a != threshold
    default: return a == threshold
    }
  }

  private mutating func multiple(_ fn: Authoring.FormulaFunction, _ depth: Int) throws -> Double {
    var output: Region?
    if fn != .countIfs {
      output = try region()
      guard take(44) else { throw invalid }
    }
    var tests = [(Region, String, Double)]()
    repeat {
      let range = try region()
      let shape = output ?? tests.first?.0 ?? range
      guard tests.count < 16, range.width == shape.width, range.height == shape.height, take(44)
      else { throw invalid }
      let (op, threshold) = try criterion(depth)
      tests.append((range, op, threshold))
    } while take(44)
    guard shift == nil, !tableOnly else { return 0 }
    var sum = 0.0
    var count = 0
    let size = tests[0].0
    for i in 0..<(size.width * size.height) {
      var include = true
      // Visit all dependencies even when an earlier predicate excludes this row.
      for (region, op, threshold) in tests {
        let n = try lookup(region.address(i), true)
        guard calculating else { continue }
        guard let n else { throw Failure.unsupported("Use numeric criteria ranges") }
        if !satisfies(n, op, threshold) { include = false }
      }
      if let output {
        let n = try lookup(output.address(i), true)
        guard calculating, include, let n else { continue }
        sum += n
      } else if !include {
        continue
      }
      count += 1
    }
    guard calculating else { return 0 }
    if fn == .countIfs { return Double(count) }
    if fn == .averageIfs {
      guard count > 0 else { throw Failure.invalid("AVERAGEIFS needs a matching number") }
      return try checked(sum / Double(count))
    }
    return try checked(sum)
  }

  private mutating func textArgument() throws -> String {
    if take(34) {
      var data: [UInt8] = []
      while i < bytes.count {
        if take(34) {
          if take(34) {
            data.append(34)
            continue
          }
          let value = String(decoding: data, as: UTF8.self)
          guard value.utf16.count <= 255, !value.contains("\r") else { throw invalid }
          return value
        }
        data.append(next)
        i += 1
      }
      throw invalid
    }
    let cell = try reference()
    _ = try lookup(cell, true)
    guard calculating, let textAt else { return "" }
    return try textAt(cell)
  }

  private mutating func textFunction(_ fn: Authoring.FormulaFunction) throws -> Double {
    let first = try textArgument()
    if fn == .length { return Double(first.utf16.count) }
    guard take(44) else { throw invalid }
    let value = try textArgument()
    guard calculating else { return 0 }
    if first.isEmpty { return 1 }
    guard let range = value.range(of: first, options: .literal) else {
      throw Failure.invalid("FIND did not match")
    }
    return Double(value[..<range.lowerBound].utf16.count + 1)
  }
}
