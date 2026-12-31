import Foundation

extension Authoring {
  /// Apply to data cells below the header, using one-based columns.
  public enum ColumnRule: Codable, Sendable {
    case emphasizeAbove(column: Int, threshold: Double)
    case decimalBetween(column: Int, minimum: Double, maximum: Double)
  }

  public enum SheetChange: Codable, Sendable {
    case add(Sheet)
    case rename(String, to: String)
    case move(String, to: Int)
    case remove(String)
  }
}

extension Authoring.Workbook {
  /// Work on the source model before serializing. Never silently redirect a
  /// formula or a positional table name to a different sheet.
  public func applying(_ change: Authoring.SheetChange) throws -> Self {
    var result = self
    let dependent = sheets.contains { sheet in
      sheet.rows.contains { row in
        row.contains {
          switch $0 {
          case .calculated, .formula: return true
          default: return false
          }
        }
      }
    }
    func index(_ name: String) throws -> Int {
      guard let index = sheets.firstIndex(where: { $0.name == name }) else {
        throw Authoring.Failure.stale("Check the worksheet name")
      }
      return index
    }
    switch change {
    case .add(let sheet): result.sheets.append(sheet)
    case .rename(let name, let newName):
      guard !dependent else { throw Authoring.Failure.unsupported("Rename before adding formulas") }
      result.sheets[try index(name)].name = newName
    case .move(let name, let destination):
      guard !dependent, destination > 0, destination <= sheets.count else {
        throw Authoring.Failure.invalid(
          "Move before adding formulas and use a one-based destination")
      }
      let sheet = result.sheets.remove(at: try index(name))
      result.sheets.insert(sheet, at: destination - 1)
    case .remove(let name):
      guard !dependent, sheets.count > 1 else {
        throw Authoring.Failure.unsupported("Keep a worksheet and remove dependencies first")
      }
      result.sheets.remove(at: try index(name))
    }
    _ = try result.resolvingFormulas()
    return result
  }
}

extension Authoring.Sheet {
  func ruleXML(columns: Int) throws -> String {
    guard let rules, !rules.isEmpty else { return "" }
    guard rules.count <= 128, rows.count >= 2 else {
      throw Authoring.Failure.invalid("Use 1–128 rules and include header and data rows")
    }
    var formatting = ""
    var validations = ""
    var validated = Set<Int>()
    func reference(_ column: Int) throws -> String {
      guard column >= 1, column <= columns else {
        throw Authoring.Failure.invalid("Check the rule column")
      }
      let c = XLSXExporter.columnName(column)
      return "\(c)2:\(c)\(rows.count)"
    }
    for (i, rule) in rules.enumerated() {
      switch rule {
      case .emphasizeAbove(let column, let threshold):
        guard threshold.isFinite else { throw Authoring.Failure.invalid("Use a finite threshold") }
        formatting +=
          #"<conditionalFormatting sqref="\#(try reference(column))"><cfRule type="cellIs" dxfId="0" priority="\#(i+1)" operator="greaterThan"><formula>\#(threshold)</formula></cfRule></conditionalFormatting>"#
      case .decimalBetween(let column, let low, let high):
        guard low.isFinite, high.isFinite, low <= high, validated.insert(column).inserted else {
          throw Authoring.Failure.invalid("Supply one valid decimal interval per column")
        }
        validations +=
          #"<dataValidation type="decimal" operator="between" allowBlank="1" showErrorMessage="1" sqref="\#(try reference(column))"><formula1>\#(low)</formula1><formula2>\#(high)</formula2></dataValidation>"#
      }
    }
    if !validated.isEmpty {
      formatting +=
        #"<dataValidations count="\#(validated.count)">\#(validations)</dataValidations>"#
    }
    return formatting
  }
}
