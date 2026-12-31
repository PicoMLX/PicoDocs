import Foundation

extension Authoring {
  public enum Block: Codable, Sendable {
    case heading(String, level: Int = 1)
    case paragraph(String)
    case code(String)
    /// Explicit markers retain non-one starts and restarts from Markdown.
    case list([String], ordered: Bool = false, numbers: [Int]? = nil)
    case nestedList([ListItem])
    case table([[String]])
    case image(String)
    case pageBreak, sectionBreak
  }
  public struct Document: Codable, Sendable {
    public var blocks: [Block]
    public var header, footer: String?
    public var pageNumbers: Bool?
    public var wordTableStyle: WordTableStyle?
    public var theme: Theme?
    public init(
      _ blocks: [Block], header: String? = nil, footer: String? = nil, pageNumbers: Bool? = nil,
      theme: Theme? = nil, wordTableStyle: WordTableStyle? = nil
    ) {
      self.wordTableStyle = wordTableStyle
      self.blocks = blocks
      self.header = header
      self.footer = footer
      self.pageNumbers = pageNumbers
      self.theme = theme
    }
    public init(markdown: String, theme: Theme? = nil) throws {
      try checkText(markdown, limit: 4_000_000)
      self.init(
        MarkdownBlockParser.parse(markdown).map { block in
          switch block {
          case .heading(let level, let text): return .heading(text, level: level)
          case .paragraph(let text):
            let nodes = MarkdownInlineParser.parse(text)
            if nodes.count == 1, case .image(_, let source) = nodes[0] { return .image(source) }
            return .paragraph(text)
          case .code(let text): return .code(text)
          case .table(let rows): return .table(rows)
          case .list(let list):
            if list.items.contains(where: { $0.content.count > 1 }) {
              return .nestedList(list.items.map(ListItem.init))
            }
            return .list(
              list.texts, ordered: list.ordered,
              numbers: list.ordered ? list.items.compactMap(\.number) : nil)
          case .blockquote(let lines): return .paragraph(lines.joined(separator: "\n"))
          case .rule: return .pageBreak
          }
        }, theme: theme)
    }
    var palette: Theme { theme ?? .grove }
    func validated(_ assets: Assets) throws -> [String: Media] {
      try palette.validate()
      try checkText(header ?? "", limit: 128)
      try checkText(footer ?? "", limit: 128)
      let images = try media(assets)
      guard (1...20000).contains(blocks.count) else {
        throw Failure.limit("Use 1–20,000 document blocks")
      }
      var remaining = 8_000_000
      var items = 50000
      for block in blocks {
        try Task.checkCancellation()
        func admit(_ text: String) throws {
          try checkText(text, limit: 500000)
          remaining -= text.utf8.count
          items -= 1
          guard remaining >= 0, items >= 0 else {
            throw Failure.limit("Use at most 8 MB and 50,000 text items")
          }
        }
        switch block {
        case .heading(let value, let level):
          guard (1...6).contains(level) else { throw Failure.invalid("Heading level must be 1–6") }
          try admit(value)
        case .paragraph(let value), .code(let value): try admit(value)
        case .image(let key):
          guard images[key] != nil else { throw Failure.invalid("Missing asset \(key.prefix(80))") }
        case .table(let rows):
          guard let first = rows.first, (1...16).contains(first.count), rows.count <= 10000 else {
            throw Failure.invalid("Use 1–16 table columns and 1–10,000 rows")
          }
          try wordTableStyle?.validate(columns: first.count)
          for row in rows {
            guard row.count == first.count else { throw Failure.invalid("Ragged table") }
            try row.forEach(admit)
          }
        case .nestedList(let entries):
          _ = try Authoring.nestedList(entries, admit: admit)
        case .list(let lines, let ordered, let numbers):
          if let numbers {
            guard ordered, numbers.count == lines.count,
              numbers.allSatisfy({ (0...999_999_999).contains($0) })
            else { throw Failure.invalid("Supply one nonnegative, at most nine-digit number per ordered item") }
          }
          guard !lines.isEmpty else { throw Failure.invalid("Empty list") }
          try lines.forEach(admit)
        default: break
        }
      }
      return images
    }
  }
  public static func docx(_ document: Document, assets: Assets = [:]) throws -> Data {
    let media = try document.validated(assets)
    let sections = media.values.map { image in
      DocumentSection(
        kind: .image, markdown: "", sourcePath: image.name,
        metadata: ["base64": image.asset.data.base64EncodedString()])
    }
    let blocks: [MarkdownBlock] = try document.blocks.map {
      switch $0 {
      case .heading(let value, let level): return .heading(level, value)
      case .paragraph(let value): return .paragraph(value)
      case .code(let value): return .code(value)
      case .list(let lines, let ordered, let numbers):
        return .list(
          .init(
            ordered: ordered,
            items: lines.enumerated().map {
              .init(number: ordered ? (numbers?[$0.offset] ?? $0.offset + 1) : nil, text: $0.element)
            }))
      case .nestedList(let entries): return .list(try nestedList(entries))
      case .table(let rows): return .table(rows)
      case .image(let key):
        guard let image = media[key] else { throw Failure.invalid("Missing asset") }
        let alt = MarkdownLiteral.escapePunctuation(image.asset.alt ?? "", characters: "[]\\")
        return .paragraph("![\(alt)](\(image.name))")
      default: return .rule
      }
    }
    return try WordprocessingMLExporter().package(
      ConverterResult(sections: sections), blocks: blocks, document: document)
  }
  public enum WordEdit: Codable, Sendable {
    case richParagraph(paragraph: Int, expected: String, runs: [WordRun])
    case comment(paragraph: Int, expected: String, author: String, text: String)
    case footnote(paragraph: Int, expected: String, text: String)
    case revision(paragraph: Int, expected: String, author: String, text: String)
    case contents(title: String)
    case style(paragraph: Int, expected: String, style: String)
    case header(expected: String, text: String)
    case footer(expected: String, text: String)
    case replace(find: String, with: String)
    case append(String)
    case paragraph(number: Int, expected: String, text: String)
    case insertAfter(paragraph: Int, expected: String, text: String)
    case removeParagraph(number: Int, expected: String)
    case insertRow(table: Int, after: Int, expected: [String], values: [String])
    case removeRow(table: Int, row: Int, expected: [String])
    case picture(afterParagraph: Int, expected: String, asset: String, width: Double? = nil)
    case replacePicture(paragraph: Int, expectedID: String, asset: String)
    case removePicture(paragraph: Int, expectedID: String)
    case cell(table: Int, row: Int, column: Int, expected: String, text: String)
  }
  static func wordParts(_ data: Data) throws -> AuthoringParts {
    let parts = try AuthoringParts(data)
    if parts.files["word/settings.xml"] != nil,
      try parts.xml("word/settings.xml").elements.contains(where: { $0.name == "documentProtection" })
    {
      throw Failure.unsupported("Protected document")
    }
    return parts
  }
  public static func editWord(_ edit: WordEdit, in data: Data) throws -> Data {
    try editWord(edit,in:data,assets:[:])
  }
  public static func editWord(_ edit: WordEdit, in data: Data, assets: Assets) throws -> Data {
    var parts = try wordParts(data)
    switch edit {
    case .richParagraph, .comment, .footnote, .revision, .contents:
      try parts.wordReview(edit)
    case .style(let number, let expected, let style):
      try parts.setParagraphStyle(number, expected: expected, style: style)
    case .header(let old, let new):
      try parts.setFurniture("header", expected: old, text: new)
    case .footer(let old, let new):
      try parts.setFurniture("footer", expected: old, text: new)
    case .insertRow(let table,let row,let expected,let values):
      try parts.changeRow(table:table,row:row,expected:expected,insert:values)
    case .removeRow(let table,let row,let expected):
      try parts.changeRow(table:table,row:row,expected:expected,insert:nil)
    case .picture,.replacePicture,.removePicture:
      try parts.wordPicture(edit,assets:assets)
    case .replace(let find, let value):
      return try WordEditor().applyEdits([.init(find: find, replace: value)], to: data).data
    case .append(let text):
      try checkText(text)
      let path = "word/document.xml"
      let xml = try parts.xml(path)
      let body = try xml.one("w:body")
      guard !body.selfClosing else { throw Failure.unsupported("Empty body") }
      var point = body.body.upperBound
      try OOXMLSourceXML.scan(
        Data(xml.bytes), unsupported: Failure.unsupported("Expected Word XML")
      ) { e, ancestors, end in
        if end, e.qualifiedName == "w:sectPr", ancestors.last?.qualifiedName == "w:body" {
          point = e.range.lowerBound
        }
      }
      let paragraph = "<w:p><w:r>" + wordText(text) + "</w:r></w:p>"
      try parts.patch(path, [.init(range: point..<point, replacement: paragraph)])
    default:
      try editBlock(edit, in: &parts)
    }
    return try parts.data()
  }
}

extension Authoring.Document {
  var section: String {
    let head = header == nil ? "" : #"<w:headerReference w:type="default" r:id="header"/>"#
    let foot =
      footer == nil && pageNumbers != true
      ? "" : #"<w:footerReference w:type="default" r:id="footer"/>"#
    return
      #"<w:sectPr>\#(head)\#(foot)<w:pgSz w:w="12240" w:h="15840"/><w:pgMar w:top="1320" w:right="1440" w:bottom="1320" w:left="1440" w:header="630" w:footer="630" w:gutter="0"/></w:sectPr>"#
  }
  func special(_ index: Int) -> String? {
    switch blocks[index] {
    case .pageBreak: return #"<w:p><w:r><w:br w:type="page"/></w:r></w:p>"#
    case .sectionBreak: return "<w:p><w:pPr>\(section)</w:pPr></w:p>"
    default: return nil
    }
  }
  func styles(_ base: String) -> String {
    let normal = #"<w:name w:val="Normal"/>"#
    return base.replacingOccurrences(
      of: normal,
      with: normal
        + #"<w:pPr><w:spacing w:after="140" w:line="290" w:lineRule="auto"/></w:pPr><w:rPr><w:rFonts w:ascii="\#(palette.body)" w:hAnsi="\#(palette.body)"/><w:color w:val="\#(palette.ink)"/><w:sz w:val="22"/></w:rPr>"#
    )
    .replacingOccurrences(
      of: "<w:rPr><w:b/>",
      with:
        #"<w:rPr><w:rFonts w:ascii="\#(palette.heading)" w:hAnsi="\#(palette.heading)"/><w:b/><w:color w:val="\#(palette.accent)"/>"#
    )
    .replacingOccurrences(of: "</w:styles>", with: (wordTableStyle?.definition(palette) ?? "") + "</w:styles>")
  }
  func addFurniture(
    _ writer: inout OOXMLPackageWriter, types: inout String,
    relationships: inout WordprocessingMLExporter.RelationshipStore
  ) throws {
    for (name, tag, value) in [("header", "hdr", header), ("footer", "ftr", footer)] {
      let show = name == "footer" && pageNumbers == true
      guard value != nil || show else { continue }
      let page = show ? #"<w:fldSimple w:instr=" PAGE "><w:r><w:t>1</w:t></w:r></w:fldSimple>"# : ""
      let content = OOXMLPackageWriter.escape(value ?? "")
      let xml =
        #"<w:\#(tag) xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:p><w:r><w:rPr><w:b/><w:color w:val="\#(palette.ink)"/><w:sz w:val="18"/></w:rPr><w:t xml:space="preserve">\#(content)   </w:t></w:r>\#(page)</w:p></w:\#(tag)>"#
      try writer.addXML("word/\(name).xml", xml)
      try relationships.add(
        id: name,
        type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/" + name,
        target: name + ".xml", external: false)
      types = types.replacingOccurrences(
        of: "</Types>",
        with:
          #"<Override PartName="/word/\#(name).xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.\#(name)+xml"/></Types>"#
      )
    }
  }
}
