import Foundation

extension Authoring {
  /// Shared artwork lives on the slide master. The theme supplies its fonts and colors.
  public struct PowerPointMaster: Codable, Sendable {
    public var name: String
    public var footer: String?
    public var logo: String?
    public init(_ name: String = "PicoDocs", footer: String? = nil, logo: String? = nil) {
      self.name = name
      self.footer = footer
      self.logo = logo
    }
  }

  public static func pptx(_ deck: Presentation, master: PowerPointMaster, assets: Assets = [:])
    throws -> Data
  {
    try powerPoint(deck, assets: assets, master: master)
  }

  public static func potx(
    _ deck: Presentation, master: PowerPointMaster = .init(), assets: Assets = [:]
  ) throws -> Data {
    try powerPoint(deck, assets: assets, master: master, template: true)
  }
}

/// The same canvas geometry drives both layout placeholders and their instances.
struct OfficeMaster {
  typealias A = Authoring
  enum Layout: Int, CaseIterable {
    case blank = 1
    case title, section, text, columns
    var name: String {
      switch self {
      case .blank: "Blank"
      case .title: "Title slide"
      case .section: "Section divider"
      case .text: "Title and text"
      case .columns: "Two columns"
      }
    }
    var type: String {
      switch self {
      case .blank: "blank"
      case .title: "title"
      case .section: "secHead"
      case .text: "tx"
      case .columns: "twoObj"
      }
    }
    init(_ slide: A.Slide) {
      guard slide.body != nil || slide.shapes?.isEmpty != false || slide.layout == .twoColumns,
        slide.image == nil, slide.rows == nil, slide.plot == nil
      else {
        self = .blank
        return
      }
      switch slide.layout ?? .text {
      case .title, .closing: self = .title
      case .section: self = .section
      case .text: self = .text
      case .twoColumns: self = .columns
      default: self = .blank
      }
    }
    // Canvas item indices. Rules and column panels become shared layout artwork.
    func placeholder(_ index: Int) -> String? {
      guard self != .blank else { return nil }
      if index == 1 { return #"<p:ph type="title" idx="0"/>"# }
      if self == .columns {
        if index == 3 || index == 5 { return #"<p:ph type="body" idx="\#((index-1)/2)"/>"# }
      } else if index == 2 {
        return #"<p:ph type="\#(self == .title ? "subTitle" : "body")" idx="1"/>"#
      }
      return nil
    }
    func artwork(_ index: Int) -> Bool {
      (self != .blank && index == 0) || (self == .columns && (index == 2 || index == 4))
    }
    func xml(theme: A.Theme) throws -> String {
      let variant: A.Slide.Layout
      switch self {
      case .blank: variant = .blank
      case .title: variant = .title
      case .section: variant = .section
      case .text: variant = .text
      case .columns: variant = .twoColumns
      }
      let sample = A.Slide(
        "", layout: variant, body: self == .blank ? nil : "", second: self == .columns ? "" : nil)
      let canvas = try A.Canvas(sample, theme: theme, media: [:])
      var shapes = ""
      for (i, item) in canvas.items.enumerated() {
        guard case .box(let frame, let fill, _, let font, let size, let color, let bold) = item
        else { continue }
        let ph = placeholder(i) ?? ""
        let style =
          #"<a:defRPr sz="\#(Int(size*100))" b="\#(bold ? 1 : 0)">\#(A.solid(color))<a:latin typeface="\#(font)"/></a:defRPr>"#
        let text =
          ph.isEmpty
          ? ""
          : #"<p:txBody><a:bodyPr lIns="0" rIns="0" tIns="0" bIns="0"/><a:lstStyle><a:lvl1pPr><a:buNone/>\#(style)</a:lvl1pPr></a:lstStyle><a:p/></p:txBody>"#
        shapes += OfficeMaster.shape(
          i + 2, ph.isEmpty ? "Panel" : "Placeholder \(i)", frame, fill, ph, text)
      }
      let bg = "<p:bg><p:bgPr>" + A.solid(canvas.background) + "<a:effectLst/></p:bgPr></p:bg>"
      return PPTXTemplates.slideLayout
        .replacingOccurrences(of: #"type="obj""#, with: "type=\"\(type)\"")
        .replacingOccurrences(of: "Title and Content", with: name)
        .replacingOccurrences(of: "<p:spTree>", with: bg + "<p:spTree>")
        .replacingOccurrences(of: "</p:spTree>", with: shapes + "</p:spTree>")
    }
  }
  static func shape(
    _ id: Int, _ name: String, _ f: A.Frame, _ fill: String?, _ ph: String, _ body: String
  ) -> String {
    #"<p:sp><p:nvSpPr><p:cNvPr id="\#(id)" name="\#(name)"/><p:cNvSpPr/><p:nvPr>\#(ph)</p:nvPr></p:nvSpPr><p:spPr><a:xfrm>\#(f.transform)</a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom>\#(fill.map(A.solid) ?? "<a:noFill/>")<a:ln><a:noFill/></a:ln></p:spPr>\#(body)</p:sp>"#
  }
  static func validateFooter(_ text: String) throws {
    try A.checkText(text, limit: 256)
    guard !text.contains(where: { $0.isNewline || $0 == "\t" }), text.unicodeScalars.count <= 58
    else {
      throw A.Failure.invalid("Keep the master footer to one line of 58 characters")
    }
  }
  let xml, relationships: String
  let layouts: [Layout]
  let inheritBackground: [Bool]
  let logo: A.Media?
  let template: Bool
  init(_ spec: A.PowerPointMaster, deck: A.Presentation, assets: A.Assets, template: Bool) throws {
    try A.checkText(spec.name, limit: 128)
    guard !spec.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw A.Failure.invalid("Name the slide master")
    }
    self.template = template
    layouts = deck.slides.map(Layout.init)
    inheritBackground = deck.slides.map { $0.background == nil && Layout($0) != .blank }
    let theme = deck.theme ?? .grove
    var drawing = ""
    var links = ""
    var ids = ""
    for layout in Layout.allCases.dropFirst() {
      let n = layout.rawValue
      ids += #"<p:sldLayoutId id="\#(2_147_483_648+n)" r:id="layout\#(n)"/>"#
      links += AuthoringParts.link(
        "layout\(n)", "slideLayout", "../slideLayouts/slideLayout\(n).xml")
    }
    if let key = spec.logo {
      guard let media = try A.media(assets)[key] else {
        throw A.Failure.invalid("Supply the master logo asset")
      }
      logo = media
      let placement = try A.Placement(.init(key), media, defaultFrame: .init(54, 500, 72, 32))
      drawing += A.pictureXML(media, placement, id: 2, link: "logo")
      links += AuthoringParts.link("logo", "image", "../media/" + media.name)
    } else {
      logo = nil
    }
    if let footer = spec.footer {
      try Self.validateFooter(footer)
      let text =
        #"<p:txBody><a:bodyPr lIns="0" rIns="0" tIns="0" bIns="0" anchor="ctr"/><a:lstStyle/>\#(A.paragraphs(footer,theme.body,11,theme.paper,false))</p:txBody>"#
      drawing += Self.shape(3, "Footer band", .init(140, 500, 766, 32), theme.ink, "", "")
      drawing += Self.shape(4, "PicoDocs footer", .init(152, 500, 742, 32), nil, "", text)
    }
    xml = PPTXTemplates.slideMaster
      .replacingOccurrences(of: "</p:sldLayoutIdLst>", with: ids + "</p:sldLayoutIdLst>")
      .replacingOccurrences(
        of: "<p:cSld>", with: "<p:cSld name=\"\(OOXMLPackageWriter.escapeAttribute(spec.name))\">"
      )
      .replacingOccurrences(of: "</p:spTree>", with: drawing + "</p:spTree>")
    relationships = PPTXTemplates.slideMasterRels.replacingOccurrences(
      of: "</Relationships>", with: links + "</Relationships>")
  }
}
