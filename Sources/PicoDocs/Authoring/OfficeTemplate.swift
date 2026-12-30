import Foundation

extension Authoring {
  /// Keep the original package separate from its reusable, named field map.
  /// Fields at different locations can share one name, for example a client name.
  public struct OfficeTemplate: Codable, Sendable {
    public struct Field: Codable, Sendable {
      public var name: String
      public var target: OfficeTarget
      public init(_ name: String, _ target: OfficeTarget) {
        self.name = name
        self.target = target
      }
    }

    public var format: Format
    public var fields: [Field]
    public init(_ format: Format, fields: [Field]) {
      self.format = format
      self.fields = fields
    }

    public func render(
      from original: Data, values: [String: OfficeValue], assets: Assets = [:]
    ) throws -> Data {
      guard (1...32).contains(fields.count), values.count <= fields.count,
        fields.allSatisfy({ (1...80).contains($0.name.utf8.count) && $0.target.format == format }),
        Set(fields.map(\.name)) == Set(values.keys)
      else {
        throw Failure.invalid("Supply all named fields for 1–32 locations in one Office format")
      }
      guard original.count <= 16 << 20 else { throw Failure.limit("Use a template up to 16 MiB") }
      var locations = Set<String>()
      var numbers: [FormulaEdit] = []
      var edits: [(OfficeTarget, OfficeValue)] = []
      for field in fields {
        guard let value = values[field.name], locations.insert(field.target.locationKey).inserted
        else {
          throw Failure.invalid("Duplicate template location at \(field.name)")
        }
        switch field.target {
        case .number(let sheet, let cell, let expected):
          numbers.append(
            .init(sheet: sheet, cell: cell, expected: .number(expected), value: try value.numeric())
          )
        case .formula(let sheet, let cell, let expected, _):
          numbers.append(
            .init(
              sheet: sheet, cell: cell, expected: .formula(expected), value: try value.numeric()))
        default: edits.append((field.target, value))
        }
      }

      var output = original
      var remaining = 64 << 20
      for (target, value) in edits {
        try Task.checkCancellation()
        guard output.count <= remaining else {
          throw Failure.limit("Reduce template size or field count")
        }
        remaining -= output.count
        output = try target.replace(with: value, in: output, assets: assets)
      }
      // Changing a denominator and its dependent formula together may have
      // invalid intermediate states. Resolve the graph once after both edits.
      if !numbers.isEmpty { output = try Authoring.editFormulas(numbers, in: output) }
      return output
    }
  }
}

extension Authoring.OfficeTarget {
  fileprivate var locationKey: String {
    switch self {
    case .paragraph(let n, _): "p\(n)"
    case .tableCell(let table, let row, let col, _): "t\(table):\(row):\(col)"
    case .picture(let paragraph, _, _): "i\(paragraph)"
    case .slideText(let run):
      "s\(run.slideID):\(run.shapeID):\(run.paragraphNumber):\(run.runNumber)"
    case .number(let sheet, let cell, _), .formula(let sheet, let cell, _, _),
      .worksheetText(let sheet, let cell, _):
      "\(sheet.lowercased())!\(cell.uppercased())"
    }
  }
}
