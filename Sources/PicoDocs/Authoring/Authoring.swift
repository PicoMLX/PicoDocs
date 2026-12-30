import Foundation

#if canImport(ImageIO)
  import ImageIO
#endif

/// Stateless, in-memory authoring. Asset keys are opaque identifiers, never paths or URLs.
public enum Authoring {
  public enum Failure: Error, LocalizedError, Equatable {
    case invalid(String), unsupported(String), limit(String), stale(String)
    public var errorDescription: String? {
      switch self {
      case .invalid(let reason): "Invalid input: \(reason)"
      case .unsupported(let reason): "Unsupported operation: \(reason)"
      case .limit(let reason): "Resource limit: \(reason)"
      case .stale(let reason): "Check original content: \(reason)"
      }
    }
  }
  public struct Theme: Codable, Sendable {
    public var ink, paper, accent, tint, heading, body: String
    public init(
      ink: String, paper: String, accent: String, tint: String, heading: String = "Georgia",
      body: String = "Arial"
    ) {
      self.ink = ink
      self.paper = paper
      self.accent = accent
      self.tint = tint
      self.heading = heading
      self.body = body
    }
    public static let graphite = Theme(
      ink: "222831", paper: "FDFAF5", accent: "B33C23", tint: "EDEAE5", heading: "Helvetica Neue")
    public static let iris = Theme(
      ink: "231A45", paper: "FBFAFF", accent: "6147CB", tint: "EBE8FA", heading: "Arial")
    public static let grove = Theme(
      ink: "103C35", paper: "FFFCF5", accent: "BC572E", tint: "E4EEE8")
    public static let coast = Theme(
      ink: "162E51", paper: "FFFFFF", accent: "006BBD", tint: "EAF3FB", heading: "Arial")
    public static let plum = Theme(ink: "412636", paper: "FFF9F6", accent: "9D3158", tint: "F3E8EF")
    func validate() throws {
      for color in [ink, paper, accent, tint] { try checkColor(color) }
      for font in [heading, body] {
        guard (1...64).contains(font.utf8.count),
          font.unicodeScalars.allSatisfy({
            CharacterSet.alphanumerics.contains($0) || " -.".unicodeScalars.contains($0)
          })
        else { throw Failure.invalid("Use a plain font family name") }
      }
    }
  }

  public struct Asset: Codable, Sendable {
    public var data: Data
    public var alt: String?
    public init(_ data: Data, alt: String? = nil) {
      self.data = data
      self.alt = alt
    }
  }
  public typealias Assets = [String: Asset]

  public struct Frame: Codable, Sendable {
    public var x, y, width, height: Double
    public init(_ x: Double, _ y: Double, _ width: Double, _ height: Double) {
      self.x = x
      self.y = y
      self.width = width
      self.height = height
    }
    func validate() throws {
      guard x >= 0, y >= 0, width >= 1, height >= 1, x + width <= 960, y + height <= 540 else {
        throw Failure.invalid("Frame must fit within 960 × 540 points")
      }
    }
  }
  public struct Picture: Codable, Sendable {
    public enum Fit: String, Codable, Sendable { case contain, cover }
    public var asset: String
    public var fit: Fit?
    public var frame: Frame?
    public init(_ asset: String, fit: Fit? = nil, frame: Frame? = nil) {
      self.asset = asset
      self.fit = fit
      self.frame = frame
    }
  }
  public struct Shape: Codable, Sendable {
    public var frame: Frame
    public var fill: String?
    public var text: String?
    public var size: Double?
    public var color: String?
    public init(
      _ frame: Frame, fill: String? = nil, text: String? = nil, size: Double? = nil,
      color: String? = nil
    ) {
      self.frame = frame
      self.fill = fill
      self.text = text
      self.size = size
      self.color = color
    }
  }
  public struct Slide: Codable, Sendable {
    public enum Layout: String, Codable, Sendable {
      case title, section, text, textImage, twoColumns, comparison, table, closing, blank
      case agenda, metrics, timeline, gallery, quote
    }
    /// Semantic content, in reading order. Gallery images are keys in the caller's asset map.
    public struct Entry: Codable, Sendable {
      public var title: String
      public var detail, value, image: String?
      public var fit: Picture.Fit?
      public init(
        _ title: String, detail: String? = nil, value: String? = nil, image: String? = nil,
        fit: Picture.Fit? = nil
      ) {
        self.title = title
        self.detail = detail
        self.value = value
        self.image = image
        self.fit = fit
      }
    }
    public var title: String
    public var layout: Layout?
    public var body, second: String?
    public var rows: [[String]]?
    public var image: Picture?
    public var notes, background: String?
    public var shapes: [Shape]?
    public var plot: Plot?
    public var entries: [Entry]?
    public init(
      _ title: String, layout: Layout? = nil, body: String? = nil, second: String? = nil,
      rows: [[String]]? = nil, image: Picture? = nil, notes: String? = nil,
      background: String? = nil, shapes: [Shape]? = nil, plot: Plot? = nil, entries: [Entry]? = nil
    ) {
      self.title = title
      self.layout = layout
      self.body = body
      self.second = second
      self.rows = rows
      self.image = image
      self.notes = notes
      self.background = background
      self.shapes = shapes
      self.plot = plot
      self.entries = entries
    }
  }
  public struct Presentation: Codable, Sendable {
    public var slides: [Slide]
    public var theme: Theme?
    /// Allow text and tables to flow onto follow-up pages on canvas-based outputs.
    public var continuations: Bool?
    public init(_ slides: [Slide], theme: Theme? = nil, continuations: Bool? = nil) {
      self.continuations = continuations
      self.slides = slides
      self.theme = theme
    }
    public init(markdown: String, theme: Theme? = nil) throws {
      try self.init(markdown: markdown, theme: theme, nativeBullets: false)
    }
    init(markdown: String, theme: Theme? = nil, nativeBullets: Bool) throws {
      try checkText(markdown, limit: 4_000_000)
      let result = ConverterResult(sections: [DocumentSection(markdown: markdown)])
      try OfficeDocumentBlocks.validateInput(result)
      let split = try PPTXExporter.slides(from: result, splitOnRules: true)
      self.init(
        try split.enumerated().map { index, slide in
          var image: Picture?
          var lines: [String] = []
          for paragraph in slide.body {
            if let nodes = paragraph.inlines, nodes.count == 1,
              case .image(_, let source) = nodes[0]
            {
              guard image == nil else { throw Failure.invalid("Use one image per Markdown slide") }
              image = Picture(source, fit: .cover)
            } else {
              // The native Keynote title-and-bullets master adds its own glyph.
              let marker: String
              switch paragraph.ordered {
              case true: marker = "\(paragraph.number). "
              case false: marker = nativeBullets ? "" : "• "
              case nil: marker = ""
              }
              lines.append(marker + paragraph.text)
            }
          }
          return Slide(
            slide.title, layout: index == 0 ? .title : image == nil ? .text : .textImage,
            body: lines.joined(separator: "\n"), image: image)
        }, theme: theme)
    }
  }

  static func checkColor(_ value: String) throws {
    guard value.utf8.count == 6,
      value.utf8.allSatisfy({
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
      })
    else { throw Failure.invalid("Use six hexadecimal digits for colors") }
  }
  static func checkText(_ text: String, limit: Int = 32767) throws {
    guard text.utf8.count <= limit else {
      throw Failure.limit("Shorten text to \(limit) UTF-8 bytes")
    }
    guard text.unicodeScalars.allSatisfy(OOXMLPackageWriter.isValidXMLScalar) else {
      throw Failure.invalid("Remove XML control characters")
    }
  }
  struct Media {
    let asset: Asset
    let name: String
    let ratio: Double
    init(_ asset: Asset, index: Int) throws {
      let bytes = asset.data
      guard bytes.count <= 16 * 1024 * 1024, let (w, h) = OfficeImageDimensions.read(bytes),
        w * h <= 24_000_000, w >= 1, h >= 1
      else { throw Failure.invalid("Use a PNG or JPEG up to 16 MiB and 24 MP") }
      let ext: String
      if bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
        bytes.dropFirst(12).starts(with: "IHDR".utf8), bytes.suffix(8).starts(with: "IEND".utf8)
      {
        ext = "png"
      } else if bytes.starts(with: [255, 216]), bytes.suffix(2) == [255, 217] {
        ext = "jpeg"
      } else {
        throw Failure.invalid("Supply complete PNG or JPEG bytes")
      }
      try checkText(asset.alt ?? "", limit: 1024)
      self.asset = asset
      name = "image\(index).\(ext)"
      #if canImport(ImageIO)
        if let source = CGImageSourceCreateWithData(bytes as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let orientation = properties[kCGImagePropertyOrientation as String] as? Int,
          (5...8).contains(orientation)
        {
          ratio = h / w
        } else {
          ratio = w / h
        }
      #else
        ratio = w / h
      #endif
    }
  }
  static func media(_ assets: Assets) throws -> [String: Media] {
    guard assets.count <= 256 else { throw Failure.limit("At most 256 assets") }
    var result: [String: Media] = [:]
    var remaining = 64 * 1024 * 1024
    for (key, asset) in assets {
      remaining -= asset.data.count
      guard remaining >= 0, !key.isEmpty, key.utf8.count <= 256 else {
        throw Failure.limit("Use short asset keys and at most 64 MiB total")
      }
      result[key] = try Media(asset, index: result.count + 1)
    }
    return result
  }
}
