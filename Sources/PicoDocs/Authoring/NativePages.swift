import Foundation

extension Authoring {
  /// Experimental native word processing with built-in paragraph styles.
  public static func pages(_ document: Document) throws -> Data {
    typealias W = NativeWriter
    guard document.header == nil, document.footer == nil, document.pageNumbers != true,
      document.theme == nil
    else {
      throw Failure.unsupported("Use DOCX for headers, footers, numbering or custom themes")
    }
    guard document.blocks.count <= 10000 else {
      throw Failure.limit("Use at most 10,000 Pages blocks")
    }
    var text = ""
    var runs: [UInt8] = []
    var offset = 0
    var count = 0
    var budget = 2_000_000
    var styles = Set<Int>()
    let body = 1_731_486
    func paragraph(_ value: String, _ style: Int, literal: Bool = false) throws {
      try Task.checkCancellation()
      try checkText(value, limit: 500000)
      budget -= value.utf8.count + 1
      guard budget >= 0 else { throw Failure.limit("Pages body exceeds 2 MB") }
      let plain = literal ? value : MarkdownInlineParser.parse(value).plainText
      guard !plain.contains("\u{fffc}") else { throw Failure.invalid("Remove attachment markers") }
      for line in plain.components(separatedBy: "\n") {
        count += 1
        guard count <= 10000 else { throw Failure.limit("At most 10,000 Pages paragraphs") }
        if count > 1 {
          text += "\n"
          offset += 1
        }
        runs += W.field(1, W.scalar(1, offset) + W.ref(2, style))
        styles.insert(style)
        text += line
        offset += line.utf16.count
      }
    }
    for block in document.blocks {
      switch block {
      case .heading(let title, let level):
        guard (1...6).contains(level) else { throw Failure.invalid("Heading level must be 1–6") }
        try paragraph(title, count == 0 && level == 1 ? 1_731_466 : 1_731_476 + min(3, level))
      case .paragraph(let value): try paragraph(value, body)
      case .code(let value): try paragraph(value, body, literal: true)
      case .nestedList(let entries):
        var available = 10000 - count
        let list = try Authoring.nestedList(entries) { text in
          guard available > 0 else { throw Failure.limit("At most 10,000 Pages paragraphs") }
          available -= 1
          try checkText(text, limit: 32768)
        }
        for line in list.paragraphs() {
          let marker = line.continuation ? "" : (line.number.map { "\($0). " } ?? "• ")
          try paragraph(String(repeating: "  ", count: line.level) + marker + line.text, body)
        }
      case .list(let items, let ordered, let numbers):
        if let numbers {
          guard ordered, numbers.count == items.count,
            numbers.allSatisfy({ (0...999_999_999).contains($0) })
          else { throw Failure.invalid("Supply one valid number per ordered item") }
        }
        for (i, item) in items.enumerated() {
          try checkText(item, limit: 32768)
          try paragraph((ordered ? "\(numbers?[i] ?? i + 1). " : "• ") + item, body)
        }
      default:
        throw Failure.unsupported("Use DOCX for images, tables and explicit page or section breaks")
      }
    }
    var writer = try W("Letter")
    if !text.isEmpty {
      // The blank's character and section styles remain at UTF-16 offset zero.
      try writer.update(
        W.document, type: 2001, id: 1_732_536, references: styles.sorted() + [1_731_456, 1_732_608]
      ) { payload in
        try W.setting(payload, [3: W.field(3, Array(text.utf8)), 5: W.field(5, runs)])
      }
    }
    let result = try writer.parts.data()
    guard try PagesEditor().editableText(result).utf8.elementsEqual(text.utf8) else {
      throw W.invalid
    }
    return result
  }
}
