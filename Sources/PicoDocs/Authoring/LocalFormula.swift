import Foundation

/// A deliberately small arithmetic grammar. Consume each byte at most once
/// and bound recursion independently of the formula length.
struct LocalFormula {
  private let bytes: [UInt8]
  private var i = 0
  static func accepts(_ source: String) -> Bool {
    guard source.utf8.count <= 2048 else { return false }
    var parser = LocalFormula(bytes: Array(source.utf8))
    return parser.expression(0) && parser.i == parser.bytes.count
  }
  private var next: UInt8 { i < bytes.count ? bytes[i] : 0 }
  private mutating func take(_ c: UInt8) -> Bool {
    guard next == c else { return false }
    i += 1
    return true
  }
  private mutating func expression(_ depth: Int) -> Bool {
    guard depth < 32, term(depth) else { return false }
    while [43, 45, 42, 47].contains(next) {
      i += 1
      if !term(depth) { return false }
    }
    return true
  }
  private mutating func digits() -> Bool {
    let start = i
    while (48...57).contains(next) { i += 1 }
    return i > start
  }
  private mutating func term(_ depth: Int) -> Bool {
    _ = take(45)
    if take(40) { return expression(depth + 1) && take(41) }
    if digits() { return !take(46) || digits() }
    let start = i
    while (65...90).contains(next) { i += 1 }
    let word = String(decoding: bytes[start..<i], as: UTF8.self)
    if ["SUM", "AVERAGE", "MIN", "MAX"].contains(word), take(40) {
      repeat { guard expression(depth + 1) else { return false } } while take(44)
      return take(41)
    }
    guard reference(word) else { return false }
    if !take(58) { return true }
    let begin = i
    while (65...90).contains(next) { i += 1 }
    return reference(String(decoding: bytes[begin..<i], as: UTF8.self))
  }
  private mutating func reference(_ column: String) -> Bool {
    guard (1...3).contains(column.count),
      column.utf8.reduce(0, { $0 * 26 + Int($1) - 64 }) <= 16384, next != 48
    else { return false }
    let start = i
    return digits() && i - start <= 7
      && (Int(String(decoding: bytes[start..<i], as: UTF8.self)) ?? Int.max) <= 1_048_576
  }
}
