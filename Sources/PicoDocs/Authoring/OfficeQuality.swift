import Foundation

extension Authoring {
  public struct QualityReport: Codable, Sendable {
    public enum Code: String, Codable, Sendable {
      case overlap, smallText, lowContrast, missingAlt, missingRelationship, missingPart
      case duplicateID, staleFormula, calculationUnchecked
    }
    public struct Finding: Codable, Sendable {
      public let code: Code
      public let location: String
    }
    public private(set) var findings = [Finding]()
    public private(set) var truncated = false

    mutating func add(_ code: Code, _ location: String) {
      guard findings.count < 128 else {
        truncated = true
        return
      }
      findings.append(.init(code: code, location: String(location.prefix(180))))
    }
  }

  /// Run authoring validation, slide readability and post-export checks in one transaction.
  public static func createChecked(_ request: Request, assets: Assets = [:]) throws -> (
    data: Data, report: QualityReport
  ) {
    let spec = try request.brand?.applying(to: request) ?? request
    let data = try create(spec, assets: assets)
    var report = try qualityReport(in: data, format: spec.format)
    if spec.format == .pptx || spec.format == .potx {
      let deck: Presentation
      switch spec.content {
      case .presentation(let value): deck = value
      case .markdown(let value): deck = try .init(markdown: value)
      default: throw Failure.unsupported("Expected a presentation")
      }
      let slides = try canvases(deck, assets)
      for warning in layoutWarnings(slides) {
        report.add(
          warning.reason == .smallText ? .smallText : .overlap,
          "slide \(warning.slide), item \(warning.item)"
            + (warning.other.map { ", item \($0)" } ?? ""))
      }
      for (s, page) in slides.enumerated() {
        try Task.checkCancellation()
        var panels = [(Frame, String)]()
        for (index, item) in page.items.enumerated() {
          if case .table(_, let rows, let size) = item {
            for (i, row) in rows.enumerated() {
              let foreground = i == 0 ? page.theme.paper : page.theme.ink
              let background =
                i == 0 ? page.theme.ink : i % 2 == 1 ? page.theme.tint : page.theme.paper
              for (j, cell) in row.enumerated() where !cell.isEmpty {
                if lowContrast(foreground, background, size: size, bold: i == 0 || j == 0) {
                  report.add(
                    .lowContrast, "slide \(s+1), item \(index+1), row \(i+1), column \(j+1)")
                }
              }
            }
            continue
          }
          guard case .box(let f, let fill, let text, _, let size, let color, let bold) = item else {
            continue
          }
          if let fill { panels.append((f, fill)) }
          guard !text.isEmpty else { continue }
          let back =
            panels.last { other, _ in
              other.x <= f.x && other.y <= f.y && other.x + other.width >= f.x + f.width
                && other.y + other.height >= f.y + f.height
            }?.1 ?? page.background
          if lowContrast(color, back, size: size, bold: bold) {
            report.add(.lowContrast, "slide \(s+1), item \(index+1)")
          }
        }
      }
    }
    return (data, report)
  }

  private static func lowContrast(_ color: String, _ back: String, size: Double, bold: Bool) -> Bool
  {
    let a = luminance(color)
    let b = luminance(back)
    let required = size >= 18 || (bold && size >= 14) ? 3.0 : 4.5
    return (max(a, b) + 0.05) / (min(a, b) + 0.05) < required
  }

  private static func luminance(_ rgb: String) -> Double {
    let bits = Int(rgb, radix: 16) ?? 0
    func channel(_ shift: Int) -> Double {
      let n = Double((bits >> shift) & 255) / 255
      return n <= 0.04045 ? n / 12.92 : pow((n + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
  }

  /// Audit local relationships and common accessibility errors without resolving external URLs.
  public static func qualityReport(in data: Data, format: Format) throws -> QualityReport {
    let root: String
    switch format {
    case .docx: root = WordEditor.documentPath
    case .pptx, .potx: root = "ppt/presentation.xml"
    case .xlsx: root = "xl/workbook.xml"
    default: throw Failure.unsupported("Quality checks cover DOCX, XLSX, PPTX and POTX")
    }
    let parts = try AuthoringParts(data)
    var report = QualityReport()
    for required in [root, "_rels/.rels", AuthoringParts.types] where parts.files[required] == nil {
      report.add(.missingPart, required)
    }
    var budget = 1_000_000
    var ids = [String: Set<String>]()
    let paths = parts.files.keys.sorted()
    guard paths.allSatisfy({ $0.utf8.count <= 1024 }) else {
      throw Failure.limit("Shorten package paths")
    }
    let canonical = Set(paths.map(PowerPointPackage.canonicalPartPath))
    var hasRoot = false
    for path in paths where path.hasSuffix(".rels") {
      try Task.checkCancellation()
      let base = ((path as NSString).deletingLastPathComponent as NSString)
        .deletingLastPathComponent
      let links = try parts.xml(path)
      var seen = Set<String>()
      for link in links.all("Relationship") {
        budget -= 1
        guard budget >= 0 else { throw Failure.limit("Too many Office relationships") }
        guard let id = link.attributes["Id"], !id.isEmpty, let target = link.attributes["Target"],
          !target.isEmpty
        else {
          report.add(.missingRelationship, path)
          continue
        }
        if !seen.insert(id).inserted { report.add(.duplicateID, path) }
        if link.attributes["TargetMode"] == "External" { continue }
        let raw = String(target.prefix(while: { $0 != "#" }))
        let destination = PowerPointConverter.resolvePartPath(raw, relativeTo: base)
        if path == "_rels/.rels", link.attributes["Type"]?.hasSuffix("/officeDocument") == true,
          destination == root
        {
          hasRoot = true
        }
        if !canonical.contains(destination) { report.add(.missingPart, path + " → " + destination) }
      }
      ids[path] = seen
    }
    if !hasRoot { report.add(.missingRelationship, "_rels/.rels → " + root) }
    for path in paths where path.hasSuffix(".xml") {
      try Task.checkCancellation()
      guard let bytes = parts.files[path] else { continue }
      let rels = ids[PowerPointTextEditor.rels(path)] ?? []
      try OOXMLSourceXML.scan(
        bytes, unsupported: Failure.unsupported("Expected UTF-8 Office XML"), textElements: []
      ) { e, ancestors, end in
        guard !end else { return }
        budget -= 1
        guard budget >= 0 else {
          throw Failure.limit("Quality inspection exceeds one million nodes")
        }
        for key in ["r:id", "r:link", "r:embed"] {
          if let id = e.attributes[key], !rels.contains(id) {
            report.add(.missingRelationship, path + " " + id)
          }
        }
        if e.qualifiedName == "wp:docPr"
          || (e.qualifiedName == "xdr:cNvPr" && ancestors.last?.qualifiedName == "xdr:nvPicPr")
          || (e.qualifiedName == "p:cNvPr" && ancestors.last?.qualifiedName == "p:nvPicPr")
        {
          if (e.attributes["descr"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            report.add(.missingAlt, path + " " + (e.attributes["id"] ?? ""))
          }
        }
      }
    }
    if format == .xlsx {
      do {
        try checkFormulaCaches(data, report: &report)
      } catch is CancellationError { throw CancellationError() } catch {
        report.add(.calculationUnchecked, root)
      }
    }
    return report
  }
}
