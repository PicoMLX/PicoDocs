import Foundation

extension Authoring {
  public struct WordRun: Codable, Sendable {
    public var text: String
    public var bold, italic: Bool?
    public var color, link: String?
    public init(
      _ text: String, bold: Bool? = nil, italic: Bool? = nil, color: String? = nil,
      link: String? = nil
    ) {
      self.text = text
      self.bold = bold
      self.italic = italic
      self.color = color
      self.link = link
    }
  }
}

extension AuthoringParts {
  private static let wordLinks = "word/_rels/document.xml.rels"
  private static let wordNS = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"

  private mutating func addWordLinks(_ body: String) throws {
    guard !body.isEmpty else { return }
    if files[Self.wordLinks] == nil {
      files[Self.wordLinks] = Data(Self.relationships(body).utf8)
    } else {
      try append(Self.wordLinks, body, to: "Relationships")
    }
  }

  /// Require the conventional unambiguous part and relationship. Do not adopt an orphan.
  private mutating func notePart(_ kind: String) throws -> String {
    let path = "word/\(kind).xml"
    let type = "application/vnd.openxmlformats-officedocument.wordprocessingml.\(kind)+xml"
    let relType = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/" + kind
    let links =
      files[Self.wordLinks] == nil
      ? []
      : try xml(Self.wordLinks).all("Relationship").filter {
        $0.attributes["Type"]?.hasSuffix("/" + kind) == true
      }
    let types = try xml(Self.types).all("Override").filter {
      $0.attributes["PartName"] == "/" + path || $0.attributes["ContentType"] == type
    }
    if files[path] == nil && links.isEmpty && types.isEmpty {
      let special =
        kind == "footnotes"
        ? #"<w:footnote w:type="separator" w:id="-1"><w:p><w:r><w:separator/></w:r></w:p></w:footnote><w:footnote w:type="continuationSeparator" w:id="0"><w:p><w:r><w:continuationSeparator/></w:r></w:p></w:footnote>"#
        : ""
      files[path] = Data("<w:\(kind) xmlns:w=\"\(Self.wordNS)\">\(special)</w:\(kind)>".utf8)
      try declare(path, type)
      try addWordLinks(Self.link("note" + UUID().uuidString, kind, kind + ".xml"))
    } else {
      guard files[path] != nil, links.count == 1, links[0].attributes["TargetMode"] == nil,
        links[0].attributes["Type"] == relType, links[0].attributes["Target"] == kind + ".xml",
        types.count == 1, types[0].attributes["ContentType"] == type,
        try xml(path).one("w:" + kind).namespace == Self.wordNS
      else {
        throw Failure.unsupported("Use a single local \(kind) part")
      }
    }
    return path
  }

  private mutating func rich(_ runs: [Authoring.WordRun]) throws -> String {
    guard (1...128).contains(runs.count) else { throw Failure.limit("Use 1–128 runs") }
    var links = ""
    var output = ""
    var remaining = 32767
    for run in runs {
      try Authoring.checkText(run.text, limit: remaining)
      remaining -= run.text.utf8.count
      var style = ""
      if let bold = run.bold { style += "<w:b w:val=\"\(bold ? 1:0)\"/>" }
      if let italic = run.italic { style += "<w:i w:val=\"\(italic ? 1:0)\"/>" }
      if let color = run.color {
        try Authoring.checkColor(color)
        style += "<w:color w:val=\"\(color)\"/>"
      }
      var id: String?
      if let url = run.link {
        try Authoring.checkText(url, limit: 2048)
        guard url.hasPrefix("https://"), !url.contains("\\"),
          !url.contains(where: \.isWhitespace), let parts = URLComponents(string: url),
          let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil
        else {
          throw Failure.invalid("Use an HTTPS link without credentials")
        }
        let key = "link" + UUID().uuidString
        id = key
        links +=
          #"<Relationship Id="\#(key)" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink" TargetMode="External" Target="\#(OOXMLPackageWriter.escapeAttribute(OOXMLPackageWriter.relationshipURI(url)))"/>"#
        style += #"<w:u w:val="single"/>"#
      }
      let body = "<w:r><w:rPr>\(style)</w:rPr>\(Authoring.wordText(run.text))</w:r>"
      output +=
        id.map {
          "<w:hyperlink xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" r:id=\"\($0)\">\(body)</w:hyperlink>"
        } ?? body
    }
    try addWordLinks(links)
    return output
  }

  mutating func wordReview(_ edit: Authoring.WordEdit) throws {
    let path = WordEditor.documentPath
    let document = try xml(path)
    let blocks = try WordBlocks(document)
    func target(_ n: Int, _ expected: String) throws -> WordNode {
      guard let item = blocks.items.first(where: { $0.target.location == .paragraph(n) }),
        item.target.text.utf8.elementsEqual(expected.utf8)
      else { throw Failure.stale("Refresh the paragraph and expected text") }
      return item.paragraph
    }
    func author(_ name: String) throws -> String {
      try Authoring.checkText(name, limit: 128)
      guard !name.isEmpty else { throw Failure.invalid("Supply the review author") }
      return OOXMLPackageWriter.escapeAttribute(name)
    }
    func nextID(_ extra: PartXML? = nil) throws -> Int {
      let ids = (document.elements + (extra?.elements ?? [])).compactMap {
        $0.attributes["w:id"].flatMap(Int.init)
      }
      let last = max(ids.max() ?? 0, 0)
      guard last < 2_147_483_645 else { throw Failure.limit("No free review IDs") }
      return last + 1
    }
    func span(_ p: WordNode) throws -> Range<Int> {
      let runs = p.children.filter { $0.tag != "pPr" }
      guard let start = runs.first, let end = runs.last, runs.allSatisfy({ $0.tag == "r" }) else {
        throw Failure.unsupported("Select a nonempty plain paragraph without bookmarks")
      }
      return start.element.range.lowerBound..<end.element.range.upperBound
    }
    let range: Range<Int>
    let replacement: String
    switch edit {
    case .richParagraph(let n, let expected, let runs):
      range = try span(target(n, expected))
      replacement = try rich(runs)
    case .revision(let n, let expected, let name, let text):
      try Authoring.checkText(text)
      let p = try target(n, expected)
      range = try span(p)
      let runs = p.children.filter { $0.tag == "r" }
      guard runs.count == 1, !expected.isEmpty, !text.isEmpty,
        !expected.contains(where: { $0.isNewline || $0 == "\t" })
      else {
        throw Failure.unsupported("Track a replacement in one simple text run")
      }
      let style = runs[0].first("rPr").map { document.string($0.element.range) } ?? ""
      let id = try nextID()
      let by = try author(name)
      replacement =
        #"<w:del w:id="\#(id)" w:author="\#(by)"><w:r>\#(style)<w:delText xml:space="preserve">\#(OOXMLPackageWriter.escape(expected))</w:delText></w:r></w:del><w:ins w:id="\#(id+1)" w:author="\#(by)"><w:r>\#(style)\#(Authoring.wordText(text))</w:r></w:ins>"#
    case .footnote(let n, let expected, let text):
      try Authoring.checkText(text)
      let paragraph = try target(n, expected).element
      guard !paragraph.selfClosing else { throw Failure.unsupported("Use a nonempty paragraph") }
      let end = paragraph.body.upperBound
      let notes = try notePart("footnotes")
      let id = try nextID(xml(notes))
      let marker = #"<w:rPr><w:vertAlign w:val="superscript"/></w:rPr>"#
      try append(
        notes,
        #"<w:footnote w:id="\#(id)"><w:p><w:r>\#(marker)<w:footnoteRef/></w:r><w:r>\#(Authoring.wordText(" "+text))</w:r></w:p></w:footnote>"#,
        to: "w:footnotes")
      range = end..<end
      replacement = #"<w:r>\#(marker)<w:footnoteReference w:id="\#(id)"/></w:r>"#
    case .comment(let n, let expected, let name, let text):
      try Authoring.checkText(text)
      range = try span(target(n, expected))
      let comments = try notePart("comments")
      let id = try nextID(xml(comments))
      try append(
        comments,
        #"<w:comment w:id="\#(id)" w:author="\#(try author(name))"><w:p><w:r>\#(Authoring.wordText(text))</w:r></w:p></w:comment>"#,
        to: "w:comments")
      replacement =
        #"<w:commentRangeStart w:id="\#(id)"/>\#(document.string(range))<w:commentRangeEnd w:id="\#(id)"/><w:r><w:commentReference w:id="\#(id)"/></w:r>"#
    case .contents(let title):
      try Authoring.checkText(title, limit: 128)
      var body = "<w:p><w:r><w:rPr><w:b/></w:rPr>\(Authoring.wordText(title))</w:r></w:p>"
      var used = Set<String>()
      // The editable index intentionally omits reference runs. Build a
      // separate projection here so a footnote never hides a heading.
      for heading in blocks.body.children where heading.tag == "p" {
        guard let style = heading.first("pPr")?.first("pStyle")?.element.attributes["w:val"],
          ["Heading1", "Heading2", "Heading3"].contains(style)
        else { continue }
        let projected = WordNode(element: heading.element, children: heading.children.filter { node in
          guard node.tag == "r" else { return true }
          let parts = node.children.filter { $0.tag != "rPr" }
          return parts.count != 1 || parts[0].tag != "footnoteReference"
        })
        guard let item = WordItem(projected, .paragraph(1)) else {
          throw Failure.unsupported("Use simple bookmarked headings with optional footnotes")
        }
        let bookmarks = item.paragraph.children.filter { $0.tag == "bookmarkStart" }
        guard bookmarks.count == 1, let name = bookmarks[0].element.attributes["w:name"],
          !name.isEmpty, used.insert(name).inserted
        else { throw Failure.unsupported("Use bookmarked headings") }
        body +=
          #"<w:p><w:hyperlink w:anchor="\#(OOXMLPackageWriter.escapeAttribute(name))"><w:r>\#(Authoring.wordText(item.target.text))</w:r></w:hyperlink></w:p>"#
        guard body.utf8.count <= 512000 else {
          throw Failure.limit("Shorten the table of contents")
        }
      }
      guard !used.isEmpty else { throw Failure.invalid("Add bookmarked headings first") }
      let start = blocks.body.element.body.lowerBound
      range = start..<start
      replacement = body
    default: throw Failure.invalid("Select a review operation")
    }
    try patch(path, [.init(range: range, replacement: replacement)])
  }
}
