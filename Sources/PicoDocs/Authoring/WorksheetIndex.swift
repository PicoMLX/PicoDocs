import Foundation

/// Physical XML locations keyed by logical, one-based Excel coordinates.
/// Omitted rows and cells never require allocating a rectangle of XML elements.
struct WorksheetIndex {
  typealias Element = PartXML.Element
  struct Row {
    let element: Element
    let cells: [(column: Int, element: Element)]
  }
  let body: Element
  let width, height: Int
  let rows: [Int: Row]
  let dimension: Element?

  init(_ xml: PartXML) throws {
    let invalid = Authoring.Failure.unsupported(
      "Use ordered worksheet rows and cells with explicit, unique A1 coordinates")
    body = try xml.one("sheetData")
    var result = [Int: Row]()
    var last = 0
    var right = 0
    var cells: [(column: Int, element: Element)] = []
    var current: Int?
    for e in xml.elements {
      switch e.name {
      case "c":
        guard let ref = e.attributes["r"], ref.utf8.count <= 10,
          let cell = SpreadsheetCellAddress(reference: ref),
          ref == XLSXExporter.columnName(cell.column + 1) + String(cell.row),
          current == nil || current == Int(cell.row),
          (cells.last?.column ?? 0) < cell.column + 1,
          ["inlineStr", "s", "b", "n", "d"].contains(e.attributes["t"] ?? "n")
        else { throw invalid }
        current = Int(cell.row)
        right = max(right, cell.column + 1)
        cells.append((cell.column + 1, e))
      case "row":
        guard let r = e.attributes["r"].flatMap(Int.init), r > last, r <= 100_000,
          current == nil || current == r, body.body.contains(e.opening.lowerBound),
          cells.allSatisfy({ e.body.contains($0.element.opening.lowerBound) })
        else { throw invalid }
        last = r
        result[r] = Row(element: e, cells: cells)
        cells = []
        current = nil
      default: break
      }
    }
    guard cells.isEmpty else { throw invalid }
    let dimensions = xml.all("dimension")
    guard dimensions.count <= 1 else { throw invalid }
    dimension = dimensions.first
    if let dimension {
      guard let ref = dimension.attributes["ref"], ref.utf8.count <= 21 else { throw invalid }
      let region = try GridRegion(
        ref.contains(":") ? ref : ref + ":" + ref, width: 16384, height: 100_000)
      last = max(last, region.rows.upperBound)
      right = max(right, region.columns.upperBound)
    }
    guard last > 0, right > 0 else { throw invalid }
    try XLSXExporter.validateDimensions(rows: last, columns: right)
    height = last
    width = right
    rows = result
  }

  func insertionPoint(before row: Int) -> Int {
    let index = rows.keys.filter { $0 >= row }.min()
    return index.flatMap { rows[$0]?.element.range.lowerBound } ?? body.body.upperBound
  }
}
