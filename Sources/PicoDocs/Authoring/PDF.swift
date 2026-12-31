import Foundation

#if canImport(CoreText) && canImport(CoreGraphics) && canImport(ImageIO)
  import CoreText
  import CoreGraphics
  import ImageIO

  extension Authoring {
    public static func pdf(document: Document, assets: Assets = [:]) throws -> Data {
      let media = try document.validated(assets)
      let writer = try PDFWriter(width: 612, height: 792, theme: document.palette)
      try writer.report(document, media)
      return try writer.finish()
    }
    public static func pdf(presentation: Presentation, assets: Assets = [:]) throws -> Data {
      let slides = try canvases(presentation, assets)
      let writer = try PDFWriter(width: 960, height: 540, theme: presentation.theme ?? .grove)
      for slide in slides { try writer.draw(slide) }
      return try writer.finish()
    }
  }

  private final class PDFWriter {
    typealias Frame = Authoring.Frame
    typealias Failure = Authoring.Failure
    let output = NSMutableData()
    let context: CGContext
    let height: Double
    let theme: Authoring.Theme
    var page = 0, y = 0.0, pixels = 150_000_000.0
    init(width: Double, height: Double, theme: Authoring.Theme) throws {
      self.height = height
      self.theme = theme
      var box = CGRect(x: 0, y: 0, width: width, height: height)
      guard let consumer = CGDataConsumer(data: output),
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)
      else { throw Failure.unsupported("PDF context unavailable") }
      self.context = context
    }
    func begin() throws {
      try Task.checkCancellation()
      if page > 0 { context.endPDFPage() }
      guard page < 1000, output.length < 128 * 1024 * 1024 else {
        throw Failure.limit("Split the PDF into smaller documents")
      }
      page += 1
      context.beginPDFPage(nil)
      context.textMatrix = .identity
    }
    func finish() throws -> Data {
      context.endPDFPage()
      context.closePDF()
      guard output.length <= 128 * 1024 * 1024 else { throw Failure.limit("PDF exceeds 128 MiB") }
      return output as Data
    }
    func rect(_ f: Frame) -> CGRect {
      CGRect(x: f.x, y: height - f.y - f.height, width: f.width, height: f.height)
    }
    func color(_ hex: String) -> CGColor {
      let rgb = Int(hex, radix: 16) ?? 0
      return CGColor(
        red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
        blue: Double(rgb & 255) / 255, alpha: 1)
    }
    func fill(_ frame: Frame, _ hex: String) {
      context.setFillColor(color(hex))
      context.fill(rect(frame))
    }
    func text(_ value: String, _ font: String, _ size: Double, _ ink: String, _ bold: Bool = false)
      -> CTFramesetter
    {
      var face = CTFontCreateWithName(font as CFString, size, nil)
      if bold,
        let strong = CTFontCreateCopyWithSymbolicTraits(face, size, nil, .traitBold, .traitBold)
      {
        face = strong
      }
      let attributes: [NSAttributedString.Key: Any] = [
        .init(kCTFontAttributeName as String): face,
        .init(kCTForegroundColorAttributeName as String): color(ink),
      ]
      return CTFramesetterCreateWithAttributedString(
        NSAttributedString(string: value, attributes: attributes))
    }
    func render(_ setter: CTFramesetter, _ frame: Frame, offset: Int = 0) -> Int {
      let region = CGPath(rect: rect(frame), transform: nil)
      let lines = CTFramesetterCreateFrame(
        setter, CFRange(location: offset, length: 0), region, nil)
      context.saveGState()
      context.textMatrix = .identity
      CTFrameDraw(lines, context)
      context.restoreGState()
      return CTFrameGetVisibleStringRange(lines).length
    }
    func label(
      _ value: String, _ frame: Frame, _ size: Double, _ ink: String, font: String? = nil,
      bold: Bool = false
    ) throws {
      if value.isEmpty { return }
      var point = size
      while point >= 8 {
        let setter = text(value, font ?? theme.body, point, ink, bold)
        let lines = CTFramesetterCreateFrame(
          setter, CFRange(), CGPath(rect: rect(frame), transform: nil), nil)
        if CTFrameGetVisibleStringRange(lines).length == value.utf16.count {
          _ = render(setter, frame)
          return
        }
        point -= 1
      }
      throw Failure.invalid("Text exceeds its PDF frame near \(value.prefix(32))")
    }
    func image(_ item: Authoring.Media, _ placement: Authoring.Placement) throws {
      guard let source = CGImageSourceCreateWithData(item.asset.data as CFData, nil),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
        let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
        let height = properties[kCGImagePropertyPixelHeight as String] as? Int
      else { throw Failure.invalid("Unreadable image") }
      let cost = Double(width) * Double(height)
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(width, height),
      ]
      guard width > 0, height > 0, cost <= 24_000_000, cost <= pixels,
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
      else { throw Failure.limit("Check image encoding and decoded pixel budget") }
      pixels -= cost
      let bounds = rect(placement.frame)
      let dx = bounds.width * placement.cropX / (1 - 2 * placement.cropX)
      let dy = bounds.height * placement.cropY / (1 - 2 * placement.cropY)
      context.saveGState()
      context.clip(to: bounds)
      context.interpolationQuality = .high
      context.draw(image, in: bounds.insetBy(dx: -dx, dy: -dy))
      context.restoreGState()
    }
    func row(_ values: [String], _ f: Frame, _ index: Int, _ size: Double) throws {
      fill(f, index == 0 ? theme.ink : index % 2 == 1 ? theme.tint : theme.paper)
      let width = f.width / Double(values.count)
      for (i, value) in values.enumerated() {
        let cell = Frame(f.x + Double(i) * width + 7, f.y + 5, width - 14, f.height - 8)
        try label(
          value, cell, size, index == 0 ? theme.paper : theme.ink, bold: index == 0 || i == 0)
      }
    }
    func draw(_ slide: Authoring.Canvas) throws {
      try begin()
      fill(Frame(0, 0, 960, 540), slide.background)
      for item in slide.items {
        switch item {
        case .box(let f, let bg, let value, let font, let size, let ink, let bold):
          if let bg { fill(f, bg) }
          try label(value, f, size, ink, font: font, bold: bold)
        case .picture(let media, let placement): try image(media, placement)
        case .table(let frame, let rows, let size):
          let h = frame.height / Double(rows.count)
          for (i, values) in rows.enumerated() {
            try row(values, Frame(frame.x, frame.y + Double(i) * h, frame.width, h), i, size)
          }
        case .chart(let frame, let plot):
          guard plot.chart.additionalValues?.isEmpty != false else {
            throw Authoring.Failure.unsupported("Export multi-series plots as PPTX")
          }
          let data = plot.sheet.rows.dropFirst()
          let values = data.compactMap { $0.last?.numeric }
          guard (1...12).contains(values.count), values.count == data.count else {
            throw Failure.unsupported("PDF charts accept 1–12 numeric values")
          }
          // Normalize each extent before adding them. A finite positive maximum
          // minus a finite negative minimum can overflow Double.
          let high = max(0, values.max() ?? 0)
          let low = min(0, values.min() ?? 0)
          let magnitude = max(high, -low)
          let scale = magnitude > 0 ? magnitude : 1
          let span = magnitude > 0 ? high / scale - low / scale : 1
          let height = low < 0 ? 184.0 : 205.0
          let bottom = frame.y + 63 + height
          let base = bottom + (low / scale) / span * height
          if low < 0 {
            fill(Frame(frame.x, base - 0.5, frame.width, 1), theme.ink)
          }
          let step = frame.width / Double(values.count)
          try label(
            plot.chart.title, Frame(frame.x, frame.y, frame.width, 34), 18, theme.accent, bold: true
          )
          for (i, row) in data.enumerated() {
            let x = frame.x + Double(i) * step
            let value = values[i]
            let h = (value / scale) / span * height
            let end = base - h
            fill(Frame(x + step * 0.15, min(base, end), step * 0.7, abs(h)),
                 value < 0 ? theme.accent : theme.ink)
            // Foundation's default precision can round small measurements to zero.
            // Keep grouping for ordinary integers and preserve significant digits otherwise.
            let grouped = abs(value) < 1e15 && value.rounded() == value
            let amount = value == 0 ? "0" : (grouped ? value.formatted() : String(value))
            let labelY = value < 0 ? end + 2 : end - 25
            try label(
              amount, Frame(x + step * 0.15, labelY, step * 0.8, 24), 17,
              theme.ink, bold: true)
            try label(
              row.first?.label ?? "", Frame(x + step * 0.15, frame.y + 278, step * 0.85, 55), 16,
              theme.ink)
          }
        }
      }
    }

    func report(_ doc: Authoring.Document, _ assets: [String: Authoring.Media]) throws {
      func next() throws {
        try begin()
        fill(Frame(0, 0, 612, 792), theme.paper)
        try label(doc.header ?? "", Frame(60, 31, 490, 22), 10, theme.ink, bold: true)
        fill(Frame(60, 55, 492, 1), theme.accent)
        fill(Frame(60, 736, 492, 1), theme.tint)
        try label(doc.footer ?? "", Frame(60, 748, 421, 22), 9, theme.ink)
        if doc.pageNumbers == true {
          try label(String(page), Frame(523, 747, 38, 22), 10, theme.ink, bold: true)
        }
        y = 76
      }
      func space(_ points: Double) throws { if y + points > 714 { try next() } }
      func plain(_ value: String) -> String { MarkdownInlineParser.parse(value).plainText }
      func paragraph(
        _ value: String, _ size: Double = 12, heading: Bool = false, indent: Double = 0, literal: Bool = false
      ) throws {
        let value = literal ? value : plain(value)
        let setter = text(
          value, literal ? "Courier" : heading ? theme.heading : theme.body, size, heading ? theme.accent : theme.ink,
          heading)
        var offset = 0
        let count = value.utf16.count
        while offset < count {
          try space(heading ? size * 2 + 38 : size * 1.6)
          let area = Frame(60 + indent, y, 492 - indent, 714 - y)
          let n = render(setter, area, offset: offset)
          guard n > 0 else { throw Failure.invalid("Unable to paginate paragraph") }
          let bounds = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: offset, length: n), nil,
            CGSize(width: area.width, height: 10000), nil)
          y += ceil(bounds.height) + 12
          offset += n
          if offset < count { try next() }
        }
      }
      try next()
      for block in doc.blocks {
        try Task.checkCancellation()
        switch block {
        case .heading(let value, let level):
          try paragraph(value, level == 1 ? 27 : 17, heading: true)
        case .paragraph(let value): try paragraph(value)
        case .code(let code): try paragraph(code, 11, literal: true)
        case .nestedList(let entries):
          for line in try Authoring.nestedList(entries).paragraphs() {
            let marker = line.continuation ? "" : (line.number.map { "\($0). " } ?? "•  ")
            try paragraph(marker + line.text, indent: 12 + 18 * Double(line.level))
          }
        case .list(let lines, let ordered, let numbers):
          for (i, line) in lines.enumerated() {
            try paragraph((ordered ? "\(numbers?[i] ?? i + 1). " : "•  ") + line, indent: 12)
          }
        case .pageBreak, .sectionBreak: try next()
        case .image(let key):
          guard let media = assets[key] else { throw Failure.invalid("Missing image") }
          let h = min(220, 492 / media.ratio)
          try space(h + 12)
          let f = Frame(60, y, 492, max(1, h))
          // Report coordinates are independent of the slide viewport.
          var placement = try Authoring.Placement(
            .init(key), media, defaultFrame: Frame(0, 0, 492, f.height))
          placement.frame.x += 60
          placement.frame.y += y
          try image(media, placement)
          y += h + 16
        case .table(let rows):
          let header = rows[0].map(plain)
          func measured(_ values: [String]) throws -> Double {
            let width = 492 / Double(values.count) - 14
            var h = 28.0
            for value in values {
              let setter = text(value, theme.body, 10, theme.ink, true)
              let bounds = CTFramesetterSuggestFrameSizeWithConstraints(
                setter, CFRange(), nil, CGSize(width: width, height: 10000), nil)
              h = max(h, ceil(bounds.height) + 14)
            }
            guard h <= 300 else { throw Failure.invalid("Split tall table cells") }
            return h
          }
          let hh = try measured(header)
          for (i, values) in rows.enumerated() {
            let strings = values.map(plain)
            let h = try measured(strings)
            let extra = i == 0 && rows.count > 1 ? try measured(rows[1].map(plain)) : 0
            if y + h + extra > 714 {
              try next()
              if i > 0 {
                try row(header, Frame(60, y, 492, hh), 0, 10)
                y += hh
              }
            }
            try row(strings, Frame(60, y, 492, h), i, 10)
            y += h
          }
          y += 16
        }
      }
    }
  }
#endif
