import Foundation

extension AuthoringParts {
  /// Edit a single-series PicoDocs plot, verifying both representations before mutation.
  mutating func chartPoint(_ slide: String, point: Int, expected: Double, value: Double) throws {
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
    let series = try chart.one("c:ser")
    let ref = try chart.one("c:numRef", in: chart.one("c:val", in: series))
    let cache = try chart.one("c:numCache", in: ref)
    let points = chart.all("c:pt", in: cache)
    guard links == 2, chart.all("c:barChart").count == 1,
      chart.all("c:f").count == 2, chart.all("c:extLst").isEmpty,
      (1...100).contains(points.count), point <= points.count,
      try chart.one("c:ptCount", in: cache).attributes["val"] == String(points.count),
      try chart.one("c:f", in: ref).text == "'Series'!$B$2:$B$\(points.count+1)",
      try chart.one("c:f", in: chart.one("c:cat", in: series)).text
        == "'Series'!$A$2:$A$\(points.count+1)"
    else { throw invalid }
    let inputs = try Authoring.formulaTargets(in: data)
    guard inputs.count == points.count else { throw invalid }
    for (i, item) in points.enumerated() {
      guard item.attributes["idx"] == String(i), inputs[i].sheet == "Series",
        inputs[i].cell == "B\(i+2)",
        case .number(let n) = inputs[i].content, try Double(chart.one("c:v", in: item).text) == n
      else { throw invalid }
    }
    let original = try chart.one("c:v", in: points[point - 1])
    guard Double(original.text) == expected else { throw Failure.stale("Refresh the chart values") }
    let updated = try Authoring.editFormulas(
      [
        .init(
          sheet: "Series", cell: "B\(point+1)", expected: .number(expected), value: .number(value))
      ], in: data)
    try patch(path, [.init(range: original.body, replacement: String(value))])
    files[book] = updated
  }
}
