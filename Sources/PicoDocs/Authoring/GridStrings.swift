import Foundation

/// A grid edit moves references, never rewrites the rich text runs behind an
/// index. Newly supplied strings are inline so shared indices stay stable.
struct GridStrings {
  private static let invalid = Authoring.Failure.invalid(
    "Check shared string references and the workbook string table")
  let items: [String]
  private let path: String?
  private var count = 0

  init(_ package: SpreadsheetPackage, parts: AuthoringParts) throws {
    path = package.sharedStringsPath
    guard let path else {
      items = []
      return
    }
    guard let data = parts.files[path], data.count <= PartXML.defaultLimit else {
      throw Self.invalid
    }
    items = try SpreadsheetSharedStrings.read(data, maximumItems: 100_000).map(
      SpreadsheetMLText.decode)
  }

  static func label(_ value: String?, in items: [String]) throws -> String {
    guard let value, let i = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)),
      items.indices.contains(i)
    else { throw invalid }
    return items[i]
  }

  /// Elements arrive in closing order. Visit each value once even on large sheets.
  mutating func scan(_ xml: PartXML, collect: Bool = false) throws -> [String: String] {
    var labels: [String: String] = [:]
    var values: [PartXML.Element] = []
    for e in xml.elements {
      if ["v", "is", "f"].contains(e.name) { values.append(e) }
      guard e.name == "c" else { continue }
      defer { values.removeAll(keepingCapacity: true) }
      guard e.attributes["t"] == "s" else { continue }
      guard let address = e.attributes["r"], values.count == 1, let v = values.first,
        v.name == "v", v.namespace == GridParts.main, v.attributes.isEmpty,
        e.body.contains(v.opening.lowerBound), !xml.bytes[v.body].contains(60)
      else { throw Self.invalid }
      let text = try Self.label(v.text, in: items)
      if collect { labels[address] = text }
      count += 1
    }
    return labels
  }

  mutating func removed(_ cell: PartXML.Element) {
    if cell.attributes["t"] == "s" { count -= 1 }
  }

  func finish(_ parts: inout AuthoringParts) throws {
    guard let path else { return }
    let xml = try parts.xml(path)
    guard let root = xml.elements.last, root.name == "sst", root.namespace == GridParts.main,
      count >= 0
    else { throw Self.invalid }
    if let old = root.attributes["count"], old != String(count) {
      try parts.patch(path, [xml.attribute("count", String(count), on: root)])
    }
  }
}
