import Foundation

extension Authoring {
  struct Placement {
    var frame: Frame
    var cropX = 0.0, cropY = 0.0
    init(_ picture: Picture, _ media: Media, defaultFrame: Frame) throws {
      var box = picture.frame ?? defaultFrame
      try box.validate()
      let scale = media.ratio * box.height / box.width
      if picture.fit == .cover {
        if scale > 1 { cropX = (1 - 1 / scale) / 2 } else { cropY = (1 - scale) / 2 }
      } else if scale > 1 {
        box.y += box.height * (1 - 1 / scale) / 2
        box.height /= scale
      } else {
        box.x += box.width * (1 - scale) / 2
        box.width *= scale
      }
      frame = box
    }
  }
  enum Item {
    case box(Frame, String?, String, String, Double, String, Bool)
    case picture(Media, Placement)
    case chart(Frame, ChartWriter)
    case table(Frame, [[String]], Double)
  }
  struct Canvas {
    let background: String
    let theme: Theme
    var items: [Item] = []
    var notes: String?
    init(_ slide: Slide, theme t: Theme, media: [String: Media]) throws {
      theme = t
      notes = slide.notes
      let layout =
        slide.layout ?? (slide.rows != nil ? .table : slide.image != nil ? .textImage : .text)
      let collection = [Slide.Layout.agenda, .metrics, .timeline, .gallery].contains(layout)
      guard collection == (slide.entries != nil), !collection || (slide.body == nil && slide.image == nil) else {
        throw Failure.invalid("Supply entries only for agenda, metrics, timeline and gallery slides")
      }
      let hero = [Slide.Layout.title, .section, .closing, .quote].contains(layout)
      background = slide.background ?? (hero ? t.ink : t.paper)
      try checkColor(background)
      try checkText(slide.notes ?? "")
      let ink = hero ? t.paper : t.ink
      let split = slide.image != nil && slide.image?.frame == nil
      let width = split ? 454.0 : 852.0
      if layout != .blank && layout != .quote {
        let top = hero ? 124.0 : 32.0
        try box(Frame(54, top, 62, 5), fill: t.accent)
        try box(
          Frame(54, top + 19, width, hero ? 155 : 78), slide.title, hero ? 48 : 34, ink, bold: true)
      }
      let content = Frame(54, hero ? 311 : 151, width, hero ? 174 : 338)
      if let plot = slide.plot {
        guard layout == .text, slide.body == nil, slide.image == nil, slide.rows == nil else {
          throw Failure.invalid("Use plot on a title-only text slide")
        }
        items.append(.chart(content, try plot.writer(t)))
      } else if let entries = slide.entries {
        try collectionLayout(layout, entries: entries, media: media)
      } else if layout == .quote {
        guard let quote = slide.body, !quote.isEmpty, !slide.title.isEmpty else {
          throw Failure.invalid("Use body for the quotation and title for attribution")
        }
        try box(Frame(54, 72, 62, 5), fill: t.accent)
        try box(Frame(54, 112, width, 254), quote, split ? 36 : 44, ink, bold: true)
        try box(Frame(54, 404, width, 72), slide.title, 20, ink)
      } else if layout == .comparison || layout == .table {
        guard let rows = slide.rows, (2...12).contains(rows.count), let first = rows.first,
          (1...8).contains(first.count), rows.allSatisfy({ $0.count == first.count }),
          layout != .comparison || first.count == 3
        else {
          throw Failure.invalid(
            "Supply a rectangular table with a header, 2–12 rows and ≤8 columns (three for comparison)"
          )
        }
        let frame = Frame(54, 151, split ? 564 : 852, min(338, Double(rows.count) * 69))
        let cell = Frame(
          0, 0, frame.width / Double(first.count) - 18, frame.height / Double(rows.count) - 9)
        var size = 18.0
        for row in rows { for value in row { size = try Self.fit(value, cell, size) } }
        items.append(.table(frame, rows, size))
      } else if layout == .twoColumns {
        guard !split, let second = slide.second else {
          throw Failure.invalid("Supply second column and give any overlay an explicit frame")
        }
        for (x, value) in [(54.0, slide.body ?? ""), (496.0, second)] {
          try box(Frame(x, 151, 409, 338), fill: t.tint)
          try box(Frame(x + 23, 175, 363, 289), value, 23, t.ink)
        }
      } else if let body = slide.body {
        try box(content, body, hero ? 23 : 25, ink)
      }
      guard slide.second == nil || layout == .twoColumns,
        slide.rows == nil || layout == .comparison || layout == .table,
        slide.body == nil || slide.rows == nil, layout != .textImage || slide.image != nil,
        layout != .blank || slide.title.isEmpty
      else { throw Failure.invalid("Content does not match slide layout") }
      if let picture = slide.image {
        guard let asset = media[picture.asset] else {
          throw Failure.invalid("Missing image asset \(picture.asset.prefix(80))")
        }
        let frame =
          slide.rows != nil
          ? Frame(639, 151, 267, 338) : hero ? Frame(553, 0, 407, 540) : Frame(540, 151, 366, 338)
        items.append(.picture(asset, try Placement(picture, asset, defaultFrame: frame)))
      }
      guard (slide.shapes?.count ?? 0) <= 64 else {
        throw Failure.limit("Use at most 64 overlay shapes")
      }
      for shape in slide.shapes ?? [] {
        try box(
          shape.frame, shape.text ?? "", shape.size ?? 20, shape.color ?? ink, fill: shape.fill)
      }
    }
    mutating func box(
      _ frame: Frame, _ text: String = "", _ size: Double = 20, _ color: String = "000000",
      bold: Bool = false, fill: String? = nil
    ) throws {
      try frame.validate()
      try checkColor(color)
      if let fill { try checkColor(fill) }
      guard (10...96).contains(size) else { throw Failure.invalid("Font size must be 10–96 pt") }
      items.append(
        .box(
          frame, fill, text, bold ? theme.heading : theme.body, try Self.fit(text, frame, size),
          color, bold))
    }
    /// Conservative wrap estimate for platforms without font measurement.
    static func fit(_ text: String, _ frame: Frame, _ maximum: Double) throws -> Double {
      try checkText(text, limit: 8192)
      if text.isEmpty { return maximum }
      var size = maximum
      while size >= 10 {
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
        if Double(lines) * size * 1.32 <= frame.height { return size }
        size -= 1
      }
      throw Failure.invalid("Shorten or split overflowing text near ‘\(text.prefix(32))’")
    }
  }
  static func canvases(_ deck: Presentation, _ assets: Assets) throws -> [Canvas] {
    guard (1...500).contains(deck.slides.count) else { throw Failure.limit("Use 1–500 slides") }
    let theme = deck.theme ?? .grove
    try theme.validate()
    let images = try media(assets)
    var result: [Canvas] = []
    var budget = 8_000_000
    for slide in deck.slides {
      try Task.checkCancellation()
      let canvas = try Canvas(slide, theme: theme, media: images)
      budget -= try JSONEncoder().encode(slide).count
      guard budget >= 0 else { throw Failure.limit("Use at most 8 MB of slide content") }
      result.append(canvas)
    }
    return result
  }
}
