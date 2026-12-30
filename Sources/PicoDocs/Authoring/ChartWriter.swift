import Foundation

struct ChartWriter {
  let sheet: Authoring.Sheet, chart: Authoring.Chart, theme: Authoring.Theme
  init(_ sheet: Authoring.Sheet, chart: Authoring.Chart, theme: Authoring.Theme) throws {
    try Authoring.checkText(chart.title, limit: 256)
    guard (2...1001).contains(sheet.rows.count), min(chart.labels, chart.values) > 0,
      sheet.rows.allSatisfy({ $0.count >= max(chart.labels, chart.values) }),
      sheet.rows.dropFirst().allSatisfy({
        ($0[chart.labels - 1].label?.utf8.count ?? 1025) <= 1024
          && $0[chart.values - 1].numeric?.isFinite == true
      })
    else {
      throw Authoring.Failure.invalid(
        "Chart needs a header and 1–1000 text labels and numeric values")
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
      <c:plotArea><c:layout/><c:barChart><c:barDir val="col"/><c:grouping val="clustered"/><c:ser><c:idx val="0"/><c:order val="0"/><c:spPr>\#(Authoring.solid(theme.ink))</c:spPr>
      <c:cat>\#(points(chart.labels,"str"))</c:cat><c:val>\#(points(chart.values,"num"))</c:val></c:ser>
      <c:dLbls>\#(labels)<c:showVal val="1"/></c:dLbls><c:axId val="10"/><c:axId val="20"/></c:barChart>
      <c:catAx><c:axId val="10"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="b"/><c:tickLblPos val="nextTo"/>\#(labels)<c:crossAx val="20"/></c:catAx>
      <c:valAx><c:axId val="20"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="l"/><c:majorGridlines/><c:tickLblPos val="nextTo"/>\#(labels)<c:crossAx val="10"/><c:crossBetween val="between"/></c:valAx>
      </c:plotArea><c:plotVisOnly val="1"/></c:chart>\#(extra)</c:chartSpace>
      """#
  }
}

extension Authoring {
  public struct Plot: Codable, Sendable {
    public var title: String
    public var labels: [String]
    public var values: [Double]
    public init(_ title: String, labels: [String], values: [Double]) {
      self.title = title
      self.labels = labels
      self.values = values
    }
    func writer(_ theme: Theme) throws -> ChartWriter {
      guard labels.count == values.count, labels.count <= 100 else {
        throw Failure.invalid("Match each chart label to a value, up to 100")
      }
      let rows: [[Cell]] =
        [[.text("Category"), .text("Value")]]
        + zip(labels, values).map { [.text($0), .number($1)] }
      return try ChartWriter(.init("Series", rows: rows), chart: .init(title), theme: theme)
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
