import Foundation

extension Authoring {
  public enum WordLocation: Codable, Sendable, Equatable {
    case paragraph(Int)
    case cell(table: Int, row: Int, column: Int)
  }
  public struct WordTarget: Codable, Sendable {
    public let location: WordLocation
    public let text: String
    public let style: String?
  }

  /// One-based body paragraph and table indices include skipped complex blocks.
  public static func wordTargets(in data: Data) throws -> [WordTarget] {
    try WordBlocks(wordParts(data).xml(WordEditor.documentPath)).items.map(\.target)
  }

  static func normalizedWordText(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
  }

  static func wordText(_ text: String) -> String {
    let start = #"<w:t xml:space="preserve">"#
    let normalized = normalizedWordText(text)
    return start
      + OOXMLPackageWriter.escape(normalized)
      .replacingOccurrences(of: "\n", with: "</w:t><w:br/>" + start)
      .replacingOccurrences(of: "\t", with: "</w:t><w:tab/>" + start) + "</w:t>"
  }

  static func editBlock(_ edit: WordEdit, in parts: inout AuthoringParts) throws {
    let path = WordEditor.documentPath
    let xml = try parts.xml(path)
    let index = try WordBlocks(xml)
    let location: WordLocation
    let expected: String
    switch edit {
    case .paragraph(let n, let old, _), .insertAfter(let n, let old, _),
      .removeParagraph(let n, let old):
      location = .paragraph(n)
      expected = old
    case .cell(let t, let r, let c, let old, _):
      location = .cell(table: t, row: r, column: c)
      expected = old
    default: throw Failure.invalid("Expected a positional Word edit")
    }
    guard let item = index.items.first(where: { $0.target.location == location }) else {
      throw Failure.unsupported("Select a plain paragraph or cell from wordTargets")
    }
    guard item.target.text.utf8.elementsEqual(expected.utf8) else {
      throw Failure.stale("Word content changed. Refresh wordTargets")
    }
    let node = item.paragraph
    switch edit {
    case .removeParagraph:
      guard !node.contains(["bookmarkStart", "bookmarkEnd"]) else {
        throw Failure.unsupported("Removing this paragraph would delete a bookmark")
      }
      guard index.bodyCount > 1 else { throw Failure.invalid("Keep at least one body block") }
      try parts.patch(path, [.init(range: node.element.range, replacement: "")])
    case .insertAfter(_, _, let text):
      try checkText(text)
      func copy(_ property: WordNode?) -> String {
        property.map { xml.string($0.element.range) } ?? ""
      }
      let style = copy(node.first("pPr"))
      let run = copy(node.first("r")?.first("rPr"))
      let end = node.element.range.upperBound
      let block = "<w:p>\(style)<w:r>\(run)\(wordText(text))</w:r></w:p>"
      try parts.patch(path, [.init(range: end..<end, replacement: block)])
    case .paragraph(_, _, let text), .cell(_, _, _, _, let text):
      try checkText(text)
      try parts.patch(path, item.replacing(with: normalizedWordText(text), xml: xml))
    default: throw Failure.invalid("Expected a positional Word edit")
    }
  }
}

struct WordNode {
  let element: PartXML.Element
  let children: [WordNode]
  var tag: String {
    element.namespace == "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
      && element.qualifiedName == "w:" + element.name ? element.name : ""
  }
  func first(_ name: String) -> WordNode? { children.first { $0.tag == name } }
  func contains(_ names: Set<String>) -> Bool {
    names.contains(tag) || children.contains { $0.contains(names) }
  }
}

struct WordBlocks {
  var items: [WordItem] = []
  var bodyCount = 0
  let body: WordNode

  init(_ xml: PartXML) throws {
    // PartXML emits elements in postorder. Index once even for large tables.
    var stack: [WordNode] = []
    for e in xml.elements {
      if e.name == "fldChar" {
        throw Authoring.Failure.unsupported("Complex Word fields can span paragraphs")
      }
      var children: [WordNode] = []
      while let last = stack.last, e.body.contains(last.element.opening.lowerBound) {
        children.append(stack.removeLast())
      }
      stack.append(.init(element: e, children: children.reversed()))
    }
    guard stack.count == 1, let root = stack.first, root.tag == "document",
      let body = root.first("body"), xml.all("w:body").count == 1
    else {
      throw Authoring.Failure.unsupported("Expected a Word document body")
    }
    self.body = body
    var paragraph = 0
    var table = 0
    for node in body.children {
      try Task.checkCancellation()
      switch node.tag {
      case "p":
        paragraph += 1
        bodyCount += 1
        if let item = WordItem(node, .paragraph(paragraph)) { items.append(item) }
      case "tbl":
        table += 1
        bodyCount += 1
        if let cells = Self.cells(node, table: table) { items += cells }
      default: break
      }
    }
  }

  static func cells(_ node: WordNode, table: Int) -> [WordItem]? {
    guard
      !node.contains(["gridSpan", "vMerge", "hMerge", "gridBefore", "gridAfter", "ins", "del"]),
      node.children.allSatisfy({ ["tblPr", "tblGrid", "tr"].contains($0.tag) })
    else { return nil }
    var result: [WordItem] = []
    for (r, row) in node.children.filter({ $0.tag == "tr" }).enumerated() {
      guard row.children.allSatisfy({ ["trPr", "tc", "tblPrEx"].contains($0.tag) }) else {
        return nil
      }
      for (c, cell) in row.children.filter({ $0.tag == "tc" }).enumerated() {
        let content = cell.children.filter { $0.tag != "tcPr" }
        if content.count == 1, let p = content.first, p.tag == "p",
          let item = WordItem(p, .cell(table: table, row: r + 1, column: c + 1))
        {
          result.append(item)
        }
      }
    }
    return result
  }
}

struct WordItem {
  let paragraph: WordNode
  let target: Authoring.WordTarget
  var pieces: [(PartXML.Element, String)] = []

  init?(_ p: WordNode, _ location: Authoring.WordLocation) {
    guard
      !p.contains([
        "sectPr", "del", "ins", "moveFrom", "moveTo", "pPrChange", "rPrChange", "vanish",
        "webHidden", "specVanish", "",
      ])
    else { return nil }
    paragraph = p
    for run in p.children where run.tag != "pPr" {
      if ["bookmarkStart", "bookmarkEnd"].contains(run.tag) { continue }
      guard run.tag == "r" else { return nil }
      for part in run.children {
        let e = part.element
        switch part.tag {
        case "rPr": continue
        case "t" where part.children.isEmpty:
          let visible =
            e.attributes["xml:space"] == "preserve"
            ? e.text : e.text.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
          pieces.append((e, visible))
        case "br" where e.attributes.isEmpty: pieces.append((e, "\n"))
        case "tab": pieces.append((e, "\t"))
        default: return nil
        }
      }
    }
    target = .init(
      location: location, text: pieces.map(\.1).joined(),
      style: p.first("pPr")?.first("pStyle")?.element.attributes["w:val"])
  }

  func replacing(with text: String, xml: PartXML) -> [OOXMLSourceXML.Splice] {
    let p = paragraph.element
    if pieces.isEmpty {
      if let run = paragraph.children.first(where: { $0.tag == "r" && !$0.element.selfClosing }) {
        let end = run.element.body.upperBound
        return [.init(range: end..<end, replacement: Authoring.wordText(text))]
      }
      let run = "<w:r>" + Authoring.wordText(text) + "</w:r>"
      if p.selfClosing {
        return [
          .init(
            range: p.opening,
            replacement: String(xml.string(p.opening).dropLast(2)) + ">" + run + "</w:p>")
        ]
      }
      return [.init(range: p.body.upperBound..<p.body.upperBound, replacement: run)]
    }
    // Leave unchanged runs byte-for-byte intact. Put the changed span in
    // the first affected run, retaining the formatting of the suffix.
    let old = target.text.unicodeScalars
    let new = text.unicodeScalars
    let prefix = zip(old, new).lazy.prefix(while: ==).count
    if prefix == old.count && prefix == new.count { return [] }
    let suffix = zip(old.reversed(), new.reversed()).lazy.prefix(min(old.count, new.count) - prefix)
      .prefix(while: ==).count
    let end = old.count - suffix
    let delta = String(new.dropFirst(prefix).dropLast(suffix))
    var offset = 0
    var inserted = false
    var edits: [OOXMLSourceXML.Splice] = []
    for (e, string) in pieces {
      let scalars = string.unicodeScalars
      let start = offset
      offset += scalars.count
      if prefix == end {
        guard !inserted, offset >= prefix else { continue }
      } else if offset <= prefix || start >= end {
        continue
      }
      let left = String(scalars.prefix(max(0, prefix - start)))
      let right = String(scalars.suffix(max(0, offset - end)))
      let replacement = left + (inserted ? "" : delta) + right
      edits.append(.init(range: e.range, replacement: Authoring.wordText(replacement)))
      inserted = true
    }
    return edits
  }
}
