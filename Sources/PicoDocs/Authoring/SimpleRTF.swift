import Foundation

/// A conservative byte patch for plain body runs. Never interpret an RTF
/// attachment or rewrite font, style, field or destination groups.
enum SimpleRTF {
  typealias Failure = Authoring.Failure
  static func edit(_ change: Authoring.TextChange, _ data: Data) throws -> Data {
    guard data.starts(with: "{\\rtf1".utf8), data.count <= 4_000_000 else {
      throw Failure.invalid("Expected an RTF 1 document up to 4 MB")
    }
    let bytes = Array(data)
    let find: String
    let replacement: String
    switch change {
    case .replace(let needle, let value):
      guard !needle.isEmpty, needle.utf8.count <= 32768,
        needle.utf8.allSatisfy({ (32...126).contains($0) && ![92, 123, 125].contains($0) })
      else {
        throw Failure.unsupported("Match one plain ASCII body run in RTF")
      }
      find = needle
      replacement = value
    case .append(let value):
      find = ""
      replacement = value
    case .cell: throw Failure.unsupported("Use cell edits with CSV or TSV")
    }
    try Authoring.checkText(replacement, limit: 32768)
    let literal = Data(find.utf8)
    let candidate = find.isEmpty ? nil : Data(data).range(of: literal)
    if !find.isEmpty
      && (candidate == nil || candidate != Data(data).range(of: literal, options: .backwards))
    {
      throw Failure.stale("Choose one unique literal RTF phrase")
    }
    var i = 0
    var depth = 0
    var fallbackLength = 1
    var savedLengths: [Int] = []
    var fallback = 0
    var body = false
    var span: Range<Int>?
    let malformed = Failure.invalid("Malformed or unsupported RTF structure")
    func alpha(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
    while i < bytes.count {
      let start = i
      let byte = bytes[i]
      i += 1
      switch byte {
      case 123:
        fallback = 0
        savedLengths.append(fallbackLength)
        depth += 1
        guard depth <= 128 else { throw malformed }
      case 125:
        fallback = 0
        guard let previous = savedLengths.popLast() else { throw malformed }
        fallbackLength = previous
        depth -= 1
        if depth == 0 {
          guard bytes[i...].allSatisfy({ [10, 13, 32, 9].contains($0) }) else { throw malformed }
          if find.isEmpty { span = start..<start }
          i = bytes.count
        }
      case 92:
        guard i < bytes.count else { throw malformed }
        if !alpha(bytes[i]) {
          if bytes[i] == 39 {
            guard i + 2 < bytes.count,
              bytes[i + 1...i + 2].allSatisfy({ UnicodeScalar($0).properties.isASCIIHexDigit })
            else { throw malformed }
            i += 2
          }
          i += 1
          if fallback > 0 { fallback -= 1 }
          continue
        }
        let wordStart = i
        while i < bytes.count && alpha(bytes[i]) { i += 1 }
        guard i - wordStart <= 32 else { throw malformed }
        let word = String(decoding: bytes[wordStart..<i], as: UTF8.self).lowercased()
        guard
          !["bin", "object", "pict", "field", "filetbl", "datastore", "objdata", "htmlrtf"]
            .contains(word)
        else {
          throw Failure.unsupported("Use a text-only RTF without fields or attachments")
        }
        let numberStart = i
        if i < bytes.count && bytes[i] == 45 { i += 1 }
        while i < bytes.count && (48...57).contains(bytes[i]) { i += 1 }
        let parameter = numberStart..<i
        if i < bytes.count && bytes[i] == 32 { i += 1 }
        // A control word or escaped character counts as a single fallback
        // unit. Group delimiters end fallback early and restore scoped \uc.
        if fallback > 0 {
          fallback -= 1
          continue
        }
        if depth == 1 && word == "pard" { body = true }
        if word == "uc" || word == "u" {
          guard parameter.count <= 7,
            let n = Int(String(decoding: bytes[parameter], as: UTF8.self))
          else { throw malformed }
          if word == "uc" {
            guard (0...32767).contains(n) else { throw malformed }
            fallbackLength = n
          } else {
            fallback = fallbackLength
          }
        }
      case 10, 13: continue
      default:
        while i < bytes.count && ![92, 123, 125, 10, 13].contains(bytes[i]) { i += 1 }
        let suppressed = min(fallback, i - start)
        fallback -= suppressed
        if depth == 1, body, let match = candidate,
          match.lowerBound >= start + suppressed, match.upperBound <= i
        {
          span = match
        }
      }
    }
    guard depth == 0, let span else { throw malformed }
    var group = find.isEmpty ? "{\\pard\\plain\\par\\uc1 " : "{\\uc1 "
    for unit in replacement.replacingOccurrences(of: "\r\n", with: "\n").utf16 {
      switch unit {
      case 9: group += "\\tab "
      case 10, 13: group += "\\line "
      case 92, 123, 125: group += "\\" + String(UnicodeScalar(unit)!)
      case 32...126: group += String(UnicodeScalar(unit)!)
      default: group += "\\u\(Int16(bitPattern:unit))?"
      }
    }
    group += "}"
    var output = Data(bytes)
    output.replaceSubrange(span, with: group.utf8)
    guard output.count <= 4_000_000 else { throw Failure.limit("Edited RTF exceeds 4 MB") }
    return output
  }
}
