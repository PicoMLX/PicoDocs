import Foundation

extension AuthoringParts {
  /// Edit a PicoDocs plot, verifying both representations before mutation.
  mutating func chartPoint(
    _ slide: String, seriesNumber: Int? = nil, point: Int, expected: Double, value: Double
  ) throws {
    let invalid = Failure.unsupported(
      "Use a single, unshared column chart with a local Series workbook")
    guard value.isFinite, expected.isFinite, (1...100).contains(point) else {
      throw Failure.invalid("Use finite values and a one-based chart point")
    }
    func linkedPart(_ owner: String, id: String, kind: String, directory: String) throws -> String {
      let links = try xml(PowerPointTextEditor.rels(owner)).all("Relationship").filter {
        $0.attributes["Id"] == id
      }
      guard links.count == 1, let link = links.first,
        link.attributes["TargetMode"] == nil,
        link.attributes["Type"]?.hasSuffix("/" + kind) == true,
        let target = link.attributes["Target"], target.hasPrefix("../" + directory + "/"),
        target.split(separator: "/").count == 3
      else { throw invalid }
      return "ppt/" + String(target.dropFirst(3))
    }
    guard let id = try xml(slide).one("c:chart").attributes["r:id"] else { throw invalid }
    let path = try linkedPart(slide, id: id, kind: "chart", directory: "charts")
    guard let bytes = files[path] else { throw invalid }
    let chart = try PartXML(bytes, textElements: ["f", "v"])
    guard let external = try chart.one("c:externalData").attributes["r:id"] else { throw invalid }
    let book = try linkedPart(path, id: external, kind: "package", directory: "embeddings")
    guard book.hasSuffix(".xlsx"), let data = files[book] else { throw invalid }
    // Duplicated slides may share the chart or embedded workbook.
    var links = 0
    for name in files.keys where name.hasSuffix(".rels") {
      let base = ((name as NSString).deletingLastPathComponent as NSString)
        .deletingLastPathComponent
      for link in try xml(name).all("Relationship")
      where link.attributes["TargetMode"] != "External" {
        guard let target = link.attributes["Target"] else { throw invalid }
        let resolved = PowerPointConverter.resolvePartPath(target, relativeTo: base)
        if resolved == path || resolved == book { links += 1 }
      }
    }
    let series = chart.all("c:ser", in: try chart.one("c:barChart"))
    let selected = seriesNumber ?? 1
    // Legacy one-series charts omit the worksheet header reference.
    let named = series.count > 1 || series.first.map { !chart.all("c:tx", in: $0).isEmpty } == true
    guard links == 2, (1...6).contains(series.count), selected > 0, selected <= series.count,
      series.count == 1 || seriesNumber != nil,
      chart.all("c:ser").count == series.count,
      chart.all("c:f").count == (named ? 3 : 2) * series.count,
      chart.all("c:extLst").isEmpty, chart.elements.count <= 6000
    else { throw invalid }
    let inputs = try Authoring.formulaTargets(in: data)
    var cells: [String: Double] = [:]
    for input in inputs {
      guard input.sheet == "Series", case .number(let n) = input.content,
        cells.updateValue(n, forKey: input.cell) == nil
      else { throw invalid }
    }
    var target: PartXML.Element?
    for (index, item) in series.enumerated() {
      let column = XLSXExporter.columnName(index + 2)
      let ref = try chart.one("c:numRef", in: chart.one("c:val", in: item))
      let cache = try chart.one("c:numCache", in: ref)
      let points = chart.all("c:pt", in: cache)
      let values = chart.all("c:v", in: cache)
      guard (1...100).contains(points.count), point <= points.count, values.count == points.count,
        points.count * series.count == cells.count,
        try chart.one("c:idx", in: item).attributes["val"] == String(index),
        try chart.one("c:order", in: item).attributes["val"] == String(index),
        try chart.one("c:ptCount", in: cache).attributes["val"] == String(points.count),
        try chart.one("c:f", in: ref).text == "'Series'!$\(column)$2:$\(column)$\(points.count+1)",
        try chart.one("c:f", in: chart.one("c:cat", in: item)).text
          == "'Series'!$A$2:$A$\(points.count+1)"
      else { throw invalid }
      if named {
        guard try chart.one("c:f", in: chart.one("c:tx", in: item)).text == "'Series'!$\(column)$1"
        else { throw invalid }
      }
      for (i, value) in values.enumerated() {
        guard points[i].attributes["idx"] == String(i),
          points[i].body.contains(value.opening.lowerBound),
          let number = Double(value.text), cells["\(column)\(i+2)"] == number
        else { throw invalid }
      }
      if index + 1 == selected { target = values[point - 1] }
    }
    guard let original = target else { throw invalid }
    let column = XLSXExporter.columnName(selected + 1)
    guard Double(original.text) == expected else { throw Failure.stale("Refresh the chart values") }
    let updated = try Authoring.editFormulas(
      [
        .init(
          sheet: "Series", cell: "\(column)\(point+1)", expected: .number(expected),
          value: .number(value))
      ], in: data)
    try patch(path, [.init(range: original.body, replacement: String(value))])
    files[book] = updated
  }
}
