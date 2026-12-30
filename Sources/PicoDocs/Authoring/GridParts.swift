import Foundation

/// Only edit objects whose content type, worksheet reference and relationship
/// all agree. Account for every declared object, including relocated parts.
struct GridParts {
  static let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  static let unsupported = Authoring.Failure.unsupported(
    "Use local worksheet relationships with no shared, external or unreferenced objects")
  private var objects: [String: String] = [:]
  private var relationships: Set<String> = []
  private(set) var drawings: [String: String] = [:]
  private(set) var tables: [String: [String]] = [:]

  private static func links(_ owner: String) -> String {
    let path = owner as NSString
    let dir = path.deletingLastPathComponent
    return (dir.isEmpty ? "" : dir + "/") + "_rels/" + path.lastPathComponent + ".rels"
  }

  init(_ parts: AuthoringParts, package: SpreadsheetPackage) throws {
    let kinds = [
      "application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml": "table",
      "application/vnd.openxmlformats-officedocument.drawing+xml": "drawing",
      "application/vnd.openxmlformats-officedocument.drawingml.chart+xml": "chart",
    ]
    for e in try parts.xml(AuthoringParts.types).elements
    where ["Default", "Override"].contains(e.name) {
      guard let type = e.attributes["ContentType"]?.lowercased() else { throw Self.unsupported }
      if let kind = kinds[type] {
        guard e.name == "Override", let path = e.attributes["PartName"], path.hasPrefix("/"),
          objects.count < 256, objects.updateValue(kind, forKey: String(path.dropFirst())) == nil
        else { throw Self.unsupported }
      } else if [
        "chart", "drawing", "table", "pivot", "externallink", "macroenabled",
        "vbaproject", "calcchain", "comments",
      ].contains(where: { type.contains($0) }) {
        throw Self.unsupported
      }
    }

    let workbookLinks = Self.links(package.workbookPath)
    for path in parts.files.keys {
      guard !path.lowercased().hasSuffix(".bin") else { throw Self.unsupported }
      guard path.lowercased().hasSuffix(".rels") else { continue }
      if path != "_rels/.rels" && path != workbookLinks {
        relationships.insert(path)
        continue
      }
      for link in try parts.xml(path).elements where link.name == "Relationship" {
        guard (link.attributes["TargetMode"] ?? "Internal") == "Internal",
          let type = link.attributes["Type"]?.split(separator: "/").last,
          [
            "officeDocument", "core-properties", "extended-properties", "custom-properties",
            "worksheet", "styles", "theme", "sharedStrings",
          ].contains(String(type))
        else { throw Self.unsupported }
      }
    }
  }

  private mutating func resolve(
    _ owner: String, references: [(PartXML.Element, String)], package: SpreadsheetPackage
  ) throws -> [String: String] {
    guard !references.isEmpty else { return [:] }
    let rels = Self.links(owner)
    guard references.count <= objects.count, relationships.remove(rels) != nil else {
      throw Self.unsupported
    }
    var kinds: [String: String] = [:]
    for (element, kind) in references {
      let ids = element.attributes.filter { $0.key.hasSuffix(":id") }
      guard ids.count == 1, let id = ids.values.first, !id.isEmpty,
        kinds.updateValue(kind, forKey: id) == nil
      else { throw Self.unsupported }
    }
    let result = try package.gridLinks(from: owner, relationships: rels, expected: kinds)
    var paths: [String: String] = [:]
    for (id, path) in result {
      guard let kind = objects.removeValue(forKey: path), kind == kinds[id] else {
        throw Self.unsupported
      }
      paths[path] = kind
    }
    return paths
  }

  mutating func visit(
    _ path: String, xml: PartXML, package: SpreadsheetPackage, parts: AuthoringParts
  ) throws {
    let entries = xml.all("tablePart")
    if !entries.isEmpty || !xml.all("tableParts").isEmpty {
      let list = try xml.one("tableParts")
      guard (1...64).contains(entries.count), list.attributes["count"] == String(entries.count),
        list.namespace == Self.main,
        entries.allSatisfy({
          $0.namespace == Self.main && list.body.contains($0.opening.lowerBound)
        })
      else { throw Self.unsupported }
    }
    let drawing = xml.all("drawing")
    guard drawing.count <= 1, drawing.allSatisfy({ $0.namespace == Self.main }) else {
      throw Self.unsupported
    }
    let references = entries.map { ($0, "table") } + drawing.map { ($0, "drawing") }
    let linked = try resolve(path, references: references, package: package)
    tables[path] = linked.filter { $0.value == "table" }.keys.sorted()
    for (file, kind) in linked where kind == "drawing" {
      let drawing = try parts.xml(file)
      let charts = drawing.elements.filter { $0.name == "chart" }
      guard !charts.isEmpty, charts.count <= 64,
        charts.allSatisfy({ $0.namespace == GridChart.namespace })
      else { throw Self.unsupported }
      _ = try resolve(file, references: charts.map { ($0, "chart") }, package: package)
      drawings[path] = file
    }
  }

  func check() throws {
    guard objects.isEmpty, relationships.isEmpty else { throw Self.unsupported }
  }
}
