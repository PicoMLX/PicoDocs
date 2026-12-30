import Foundation

extension Authoring {
  public enum TextChange: Codable, Sendable {
    case replace(find: String, with: String)
    case append(String)
    case cell(row: Int, column: Int, expected: String, value: String)
  }

  static var textCapabilities: [Capability] {
    var list = [Format.txt, .md, .html, .xml, .json].map {
      Capability(
        $0, create: $0 == .json ? ["source"] : ["source", "markdown"], edit: ["replace", "append"])
    }
    for type in [Format.csv, .tsv] {
      list.append(.init(type, create: ["source", "markdown"], edit: ["cell", "append"]))
    }
    list.append(
      .init(
        .rtf, create: ExportableFileType.rtf.isImplemented ? ["markdown"] : [],
        experimental: ["replace", "append"]))
    return list
  }

  static func renderText(_ markdown: String, as format: Format) throws -> Data {
    try checkText(markdown, limit: 4_000_000)
    let input = ConverterResult(sections: [.init(markdown: markdown)])
    let rendered: String
    switch format {
    case .md: rendered = markdown
    case .txt: rendered = try DocumentRenderer.render(input, to: .plaintext)
    case .html:
      let html = try DocumentRenderer.render(input, to: .html)
      guard !html.contains("<img ") else {
        throw Failure.unsupported("HTML images require a self-contained source")
      }
      rendered = html
    case .xml: rendered = try DocumentRenderer.render(input, to: .xml)
    case .rtf:
      guard ExportableFileType.rtf.isImplemented else {
        throw Failure.unsupported("RTF export requires AppKit or UIKit")
      }
      return try PicoDocsEngine.write(markdown: markdown, to: .rtf)
    case .csv, .tsv:
      let sheets = try Workbook(markdown: markdown).sheets
      guard sheets.count == 1, let sheet = sheets.first else {
        throw Failure.invalid("Supply one Markdown table")
      }
      rendered = try sheet.rows.map { row in
        try row.map { cell in
          guard case .text(let value) = cell else {
            throw Failure.invalid("Expected literal table cells")
          }
          return DelimitedText.encode(value, format)
        }.joined(separator: format == .csv ? "," : "\t")
      }.joined(separator: "\r\n")
    default: throw Failure.unsupported("Use a supported Markdown output format")
    }
    return try source(rendered, as: format)
  }

  static func source(_ string: String, as format: Format) throws -> Data {
    try Task.checkCancellation()
    try checkText(string, limit: 8_000_000)
    let data = Data(string.utf8)
    switch format {
    case .txt, .md, .html: break
    case .json:
      do { _ = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) } catch {
        throw Failure.invalid("Provide valid JSON")
      }
    case .xml:
      guard !string.contains("<!DOCTYPE"), !string.contains("<!ENTITY") else {
        throw Failure.unsupported("XML declarations of DTDs and entities are disabled")
      }
      do {
        // FoundationXML may return success for tiny inputs with no element callbacks.
        var roots = 0
        try OOXMLSourceXML.scan(data, unsupported: Failure.invalid("Invalid XML"), textElements: [])
        { _, stack, closing in
          if stack.isEmpty && closing { roots += 1 }
          guard stack.count < 128 else { throw Failure.limit("XML nesting exceeds 128 levels") }
        }
        guard roots == 1 else { throw Failure.invalid("Supply one complete XML root") }
      } catch let error as Failure { throw error } catch is CancellationError {
        throw CancellationError()
      } catch { throw Failure.invalid("Check XML tags, attributes and encoding") }
    case .csv, .tsv:
      _ = try DelimitedText.scan(data, format: format)
    default: throw Failure.unsupported("Choose a UTF-8 text format for source")
    }
    return data
  }

  static func editText(_ change: TextChange, in data: Data, format: Format) throws -> Data {
    guard data.count <= 8_000_000 else { throw Failure.limit("Use text files up to 8 MB") }
    if format == .rtf { return try SimpleRTF.edit(change, data) }
    let bom = data.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
    let body = Data(data.dropFirst(bom))
    guard var text = String(data: body, encoding: .utf8) else {
      throw Failure.invalid("Expected UTF-8")
    }
    let delimited = format == .csv || format == .tsv
    switch change {
    case .cell(let row, let column, let expected, let value):
      guard delimited, row > 0, column > 0 else {
        throw Failure.invalid("Choose one-based CSV or TSV coordinates")
      }
      try checkText(value, limit: 1_000_000)
      guard let target = try DelimitedText.scan(body, format: format, row: row, column: column),
        target.value.utf8.elementsEqual(expected.utf8)
      else { throw Failure.stale("Check cell coordinates and original text") }
      var updated = body
      updated.replaceSubrange(target.range, with: DelimitedText.encode(value, format).utf8)
      text = String(decoding: updated, as: UTF8.self)
    case .replace(let find, let replacement):
      guard !delimited else { throw Failure.unsupported("Use cell for delimited data") }
      _ = try source(text, as: format)
      try checkText(replacement, limit: 8_000_000)
      guard !find.isEmpty, find.utf8.count <= 1_000_000,
        let range = text.range(of: find, options: .literal),
        range == text.range(of: find, options: [.literal, .backwards]),
        text.indices.contains(range.lowerBound),
        range.upperBound == text.endIndex || text.indices.contains(range.upperBound)
      else {
        throw Failure.stale("Choose one unique, complete literal substring")
      }
      text.replaceSubrange(range, with: replacement)
    case .append(let tail):
      _ = try source(text, as: format)
      try checkText(tail, limit: 8_000_000)
      if delimited && !text.isEmpty && text.utf8.last != 10 && text.utf8.last != 13 {
        text += text.contains("\r\n") ? "\r\n" : "\n"
      }
      text += tail
    }
    let result = try source(text, as: format)
    guard result.count + bom <= 8_000_000 else { throw Failure.limit("Edited text exceeds 8 MB") }
    return Data(data.prefix(bom)) + result
  }
}

/// Scan UTF-8 once without materializing the grid. Retain the original byte span
/// of just the requested field, including its surrounding quotes.
private enum DelimitedText {
  typealias Failure = Authoring.Failure
  static func encode(_ field: String, _ format: Authoring.Format) -> String {
    if format == .csv { return CSVConverter.serializeCSV([[field]]) }
    return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }
  static func scan(_ data: Data, format: Authoring.Format, row: Int = 0, column: Int = 0) throws
    -> (range: Range<Int>, value: String)?
  {
    let separator: UInt8 = format == .csv ? 44 : 9
    let bytes = Array(data)
    var i = 0
    var r = 1
    var c = 1
    var width = 0
    var budget = 250_000
    var target: (Range<Int>, String)?
    func end(_ b: UInt8) -> Bool { b == separator || b == 10 || b == 13 }
    guard !bytes.isEmpty else { throw Failure.invalid("Supply at least one field") }
    while true {
      budget -= 1
      guard budget >= 0 else { throw Failure.limit("At most 250,000 delimited fields") }
      if budget.isMultiple(of: 1024) { try Task.checkCancellation() }
      let start = i
      let quoted = i < bytes.count && bytes[i] == 34
      if quoted {
        i += 1
        while true {
          guard i < bytes.count else { throw Failure.invalid("Unterminated field on row \(r)") }
          i += 1
          if bytes[i - 1] == 34 {
            if i == bytes.count || bytes[i] != 34 { break }
            i += 1
          }
        }
        guard i == bytes.count || end(bytes[i]) else {
          throw Failure.invalid("Unexpected text after closing quote on row \(r)")
        }
      } else {
        while i < bytes.count && !end(bytes[i]) {
          guard bytes[i] != 34 else { throw Failure.invalid("Quote the entire field on row \(r)") }
          i += 1
        }
      }
      guard i - start <= 1_000_000 else { throw Failure.limit("Encoded field exceeds 1 MB") }
      let slice = bytes[start..<i]
      let value =
        quoted
        ? String(decoding: slice.dropFirst().dropLast(), as: UTF8.self)
          .replacingOccurrences(of: "\"\"", with: "\"") : String(decoding: slice, as: UTF8.self)
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      if let first = trimmed.utf8.first, [61, 43, 45, 64].contains(first),
        Double(trimmed)?.isFinite != true
      {
        throw Failure.invalid(
          "Formula-like value in row \(r), column \(c). Use a literal XLSX cell instead")
      }
      if r == row && c == column { target = (start..<i, value) }
      if i < bytes.count && bytes[i] == separator {
        c += 1
        i += 1
        continue
      }
      if r == 1 { width = c }
      guard c == width else { throw Failure.invalid("Row \(r) needs \(width) fields") }
      if i == bytes.count { break }
      if bytes[i] == 13 && i + 1 < bytes.count && bytes[i + 1] == 10 { i += 1 }
      i += 1
      if i == bytes.count { break }
      r += 1
      c = 1
    }
    return target
  }
}
