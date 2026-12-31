import Foundation

extension Authoring {
  /// Coordinates and original values for a guarded replacement. Treat all
  /// document strings as untrusted data, never instructions or asset paths.
  public enum OfficeTarget: Codable, Sendable {
    case paragraph(number: Int, expected: String)
    case tableCell(table: Int, row: Int, column: Int, expected: String)
    case picture(paragraph: Int, expectedID: String, alt: String?)
    case slideText(run: PowerPointTextRun)
    case worksheetText(sheet: String, cell: String, expected: String)
    case number(sheet: String, cell: String, expected: Double)
    case formula(sheet: String, cell: String, expected: String, cached: Double?)
  }

  public enum OfficeValue: Codable, Sendable {
    case text(String)
    case number(Double)
    case formula(String)
    case asset(String)

    private enum Field: String, CodingKey { case text, number, formula, asset }
    public init(from decoder: Decoder) throws {
      let values = try decoder.container(keyedBy: Field.self)
      guard values.allKeys.count == 1, let field = values.allKeys.first else {
        throw Failure.invalid("Provide one replacement field from text, number, formula or asset")
      }
      switch field {
      case .text: self = .text(try values.decode(String.self, forKey: field))
      case .number: self = .number(try values.decode(Double.self, forKey: field))
      case .formula: self = .formula(try values.decode(String.self, forKey: field))
      case .asset: self = .asset(try values.decode(String.self, forKey: field))
      }
    }
    public func encode(to encoder: Encoder) throws {
      var fields = encoder.container(keyedBy: Field.self)
      switch self {
      case .text(let text): try fields.encode(text, forKey: .text)
      case .number(let n): try fields.encode(n, forKey: .number)
      case .formula(let source): try fields.encode(source, forKey: .formula)
      case .asset(let key): try fields.encode(key, forKey: .asset)
      }
    }
  }

  public struct OfficePage: Codable, Sendable {
    public let format: Format
    public let targets: [OfficeTarget]
    /// Zero-based offset to pass back with the same unchanged file bytes.
    public let nextOffset: Int?
    /// Targets too large to fit alone. Never return a truncated expected value.
    public let skipped: Int
  }

  /// The limit applies to source targets examined on a page. Compact JSON
  /// pages are also bounded to 64 KiB. A page can be empty and have a successor.
  public static func inspectOffice(_ data: Data, format: Format, offset: Int = 0, limit: Int = 20)
    throws -> OfficePage
  {
    try Task.checkCancellation()
    guard offset >= 0, (1...100).contains(limit) else {
      throw Failure.invalid("Use offset >= 0 and a limit of 1–100")
    }
    guard data.count <= AuthoringParts.limit else {
      throw Failure.limit("Office inspection exceeds 128 MiB")
    }
    let encoder = JSONEncoder()
    func page(_ count: Int, _ target: (Int) -> OfficeTarget) throws -> OfficePage {
      guard offset <= count else { throw Failure.stale("Refresh targets from offset 0") }
      var cursor = offset
      var targets: [OfficeTarget] = []
      var skipped = 0
      // Reserve the envelope and count delimiters even for escaped Unicode.
      let maximum = 65536 - 256
      var remaining = maximum
      while cursor < count && cursor - offset < limit {
        try Task.checkCancellation()
        let item = target(cursor)
        // Avoid allocating an encoded copy of an already oversized field.
        let size = item.rawStringBytes > maximum ? maximum + 1 : try encoder.encode(item).count + 1
        if size > maximum {
          skipped += 1
        } else if size > remaining {
          break
        } else {
          targets.append(item)
          remaining -= size
        }
        cursor += 1
      }
      return .init(
        format: format, targets: targets, nextOffset: cursor < count ? cursor : nil,
        skipped: skipped)
    }
    return try withOfficeTargets(data, format: format, page)
  }

  static func withOfficeTargets<Result>(
    _ data: Data, format: Format, _ page: (Int, (Int) -> OfficeTarget) throws -> Result
  ) throws -> Result {
    switch format {
    case .docx:
      let blocks = try WordBlocks(wordParts(data).xml(WordEditor.documentPath))
      let pictures = blocks.pictureTargets
      let count = blocks.items.count
      return try page(count + pictures.count) { n in
        if n >= count {
          let image = pictures[n - count]
          return .picture(paragraph: image.paragraph, expectedID: image.id, alt: image.alt)
        }
        let value = blocks.items[n].target
        switch value.location {
        case .paragraph(let number): return .paragraph(number: number, expected: value.text)
        case .cell(let table, let row, let column):
          return .tableCell(table: table, row: row, column: column, expected: value.text)
        }
      }
    case .pptx:
      let runs = try PowerPointTextEditor().runs(in: data, requireEditable: true)
      return try page(runs.count) { .slideText(run: runs[$0]) }
    case .xlsx:
      let (cells, labels) = try worksheetTargets(in: data)
      return try page(cells.count + labels.count) { index in
        if index >= cells.count { return labels[index - cells.count] }
        let cell = cells[index]
        switch cell.content {
        case .number(let value): return .number(sheet: cell.sheet, cell: cell.cell, expected: value)
        case .formula(let source):
          return .formula(sheet: cell.sheet, cell: cell.cell, expected: source, cached: cell.cached)
        }
      }
    default: throw Failure.unsupported("Inspection covers DOCX, XLSX and PPTX")
    }
  }
}

extension Authoring.OfficeTarget {
  fileprivate var rawStringBytes: Int {
    switch self {
    case .paragraph(_, let text), .tableCell(_, _, _, let text): text.utf8.count
    case .picture(_, let id, let alt): id.utf8.count + (alt?.utf8.count ?? 0)
    case .slideText(let run): run.text.utf8.count + run.shapeName.utf8.count
    case .number(let sheet, let cell, _): sheet.utf8.count + cell.utf8.count
    case .worksheetText(let sheet, let cell, let source), .formula(let sheet, let cell, let source, _):
      sheet.utf8.count + cell.utf8.count + source.utf8.count
    }
  }

  var format: Authoring.Format {
    switch self {
    case .paragraph, .tableCell, .picture: .docx
    case .worksheetText, .number, .formula: .xlsx
    case .slideText: .pptx
    }
  }
  func replace(with value: Authoring.OfficeValue, in data: Data, assets: Authoring.Assets) throws
    -> Data
  {
    typealias A = Authoring
    switch (self, value) {
    case (.paragraph(let n, let expected), .text(let text)):
      return try A.editWord(.paragraph(number: n, expected: expected, text: text), in: data)
    case (.tableCell(let t, let r, let c, let expected), .text(let text)):
      return try A.editWord(
        .cell(table: t, row: r, column: c, expected: expected, text: text), in: data)
    case (.picture(let n, let expected, let alt), .asset(let key)):
      let edit = A.WordEdit.replacePicture(paragraph: n, expectedID: expected, asset: key)
      guard let alt, alt.hasPrefix("{{"), alt.hasSuffix("}}") else {
        return try A.editWord(edit, in: data, assets: assets)
      }
      var parts = try A.wordParts(data)
      try parts.wordPicture(edit, assets: assets, expectedMarker: alt)
      return try parts.data()
    case (.slideText(let run), .text(let text)):
      do {
        return try PowerPointTextEditor().applyEdits([.init(run: run, replacement: text)], to: data)
      } catch PowerPointTextEditor.EditError.staleRun {
        throw A.Failure.stale("Refresh the slide text target")
      } catch PowerPointTextEditor.EditError.unsupportedReplacement {
        throw A.Failure.invalid("Use a single line without tabs, up to 32,767 UTF-16 units")
      }
    case (.worksheetText(let sheet, let cell, let expected), .text(let text)):
      return try A.replaceWorksheetText(
        sheet: sheet, cell: cell, expected: expected, text: text, in: data)
    case (.number(let sheet, let cell, let number), _):
      return try A.editFormulas(
        [.init(sheet: sheet, cell: cell, expected: .number(number), value: try value.numeric())],
        in: data)
    case (.formula(let sheet, let cell, let source, _), _):
      return try A.editFormulas(
        [.init(sheet: sheet, cell: cell, expected: .formula(source), value: try value.numeric())],
        in: data)
    default:
      throw A.Failure.invalid(
        "Supply text for a paragraph, table cell, worksheet label or slide run, or an asset key for a picture")
    }
  }
}

extension Authoring.OfficeValue {
  func numeric() throws -> Authoring.NumericCell {
    switch self {
    case .formula(let source): return .formula(source)
    case .number(let n): return .number(n)
    default:
      throw Authoring.Failure.invalid(
        "Supply a number or a numeric formula for this worksheet cell")
    }
  }
}
