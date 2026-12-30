import Foundation

extension Authoring {
  public static func pptx(_ deck: Presentation, assets: Assets = [:]) throws -> Data {
    try powerPoint(deck, assets: assets)
  }
  static func powerPoint(_ deck: Presentation, assets: Assets, master: PowerPointMaster? = nil, template: Bool = false) throws -> Data {
    let deck = try deck.paginated()
    let pages = try canvases(deck, assets)
    let design = try master.map { try OfficeMaster($0, deck: deck, assets: assets, template: template) }
    let slides = pages.map { page in
      PPTXExporter.Slide(
        title: "", body: [],
        notes: page.notes.map { $0.components(separatedBy: "\n").map { .init(text: $0) } },
        canvas: page)
    }
    return try PPTXExporter.package(slides, result: ConverterResult(sections: []), master: design)
  }
  static func solid(_ color: String) -> String {
    "<a:solidFill><a:srgbClr val=\"\(color)\"/></a:solidFill>"
  }
  static func paragraphs(
    _ text: String, _ font: String, _ size: Double, _ color: String, _ bold: Bool
  ) -> String {
    text.components(separatedBy: "\n").map {
      "<a:p><a:pPr><a:buNone/></a:pPr><a:r><a:rPr sz=\"\(Int(size*100))\" b=\"\(bold ? 1:0)\">\(solid(color))<a:latin typeface=\"\(font)\"/></a:rPr><a:t>\(OOXMLPackageWriter.escape($0))</a:t></a:r></a:p>"
    }.joined()
  }
  static func pictureXML(_ media: Media, _ placement: Placement, id: Int, link: String) -> String {
    let x = Int(placement.cropX * 100000)
    let y = Int(placement.cropY * 100000)
    return """
      <p:pic><p:nvPicPr><p:cNvPr id="\(id)" name="Picture \(id)" descr="\(OOXMLPackageWriter.escapeAttribute(media.asset.alt ?? ""))"/><p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr><p:nvPr/></p:nvPicPr>
      <p:blipFill><a:blip r:embed="\(link)"/><a:srcRect l="\(x)" r="\(x)" t="\(y)" b="\(y)"/><a:stretch><a:fillRect/></a:stretch></p:blipFill>
      <p:spPr><a:xfrm>\(placement.frame.transform)</a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:pic>
      """
  }
}
extension Authoring.Frame {
  var transform: String {
    "<a:off x=\"\(Int(x*12700))\" y=\"\(Int(y*12700))\"/><a:ext cx=\"\(Int(width*12700))\" cy=\"\(Int(height*12700))\"/>"
  }
}
extension Authoring.Canvas {
  var officeTheme: String {
    PPTXTemplates.theme.replacingOccurrences(of: "4472C4", with: theme.accent)
      .replacingOccurrences(of: "44546A", with: theme.ink)
      .replacingOccurrences(of: "E7E6E6", with: theme.tint)
      .replacingOccurrences(of: "\"Calibri Light\"", with: "\"\(theme.heading)\"")
      .replacingOccurrences(of: "\"Calibri\"", with: "\"\(theme.body)\"")
  }
  // The same item index is used for the shape and its slide-local relationship.
  static func pictureLink(_ index: Int) -> String { "picture\(index)" }
  func xml(layout: OfficeMaster.Layout? = nil, inheritBackground: Bool = false) -> String {
    var body = ""
    for (index, item) in items.enumerated() {
      let id = index + 2
      switch item {
      case .picture(let media, let placement):
        body += Authoring.pictureXML(media, placement, id: id, link: Self.pictureLink(index))
      case .box(let f, let fill, let text, let font, let size, let color, let bold):
        if layout?.artwork(index) == true { continue }
        let marker = layout?.placeholder(index) ?? ""
        let transform = marker.isEmpty ? "<a:xfrm>\(f.transform)</a:xfrm>" : ""
        body += """
          <p:sp><p:nvSpPr><p:cNvPr id="\(id)" name="\(bold ? "Heading":"Shape") \(id)"/><p:cNvSpPr/><p:nvPr>\(marker)</p:nvPr></p:nvSpPr>
          <p:spPr>\(transform)<a:prstGeom prst="rect"><a:avLst/></a:prstGeom>\(fill.map(Authoring.solid) ?? "<a:noFill/>")<a:ln><a:noFill/></a:ln></p:spPr>
          """
        if !text.isEmpty {
          body +=
            "<p:txBody><a:bodyPr wrap=\"square\" lIns=\"0\" rIns=\"0\" tIns=\"0\" bIns=\"0\" anchor=\"t\"><a:normAutofit/></a:bodyPr><a:lstStyle/>\(Authoring.paragraphs(text,font,size,color,bold))</p:txBody>"
        }
        body += "</p:sp>"
      case .chart(let f, _):
        body +=
          #"<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="\#(id)" name="Chart"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr><p:xfrm>\#(f.transform)</p:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" r:id="chart"/></a:graphicData></a:graphic></p:graphicFrame>"#
      case .table(let f, let rows, let size):
        let count = rows[0].count
        let grid = String(
          repeating: "<a:gridCol w=\"\(Int(f.width*12700/Double(count)))\"/>", count: count)
        body += """
          <p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="\(id)" name="Table \(id)"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr><p:xfrm>\(f.transform)</p:xfrm>
          <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table"><a:tbl><a:tblPr firstRow="1"/><a:tblGrid>\(grid)</a:tblGrid>
          """
        for (i, row) in rows.enumerated() {
          body += "<a:tr h=\"\(Int(f.height*12700/Double(rows.count)))\">"
          for (j, value) in row.enumerated() {
            let text = Authoring.paragraphs(
              value, theme.body, size, i == 0 ? theme.paper : theme.ink, i == 0 || j == 0)
            let fill = Authoring.solid(i == 0 ? theme.ink : i % 2 == 1 ? theme.tint : theme.paper)
            body +=
              "<a:tc><a:txBody><a:bodyPr/><a:lstStyle/>\(text)</a:txBody><a:tcPr anchor=\"ctr\">\(fill)</a:tcPr></a:tc>"
          }
          body += "</a:tr>"
        }
        body += "</a:tbl></a:graphicData></a:graphic></p:graphicFrame>"
      }
    }
    let bg = inheritBackground ? "" : "<p:bg><p:bgPr>\(Authoring.solid(background))<a:effectLst/></p:bgPr></p:bg>"
    return OOXMLPackageWriter.xmlDeclaration + """
      <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <p:cSld>\(bg)<p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>
      \(body)</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>
      """
  }
}
