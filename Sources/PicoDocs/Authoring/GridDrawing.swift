import Foundation

extension GridShift {
  /// DrawingML marker coordinates start at zero. Keep offsets, shape IDs,
  /// dimensions and graphic frame XML intact.
  func moveChartAnchors(_ path: String, parts: inout AuthoringParts) throws {
    let invalid = Authoring.Failure.unsupported(
      "Use native chart frames anchored to one or two cells, without other drawing objects")
    let ns = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
    guard let data = parts.files[path] else { throw invalid }
    let xml = try PartXML(data, textElements: ["row", "col", "rowOff", "colOff"])
    let anchors = xml.elements.filter { $0.name == "oneCellAnchor" || $0.name == "twoCellAnchor" }
    guard (1...64).contains(anchors.count),
      xml.elements.last?.name == "wsDr", xml.elements.last?.namespace == ns,
      xml.elements.filter({ $0.name == "chart" }).count == anchors.count,
      xml.elements.filter({ $0.name == "graphicFrame" }).count == anchors.count,
      !xml.elements.contains(where: {
        ["absoluteAnchor", "sp", "cxnSp", "grpSp", "pic", "AlternateContent", "extLst"].contains(
          $0.name)
      })
    else { throw invalid }
    var edits: [Splice] = []
    for anchor in anchors {
      try Task.checkCancellation()
      guard anchor.namespace == ns, (anchor.attributes["editAs"] ?? "twoCell") == "twoCell" else {
        throw invalid
      }
      let frame = try xml.one(anchor.qualified("graphicFrame"), in: anchor)
      guard
        xml.elements.filter({ $0.name == "chart" && frame.body.contains($0.opening.lowerBound) })
          .count == 1
      else { throw invalid }
      func marker(_ end: String) throws -> ((Int, Int64), (Int, Int64)) {
        let parent = try xml.one(anchor.qualified(end), in: anchor)
        func coordinate(_ axis: String, limit: Int) throws -> (Int, Int64) {
          let item = try xml.one(parent.qualified(axis), in: parent)
          guard item.namespace == ns, let position = Int(item.text), (0..<limit).contains(position)
          else { throw invalid }
          let off = try xml.one(parent.qualified(axis + "Off"), in: parent)
          guard off.namespace == ns, let offset = Int64(off.text) else { throw invalid }
          guard (axis == "row") == rows else { return (position, offset) }
          // A marker on the deleted line stays on its successor.
          let next =
            position + (position >= index - 1 && (delta > 0 || position >= index) ? delta : 0)
          guard next < limit else { throw invalid }
          if position != next { edits.append(.init(range: item.body, replacement: String(next))) }
          return (next, offset)
        }
        return (try coordinate("col", limit: 16384), try coordinate("row", limit: 1_048_576))
      }
      let from = try marker("from")
      if anchor.name == "twoCellAnchor" {
        let to = try marker("to")
        guard to.0 > from.0, to.1 > from.1 else { throw invalid }
      }
    }
    if !edits.isEmpty { try parts.patch(path, edits) }
  }
}
