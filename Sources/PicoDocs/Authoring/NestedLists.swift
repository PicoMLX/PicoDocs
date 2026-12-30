import Foundation

extension Authoring {
  /// Items at the same level are either all bullets or all numbered.
  /// A parent can resume its text after a child list without a new marker.
  public struct ListItem: Codable, Sendable {
    public enum Content: Codable, Sendable {
      case children([ListItem])
      case continuation(String)
    }

    public var text: String
    public var number: Int?
    public var following: [Content]?

    public init(_ text: String, number: Int? = nil, following: [Content]? = nil) {
      self.text = text
      self.number = number
      self.following = following
    }

    init(_ item: MarkdownList.Item) {
      // MarkdownList.parse starts each item with its marker's text, even when empty.
      var first = ""
      if case .text(let text) = item.content.first { first = text }
      self.init(first, number: item.number)
      if item.content.count > 1 {
        following = item.content.dropFirst().map {
          switch $0 {
          case .text(let text): return .continuation(text)
          case .list(let child): return .children(child.items.map(ListItem.init))
          }
        }
      }
    }
  }

  static func nestedList(
    _ items: [ListItem], level: Int = 0, admit: (String) throws -> Void = { _ in }
  ) throws -> MarkdownList {
    guard level < 9 else { throw Failure.limit("Use at most nine list levels") }
    guard let first = items.first else { throw Failure.invalid("Empty list") }
    let ordered = first.number != nil
    var list = MarkdownList(ordered: ordered)
    for item in items {
      try Task.checkCancellation()
      guard (item.number != nil) == ordered, (0...999_999_999).contains(item.number ?? 0) else {
        throw Failure.invalid("Use bullets or nonnegative numbers of up to nine digits per list")
      }
      try admit(item.text)
      var value = MarkdownList.Item(number: item.number, text: item.text)
      for content in item.following ?? [] {
        switch content {
        case .continuation(let text):
          try admit(text)
          value.content.append(.text(text))
        case .children(let children):
          value.content.append(.list(try nestedList(children, level: level + 1, admit: admit)))
        }
      }
      list.items.append(value)
    }
    return list
  }
}
