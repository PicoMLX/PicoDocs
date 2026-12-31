import Foundation

#if canImport(CoreText)
  import CoreText
#endif

extension Authoring.Canvas {
  static func fits(
    _ text: String, in frame: Authoring.Frame, font: String, size: Double, bold: Bool
  ) -> Bool {
    if text.isEmpty { return true }
    #if canImport(CoreText)
      var face = CTFontCreateWithName(font as CFString, size, nil)
      if bold,
        let strong = CTFontCreateCopyWithSymbolicTraits(face, size, nil, .traitBold, .traitBold)
      {
        face = strong
      }
      let attrs: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): face]
      let string = NSAttributedString(string: text, attributes: attrs)
      let setter = CTFramesetterCreateWithAttributedString(string)
      let rect = CGRect(x: 0, y: 0, width: frame.width * 0.97, height: frame.height * 0.96)
      let layout = CTFramesetterCreateFrame(
        setter, CFRange(), CGPath(rect: rect, transform: nil), nil)
      guard CTFrameGetVisibleStringRange(layout).length == string.length else { return false }
      let lines = CTFrameGetLines(layout) as! [CTLine]
      let count = lines.count + (text.last?.isNewline == true ? 1 : 0)
      return Double(count) * size * 1.18 <= frame.height
        && lines.allSatisfy {
          CTLineGetTypographicBounds($0, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth($0)
            <= frame.width
        }
    #else
      var lines = 1
      var width = 0.0
      for token in text.components(separatedBy: " ") {
        for (index, line) in token.components(separatedBy: "\n").enumerated() {
          if index > 0 {
            lines += 1
            width = 0
          }
          let length = line.unicodeScalars.reduce(0.0) { $0 + ($1.isASCII ? 0.61 : 1.05) } * size
          if width > 0 && width + length > frame.width {
            lines += 1
            width = 0
          }
          lines += max(0, Int(ceil(length / frame.width)) - 1)
          width += length + size * 0.32
        }
      }
      return Double(lines) * size * 1.32 <= frame.height
    #endif
  }
}

extension Authoring.Presentation {
  /// Opt-in pagination is idempotent. Master assignment uses the expanded slide order.
  public func paginated() throws -> Self {
    guard continuations == true else { return self }
    let palette = theme ?? .grove
    try palette.validate()
    guard (1...500).contains(slides.count) else {
      throw Authoring.Failure.limit("Use 1–500 slides")
    }
    var output = [Authoring.Slide]()
    var budget = 8_000_000
    func append(_ slide: Authoring.Slide) throws {
      try Task.checkCancellation()
      budget -= try JSONEncoder().encode(slide).count
      guard output.count < 500, budget >= 0 else {
        throw Authoring.Failure.limit("Reduce content to 500 slides and 8 MB after pagination")
      }
      output.append(slide)
    }
    for original in slides {
      try Task.checkCancellation()
      var page = original
      let kind = page.layout ?? (page.rows != nil ? .table : page.image == nil ? .text : .textImage)
      if let rows = original.rows, rows.count > 9, [.table, .comparison].contains(kind) {
        guard rows.count <= 4001 else {
          throw Authoring.Failure.limit("Use at most 4000 table data rows")
        }
        // Balance the pages so the final slide never has a lone data row.
        let count = (rows.count - 1 + 7) / 8
        var index = 1
        for remaining in (1...count).reversed() {
          let next = index + (rows.count - index + remaining - 1) / remaining
          page.rows = [rows[0]] + rows[index..<next]
          try append(page)
          page.notes = nil
          index = next
        }
      } else if [.text, .textImage].contains(kind), let text = page.body, !text.isEmpty {
        try Authoring.checkText(text, limit: 500_000)
        let frame = Authoring.Frame(
          54, 151, page.image != nil && page.image?.frame == nil ? 454 : 852, 338)
        var rest = text[...]
        while !rest.isEmpty {
          // Binary search only a small grapheme-safe window, even on long documents.
          let window = rest.prefix(1600)
          var low = 0
          var high = window.count
          while low < high {
            let mid = (low + high + 1) / 2
            let value = String(window.prefix(mid))
            if value.utf8.count <= 8192
              && Authoring.Canvas.fits(value, in: frame, font: palette.body, size: 18, bold: false)
            {
              low = mid
            } else {
              high = mid - 1
            }
          }
          guard low > 0 else {
            throw Authoring.Failure.invalid("Shorten an unbreakable slide character")
          }
          let prefix = rest.prefix(low)
          var cut = prefix.endIndex
          if cut != rest.endIndex {
            let tail = prefix.suffix(max(1, low / 3))
            if let boundary = tail.lastIndex(where: \.isNewline)
              ?? tail.lastIndex(where: \.isWhitespace)
            {
              cut = rest.index(after: boundary)
            }
          }
          page.body = String(rest[..<cut])
          try append(page)
          page.notes = nil
          rest = rest[cut...]
        }
      } else {
        try append(original)
      }
    }
    return Self(output, theme: theme)
  }
}

extension Authoring {
  public struct LayoutWarning: Sendable, Codable {
    public enum Reason: String, Sendable, Codable { case overlap, smallText }
    public let slide, item: Int
    public let reason: Reason
    public let other: Int?
  }
  /// Indices describe the rendered order. Decorative bars and panel fills are excluded.
  public static func layoutWarnings(_ deck: Presentation, assets: Assets = [:]) throws
    -> [LayoutWarning]
  {
    layoutWarnings(try canvases(deck, assets))
  }

  static func layoutWarnings(_ pages: [Canvas]) -> [LayoutWarning] {
    var warnings = [LayoutWarning]()
    for (s, canvas) in pages.enumerated() {
      var placed = [(Int, Frame)]()
      for (i, item) in canvas.items.enumerated() {
        let frame: Frame
        var fontSize: Double?
        switch item {
        case .box(let box, _, let value, _, let size, _, _):
          if value.isEmpty { continue }
          frame = box
          fontSize = size
        case .picture(_, let picture): frame = picture.frame
        case .table(let box, _, let size):
          frame = box
          fontSize = size
        case .chart(let box, _): frame = box
        }
        if let size = fontSize, size < 14 {
          warnings.append(.init(slide: s + 1, item: i + 1, reason: .smallText, other: nil))
        }
        if let prior = placed.first(where: { _, box in
          min(box.x + box.width, frame.x + frame.width) - max(box.x, frame.x) > 1
            && min(box.y + box.height, frame.y + frame.height) - max(box.y, frame.y) > 1
        }) {
          warnings.append(.init(slide: s + 1, item: i + 1, reason: .overlap, other: prior.0))
        }
        placed.append((i + 1, frame))
      }
    }
    return warnings
  }
}
