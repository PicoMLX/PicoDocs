import Foundation

struct ChartWriter {
  let sheet: Authoring.Sheet, chart: Authoring.Chart, theme: Authoring.Theme
  private let namedSeries: Bool
  init(_ sheet: Authoring.Sheet, chart: Authoring.Chart, theme: Authoring.Theme, namedSeries: Bool = false) throws {
    try Authoring.checkText(chart.title, limit: 256)
    guard (chart.additionalValues?.count ?? 0) <= 5 else {
      throw Authoring.Failure.limit("Use at most six chart series")
    }
    let columns = [chart.values] + (chart.additionalValues ?? [])
    guard (2...1001).contains(sheet.rows.count), chart.labels > 0,
      columns.count <= 6, Set(columns).count == columns.count,
      columns.allSatisfy({ $0 > 0 && $0 != chart.labels }),
      sheet.rows.allSatisfy({ row in
        row.count >= chart.labels && columns.allSatisfy { $0 <= row.count }
      }),
      sheet.rows.dropFirst().allSatisfy({ row in
        (row[chart.labels - 1].label?.utf8.count ?? 1025) <= 1024
          && columns.allSatisfy { row[$0 - 1].numeric?.isFinite == true }
      })
    else {
      throw Authoring.Failure.invalid(
        "Chart needs 1–1000 text labels and 1–6 distinct numeric columns")
    }
    self.namedSeries = namedSeries || columns.count > 1
    if self.namedSeries {
      // Category text is copied into every series cache. Reserve headroom
      // below the chart XML part limit for point markup and numeric caches.
      let bytes = sheet.rows.dropFirst().reduce(0) {
        $0 + Self.escape($1[chart.labels - 1].label ?? "").utf8.count
      }
      guard bytes * columns.count <= 12 << 20 else {
        throw Authoring.Failure.limit("Reduce the repeated chart labels to 12 MiB")
      }
      for column in columns {
        guard let name = sheet.rows[0][column - 1].label, !name.isEmpty, name.utf8.count <= 1024
        else { throw Authoring.Failure.invalid("Give each chart series a short text header") }
      }
    }
    self.sheet = sheet
    self.chart = chart
    self.theme = theme
  }
  func drawing(row: Int) -> String {
    #"""
    <xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
    <xdr:oneCellAnchor><xdr:from><xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\#(row)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:ext cx="6200000" cy="3487500"/>
    <xdr:graphicFrame macro=""><xdr:nvGraphicFramePr><xdr:cNvPr id="2" name="Chart"/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr><xdr:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></xdr:xfrm>
    <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" r:id="chart"/></a:graphicData></a:graphic>
    </xdr:graphicFrame><xdr:clientData/></xdr:oneCellAnchor></xdr:wsDr>
    """#
  }
  // XML normalizes literal CR to LF, unlike a character reference.
  static func escape(_ value: String) -> String {
    OOXMLPackageWriter.escape(value).replacingOccurrences(of: "\r", with: "&#13;")
  }

  func xml(embedded: Bool = false) -> String {
    let escape = Self.escape
    func points(_ column: Int, _ kind: String) -> String {
      let letter = XLSXExporter.columnName(column)
      let reference =
        "'" + sheet.name.replacingOccurrences(of: "'", with: "''")
        + "'!$\(letter)$2:$\(letter)$\(sheet.rows.count)"
      var cache = kind == "num" ? "<c:formatCode>General</c:formatCode>" : ""
      cache += "<c:ptCount val=\"\(sheet.rows.count-1)\"/>"
      for (i, row) in sheet.rows.dropFirst().enumerated() {
        let cell = row[column - 1]
        let value = cell.label ?? String(cell.numeric ?? 0)
        cache += "<c:pt idx=\"\(i)\"><c:v>\(escape(value))</c:v></c:pt>"
      }
      return
        "<c:\(kind)Ref><c:f>\(escape(reference))</c:f><c:\(kind)Cache>\(cache)</c:\(kind)Cache></c:\(kind)Ref>"
    }
    let columns = [chart.values] + (chart.additionalValues ?? [])
    let multi = columns.count > 1
    let palette = [theme.ink, theme.accent, "C26A29", "5573B0", "7F548E", "70863F"]
    let line = chart.kind == .line
    let bar = chart.kind == .bar
    let opening = line ? #"<c:lineChart><c:grouping val="standard"/>"#
      : #"<c:barChart><c:barDir val="\#(bar ? "bar" : "col")"/><c:grouping val="clustered"/>"#
    let closing = line ? "</c:lineChart>" : "</c:barChart>"
    let categories = points(chart.labels, "str")
    let series = columns.enumerated().map { i, column in
      var heading = ""
      if namedSeries {
        let reference =
          "'" + sheet.name.replacingOccurrences(of: "'", with: "''") + "'!$"
          + XLSXExporter.columnName(column) + "$1"
        let name = sheet.rows[0][column - 1].label ?? ""
        heading =
          #"<c:tx><c:strRef><c:f>\#(escape(reference))</c:f><c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>\#(escape(name))</c:v></c:pt></c:strCache></c:strRef></c:tx>"#
      }
      let fill = Authoring.solid(palette[i])
      let style = line ? #"<a:ln w="28575">\#(fill)</a:ln>"# : fill
      let marker = line ? #"<c:marker><c:symbol val="circle"/><c:size val="5"/></c:marker>"# : ""
      return
        #"<c:ser><c:idx val="\#(i)"/><c:order val="\#(i)"/>\#(heading)<c:spPr>\#(style)</c:spPr>\#(marker)<c:cat>\#(categories)</c:cat><c:val>\#(points(column,"num"))</c:val></c:ser>"#
    }.joined()
    let legend =
      namedSeries ? #"<c:legend><c:legendPos val="b"/><c:layout/><c:overlay val="0"/></c:legend>"# : ""
    // Apple importers may suppress both axes when tick-label position
    // and axis visibility are left implicit.
    let size = embedded ? 1600 : 1100
    let labels =
      #"<c:txPr><a:bodyPr/><a:lstStyle/><a:p><a:pPr><a:defRPr sz="\#(size)"/></a:pPr><a:endParaRPr lang="en-US"/></a:p></c:txPr>"#
    let extra =
      embedded ? #"<c:externalData r:id="data"><c:autoUpdate val="0"/></c:externalData>"# : ""
    return #"""
      <c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <c:chart><c:title><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>\#(escape(chart.title))</a:t></a:r></a:p></c:rich></c:tx></c:title>
      <c:plotArea><c:layout/>\#(opening)\#(series)
      <c:dLbls>\#(labels)<c:showVal val="\#(multi ? 0 : 1)"/></c:dLbls><c:axId val="10"/><c:axId val="20"/>\#(closing)
      <c:catAx><c:axId val="10"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="\#(bar ? "l" : "b")"/><c:tickLblPos val="nextTo"/>\#(labels)<c:crossAx val="20"/></c:catAx>
      <c:valAx><c:axId val="20"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="\#(bar ? "b" : "l")"/><c:majorGridlines/><c:tickLblPos val="nextTo"/>\#(labels)<c:crossAx val="10"/><c:crossBetween val="between"/></c:valAx>
      </c:plotArea>\#(legend)<c:plotVisOnly val="1"/></c:chart>\#(extra)</c:chartSpace>
      """#
  }
}

extension Authoring {
  public struct Plot: Codable, Sendable {
    public var title: String
    public struct Series: Codable, Sendable {
      public var name: String
      public var values: [Double]
      public init(_ name: String, values: [Double]) {
        self.name = name
        self.values = values
      }
    }
    public var firstSeries: String?
    public var additional: [Series]?
    public var labels: [String]
    public var values: [Double]
    public init(_ title: String, labels: [String], values: [Double], firstSeries: String? = nil, additional: [Series]? = nil) {
      self.firstSeries = firstSeries
      self.additional = additional
      self.title = title
      self.labels = labels
      self.values = values
    }
    func writer(_ theme: Theme) throws -> ChartWriter {
      guard labels.count == values.count, labels.count <= 100 else {
        throw Failure.invalid("Match each chart label to a value, up to 100")
      }
      let more = additional ?? []
      guard more.count <= 5, more.allSatisfy({ $0.values.count == labels.count }) else {
        throw Failure.invalid("Use up to six equal-length series")
      }
      let series = [Series(firstSeries ?? "Value", values: values)] + more
      var rows: [[Cell]] = [[.text("Category")] + series.map { .text($0.name) }]
      for i in labels.indices {
        rows.append([.text(labels[i])] + series.map { .number($0.values[i]) })
      }
      let chart = Chart(title, additionalValues: more.indices.map { $0 + 3 })
      return try ChartWriter(
        .init("Series", rows: rows), chart: chart, theme: theme, namedSeries: firstSeries != nil)
    }
  }
}

extension ChartWriter {
  func install(in package: inout OOXMLPackageWriter, types: inout String, number: Int) throws
    -> String
  {
    let name = "chart\(number)"
    let book = "data\(number).xlsx"
    try package.addXML("ppt/charts/\(name).xml", xml(embedded: true))
    try package.addData("ppt/embeddings/" + book, Authoring.xlsx(.init([sheet], theme: theme)))
    let rel = AuthoringParts.link("data", "package", "../embeddings/" + book)
    try package.addXML("ppt/charts/_rels/\(name).xml.rels", AuthoringParts.relationships(rel))
    types = types.replacingOccurrences(
      of: "</Types>",
      with:
        #"<Override PartName="/ppt/charts/\#(name).xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/><Override PartName="/ppt/embeddings/\#(book)" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"/></Types>"#
    )
    return AuthoringParts.link("chart", "chart", "../charts/\(name).xml")
  }
}
