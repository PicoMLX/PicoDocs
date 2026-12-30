import Foundation

extension Authoring {
  public static func xlsx(_ book: Workbook) throws -> Data {
    let t = book.theme ?? .grove
    try t.validate()
    let sheets = book.sheets
    guard (1...64).contains(sheets.count) else { throw Failure.limit("Use 1–64 worksheets") }
    var pkg = try OOXMLPackageWriter()
    var names = Set<String>()
    var budget = 32_000_000
    let info = sheets.map { (name: $0.name, rows: [[String]]()) }
    var types = XLSXExporter.contentTypes(sheetCount: sheets.count)
    func register(_ path: String, _ suffix: String) {
      types = types.replacingOccurrences(
        of: "</Types>",
        with:
          #"<Override PartName="/\#(path)" ContentType="application/vnd.openxmlformats-officedocument.\#(suffix)+xml"/></Types>"#
      )
    }
    try pkg.addXML("_rels/.rels", XLSXExporter.rootRels)
    let calc = #"<calcPr calcId="0" calcMode="auto" fullCalcOnLoad="1" forceFullCalc="1"/>"#
    try pkg.addXML(
      "xl/workbook.xml",
      XLSXExporter.workbookXML(sheets: info).replacingOccurrences(
        of: "</workbook>", with: calc + "</workbook>"))
    let rels = XLSXExporter.workbookRels(sheetCount: sheets.count).replacingOccurrences(
      of: "</Relationships>",
      with: AuthoringParts.link("styles", "styles", "styles.xml") + "</Relationships>")
    try pkg.addXML("xl/_rels/workbook.xml.rels", rels)
    try pkg.addXML("xl/styles.xml", styles(t))
    register("xl/styles.xml", "spreadsheetml.styles")
    for (offset, sheet) in sheets.enumerated() {
      let i = offset + 1
      let rows = sheet.rows
      guard !sheet.name.isEmpty, sheet.name == XLSXExporter.sanitizeSheetName(sheet.name),
        names.insert(sheet.name.lowercased()).inserted
      else { throw Failure.invalid("Use distinct legal worksheet names up to 31 characters") }
      let count = rows.map(\.count).max() ?? 0
      guard count > 0, rows.count <= 100000 else {
        throw Failure.limit("Use 1–100,000 nonempty rows")
      }
      try XLSXExporter.validateDimensions(rows: rows.count, columns: count)
      let range = "A1:" + XLSXExporter.columnName(count) + String(rows.count)
      var xml =
        #"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">"#
      if sheet.frozenHeader == true {
        xml +=
          #"<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>"#
      }
      if let widths = sheet.widths, !widths.isEmpty {
        guard widths.count <= count else { throw Failure.invalid("More widths than columns") }
        xml += "<cols>"
        for (c, w) in widths.enumerated() {
          guard (1...255).contains(w) else { throw Failure.invalid("Column widths must be 1–255") }
          xml += "<col min=\"\(c+1)\" max=\"\(c+1)\" width=\"\(w)\" customWidth=\"1\"/>"
        }
        xml += "</cols>"
      }
      xml += "<sheetData>"
      let height = sheet.rowHeight ?? 21
      guard (1...409).contains(height) else {
        throw Failure.invalid("Use a row height of 1–409 points")
      }
      for (r, row) in rows.enumerated() {
        try Task.checkCancellation()
        xml += "<row r=\"\(r+1)\" ht=\"\(height)\" customHeight=\"1\">"
        budget -= 80
        for (c, cell) in row.enumerated() {
          let fragment = try cell.xml(
            XLSXExporter.columnName(c + 1) + String(r + 1),
            header: r == 0
              && (sheet.table == true || sheet.frozenHeader == true || sheet.filter == true))
          budget -= max(16, fragment.utf8.count)
          guard budget >= 0 else { throw Failure.limit("Worksheet data exceeds 32 MB") }
          xml += fragment
        }
        xml += "</row>"
      }
      xml += "</sheetData>"
      var links = ""
      if sheet.filter == true && sheet.table != true { xml += "<autoFilter ref=\"\(range)\"/>" }
      if let chart = sheet.chart {
        let plot = try ChartWriter(sheet, chart: chart, theme: t)
        try pkg.addXML("xl/charts/chart\(i).xml", plot.xml())
        try pkg.addXML("xl/drawings/drawing\(i).xml", plot.drawing(row: rows.count + 2))
        try pkg.addXML(
          "xl/drawings/_rels/drawing\(i).xml.rels",
          AuthoringParts.relationships(
            AuthoringParts.link("chart", "chart", "../charts/chart\(i).xml")))
        register("xl/charts/chart\(i).xml", "drawingml.chart")
        register("xl/drawings/drawing\(i).xml", "drawing")
        links += AuthoringParts.link("drawing", "drawing", "../drawings/drawing\(i).xml")
        xml += #"<drawing r:id="drawing"/>"#
      }
      if sheet.table == true {
        let labels = rows[0].compactMap(\.label)
        guard rows.count >= 2, labels.count == count,
          labels.allSatisfy({ !$0.isEmpty && $0.utf16.count <= 255 }),
          Set(labels.map { $0.lowercased() }).count == count
        else { throw Failure.invalid("Tables need unique text headers and at least one data row") }
        let columns = labels.enumerated().map {
          #"<tableColumn id="\#($0.offset+1)" name="\#(OOXMLPackageWriter.escapeAttribute(SpreadsheetMLText.encode($0.element)))"/>"#
        }.joined()
        let table =
          #"<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="\#(i)" name="Table\#(i)" displayName="Table\#(i)" ref="\#(range)" totalsRowShown="0"><autoFilter ref="\#(range)"/><tableColumns count="\#(count)">\#(columns)</tableColumns><tableStyleInfo name="TableStyleMedium4" showRowStripes="1"/></table>"#
        try pkg.addXML("xl/tables/table\(i).xml", table)
        register("xl/tables/table\(i).xml", "spreadsheetml.table")
        links += AuthoringParts.link("table", "table", "../tables/table\(i).xml")
        xml += #"<tableParts count="1"><tablePart r:id="table"/></tableParts>"#
      }
      if !links.isEmpty {
        try pkg.addXML(
          "xl/worksheets/_rels/sheet\(i).xml.rels", AuthoringParts.relationships(links))
      }
      try pkg.addXML("xl/worksheets/sheet\(i).xml", xml + "</worksheet>")
    }
    try pkg.addXML("[Content_Types].xml", types)
    return try pkg.data()
  }
  static func styles(_ theme: Theme) -> String {
    let formats = [0, 164, 10, 165, 4].map {
      #"<xf numFmtId="\#($0)" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>"#
    }.joined()
    return #"""
      <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <numFmts count="2"><numFmt numFmtId="164" formatCode="&quot;$&quot;#,##0.00"/><numFmt numFmtId="165" formatCode="yyyy-mm-dd"/></numFmts>
      <fonts count="2"><font><sz val="11"/><name val="\#(theme.body)"/></font><font><b/><sz val="11"/><color rgb="FF\#(theme.paper)"/><name val="\#(theme.body)"/></font></fonts>
      <fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF\#(theme.ink)"/></patternFill></fill></fills>
      <borders count="1"><border/></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
      <cellXfs count="6">\#(formats)<xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/></cellXfs>
      <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>
      """#
  }
}
