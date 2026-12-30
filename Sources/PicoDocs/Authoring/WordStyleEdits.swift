import Foundation

extension AuthoringParts {
  func paragraphStyles() throws -> [String] {
    let xml = try xml("word/styles.xml")
    return xml.all("w:style").compactMap { style in
      guard style.attributes["w:type"] == "paragraph",
        let id = style.attributes["w:styleId"], (1...128).contains(id.utf8.count)
      else { return nil }
      return id
    }
  }

  mutating func setParagraphStyle(_ number: Int, expected: String, style: String) throws {
    guard try paragraphStyles().filter({ $0.utf8.elementsEqual(style.utf8) }).count == 1 else {
      throw Failure.invalid("Choose a unique paragraph style ID from the document")
    }
    let path = WordEditor.documentPath
    let xml = try xml(path)
    let index = try WordBlocks(xml)
    guard let item = index.items.first(where: { $0.target.location == .paragraph(number) }),
      item.target.text.utf8.elementsEqual(expected.utf8)
    else { throw Failure.stale("Check paragraph number and text") }
    let paragraph = item.paragraph
    let tag = #"<w:pStyle w:val="\#(OOXMLPackageWriter.escapeAttribute(style))"/>"#
    let properties = paragraph.children.filter { $0.tag == "pPr" }
    guard properties.count <= 1 else { throw Failure.unsupported("Multiple paragraph properties") }
    if let props = properties.first {
      let styles = props.children.filter { $0.tag == "pStyle" }
      guard styles.count <= 1 else { throw Failure.unsupported("Multiple paragraph styles") }
      if let existing = styles.first {
        try patch(path, [xml.attribute("w:val", style, on: existing.element)])
      } else {
        try insertFirst(tag, into: props.element, path: path)
      }
    } else {
      try insertFirst("<w:pPr>\(tag)</w:pPr>", into: paragraph.element, path: path)
    }
  }

  private mutating func insertFirst(_ child: String, into element: PartXML.Element, path: String)
    throws
  {
    let end = element.opening.upperBound
    if element.selfClosing {
      try patch(
        path, [.init(range: end - 2..<end, replacement: ">\(child)</\(element.qualifiedName)>")])
    } else {
      try patch(path, [.init(range: end..<end, replacement: child)])
    }
  }

  /// Only change a single default header/footer, leaving PAGE fields and run properties intact.
  mutating func setFurniture(_ name: String, expected: String, text: String) throws {
    try Authoring.checkText(text, limit: 1024)
    guard !text.contains(where: { $0.isNewline || $0 == "\t" }) else {
      throw Failure.invalid("Use one line")
    }
    let document = try xml(WordEditor.documentPath)
    let references = document.all("w:" + name + "Reference")
    let invalid = Failure.unsupported("Use a single default \(name) with one literal run")
    guard let id = references.first?.attributes["r:id"],
      references.allSatisfy({
        $0.attributes["w:type"] == "default" && $0.attributes["r:id"] == id
      })
    else { throw invalid }
    let links = try xml("word/_rels/document.xml.rels").all("Relationship").filter {
      $0.attributes["Id"] == id
    }
    guard links.count == 1, let link = links.first, link.attributes["TargetMode"] == nil,
      link.attributes["Type"]?.hasSuffix("/" + name) == true,
      let target = link.attributes["Target"], target.hasPrefix(name), target.hasSuffix(".xml"),
      !target.contains("/")
    else { throw invalid }
    let path = "word/" + target
    let part = try xml(path)
    let root = try part.one(name == "header" ? "w:hdr" : "w:ftr")
    let p = try part.one("w:p", in: root)
    guard part.all("w:fldChar").isEmpty, part.all("w:instrText").isEmpty,
      part.all("w:hyperlink").isEmpty, part.all("w:ins").isEmpty, part.all("w:del").isEmpty
    else { throw invalid }
    let fields = part.all("w:fldSimple", in: p)
    guard fields.count <= 1,
      fields.allSatisfy({ $0.attributes["w:instr"]?.trimmingCharacters(in: .whitespaces) == "PAGE" }
      )
    else { throw invalid }
    let literals = part.all("w:t", in: p).filter { literal in
      !fields.contains { $0.body.contains(literal.opening.lowerBound) }
    }
    guard literals.count == 1, let literal = literals.first, !literal.selfClosing else {
      throw invalid
    }
    // Generated headers include three reserved spaces before the optional page field.
    let suffix = literal.text.utf8.elementsEqual((expected + "   ").utf8) ? "   " : ""
    guard literal.text.utf8.elementsEqual((expected + suffix).utf8) else {
      throw Failure.stale("Check \(name) text")
    }
    try patch(path, [.init(range: literal.range, replacement: Authoring.wordText(text + suffix))])
  }
}
