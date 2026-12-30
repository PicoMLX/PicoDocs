import Foundation

extension Authoring {
  /// The host provides one native template by key. The model never supplies a file path.
  public struct NativeTemplate: Codable, Sendable {
    public var asset: String
    public var changes: [NativeEdit]
    public init(asset: String, changes: [NativeEdit]) {
      self.asset = asset
      self.changes = changes
    }
  }

  public enum NativeEdit: Codable, Sendable {
    case pages(find: String, replacement: String)
    case keynote(slideID: UInt64, drawableID: UInt64, expected: String, replacement: String)
    case numbers(sheet: String, table: String, row: Int, column: Int, expected: Cell, value: Cell)

    var format: Format {
      switch self {
      case .pages: .pages
      case .keynote: .key
      case .numbers: .numbers
      }
    }
  }

  /// Use the same native editors for filling a template and changing an existing file.
  /// All changes are applied in order to a private copy. No partially edited file escapes.
  public static func editNative(_ changes: [NativeEdit], in data: Data) throws -> Data {
    guard let format = changes.first?.format, changes.count <= 32,
      changes.allSatisfy({ $0.format == format })
    else {
      throw Failure.invalid("Provide 1–32 native edits for a single format")
    }
    var result = data
    var budget = 128 * 1024 * 1024
    for change in changes {
      try Task.checkCancellation()
      guard result.count <= budget else { throw Failure.limit("Split this native edit batch") }
      let cost = max(result.count, try IWAEditingPackage(result).expandedBytes)
      guard cost <= budget else { throw Failure.limit("Expanded native packages exceed 128 MiB") }
      budget -= cost
      switch change {
      case .pages(let find, let replacement):
        result = try PagesEditor().replacingPhrase(find, with: replacement, in: result)
      case .keynote(let slide, let drawable, let expected, let replacement):
        let editor = KeynoteTextEditor(experimentalUnicode: true)
        guard
          let label = try editor.textObjects(in: result).first(where: {
            $0.slideID == slide && $0.drawableID == drawable
              && $0.text.utf8.elementsEqual(expected.utf8)
          })
        else { throw Failure.stale("Check Keynote label IDs and original text") }
        result = try editor.replacingText(in: label, with: replacement, in: result)
      case .numbers(let sheet, let table, let row, let column, let expected, let value):
        let editor = NumbersCellEditor()
        let matches = try editor.tables(in: result).filter {
          $0.sheetName == sheet && $0.name == table
        }
        guard matches.count == 1, let target = matches.first, row > 0, column > 0,
          row <= target.rows, column <= target.columns
        else {
          throw Failure.invalid(
            "Choose a unique sheet and table and existing one-based coordinates")
        }
        let address = NumbersCellEditor.Address(
          sheetID: target.sheetID, modelID: target.modelID,
          row: row, column: column)
        switch (expected, value) {
        case (.boolean(let before), .boolean(let after)):
          result = try editor.replacingScalar(
            at: address, expected: .boolean(before), with: .boolean(after), in: result)
        default:
          func literal(_ cell: Cell) throws -> NumbersCellEditor.Value {
            switch cell {
            case .text(let value): return .text(value)
            case .number(let n, nil) where n.isFinite:
              guard
                let decimal = Decimal(string: String(n), locale: Locale(identifier: "en_US_POSIX")),
                NSDecimalNumber(decimal: decimal).doubleValue == n
              else {
                throw Failure.invalid("Number outside supported Decimal range")
              }
              return .number(decimal)
            default: throw Failure.unsupported("Use matching plain text, number or Boolean cells")
            }
          }
          result = try editor.applyEdits(
            [
              .init(
                address: address, expected: literal(expected),
                replacement: literal(value))
            ], to: result)
        }
      }
    }
    return result
  }

  static func instantiate(_ template: NativeTemplate, format: Format, assets: Assets) throws -> Data
  {
    guard let source = assets[template.asset], !template.asset.isEmpty,
      template.changes.first?.format == format
    else {
      throw Failure.invalid("Supply the named template and matching native changes")
    }
    return try editNative(template.changes, in: source.data)
  }
}
