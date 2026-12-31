import Foundation

extension Authoring {
  public struct SlideStyle: Codable, Sendable {
    public var frame: Frame?
    public var size: Double?
    public var color, font, fill: String?
    public var bold: Bool?

    public init(
      frame: Frame? = nil, size: Double? = nil, color: String? = nil,
      font: String? = nil, fill: String? = nil, bold: Bool? = nil
    ) {
      self.frame = frame
      self.size = size
      self.color = color
      self.font = font
      self.fill = fill
      self.bold = bold
    }
  }
}

extension PartXML {
  /// Elements are recorded in postorder. Skip entire subtrees after their root.
  func children(of parent: Element) -> [Element] {
    var boundary = parent.body.upperBound
    var result = [Element]()
    for e in elements.reversed()
    where parent.body.contains(e.opening.lowerBound) && e.opening.lowerBound < boundary {
      result.append(e)
      boundary = e.opening.lowerBound
    }
    return result.reversed()
  }
}

extension AuthoringParts {
  mutating func setBackground(_ path: String, color: String) throws {
    try Authoring.checkColor(color)
    let slide = try xml(path)
    let content = try slide.one("p:cSld")
    let old = slide.all("p:bg", in: content)
    if old.isEmpty {
      let start = try slide.one("p:spTree", in: content).opening.lowerBound
      try patch(
        path,
        [
          .init(
            range: start..<start,
            replacement: "<p:bg><p:bgPr>\(Authoring.solid(color))<a:effectLst/></p:bgPr></p:bg>")
        ])
    } else {
      let props = try slide.one("p:bgPr", in: slide.one("p:bg", in: content))
      let fill = try slide.one("a:solidFill", in: props)
      let rgb = try slide.one("a:srgbClr", in: fill)
      try patch(path, [slide.attribute("val", color, on: rgb)])
    }
  }

  mutating func design(_ path: String, id: UInt32, expected: String, style: Authoring.SlideStyle)
    throws
  {
    let slide = try xml(path)
    let unsupported = Failure.unsupported("Choose an ungrouped shape with explicit formatting")
    let ids = slide.all("p:cNvPr").filter { $0.attributes["id"].flatMap(UInt32.init) == id }
    guard ids.count == 1, let marker = ids.first,
      let shape = try slide.children(of: slide.one("p:spTree")).first(where: {
        $0.qualifiedName == "p:sp" && $0.body.contains(marker.opening.lowerBound)
      }), try slide.one("p:cNvPr", in: shape).opening == marker.opening,
      slide.all("a:fld", in: shape).isEmpty, slide.all("a:br", in: shape).isEmpty
    else { throw unsupported }
    let runs = slide.all("a:r", in: shape)
    let text = slide.all("a:t", in: shape)
    guard text.count == runs.count, runs.count <= 128, slide.elements.count <= 20000 else {
      throw unsupported
    }
    let paragraphs = slide.all("a:p", in: shape)
    guard paragraphs.count <= 128 else { throw unsupported }
    let actual = paragraphs.map { p in
      text.filter { p.body.contains($0.opening.lowerBound) }.map(\.text).joined()
    }.joined(separator: "\n")
    guard actual.utf8.elementsEqual(expected.utf8) else {
      throw Failure.stale("Refresh the shape text")
    }
    var edits: [OOXMLSourceXML.Splice] = []
    let props = try slide.one("p:spPr", in: shape)
    if let frame = style.frame {
      try frame.validate()
      let transforms = slide.all("a:xfrm", in: props)
      if transforms.isEmpty && !props.selfClosing {
        let start = props.body.lowerBound
        edits.append(
          .init(range: start..<start, replacement: "<a:xfrm>\(frame.transform)</a:xfrm>"))
      } else {
        let transform = try slide.one("a:xfrm", in: props)
        let off = try slide.one("a:off", in: transform)
        let ext = try slide.one("a:ext", in: transform)
        for (element, key, value) in [
          (off, "x", frame.x), (off, "y", frame.y), (ext, "cx", frame.width),
          (ext, "cy", frame.height),
        ] {
          edits.append(try slide.attribute(key, String(Int(value * 12700)), on: element))
        }
      }
    }
    if let fill = style.fill {
      try Authoring.checkColor(fill)
      let fills = slide.children(of: props).filter {
        ["a:noFill", "a:solidFill"].contains($0.qualifiedName)
      }
      guard fills.count == 1 else { throw unsupported }
      edits.append(.init(range: fills[0].range, replacement: Authoring.solid(fill)))
    }
    if style.color != nil || style.size != nil || style.font != nil || style.bold != nil {
      guard !runs.isEmpty else { throw unsupported }
      if let size = style.size, !(8...144).contains(size) {
        throw Failure.invalid("Use 8–144 point type")
      }
      if let color = style.color { try Authoring.checkColor(color) }
      if let font = style.font {
        var test = Authoring.Theme.grove
        test.body = font
        try test.validate()
      }
      for run in runs {
        let r = try slide.one("a:rPr", in: run)
        if let size = style.size {
          edits.append(try slide.attribute("sz", String(Int((size * 100).rounded())), on: r))
        }
        if let bold = style.bold { edits.append(try slide.attribute("b", bold ? "1" : "0", on: r)) }
        if let font = style.font {
          edits.append(try slide.attribute("typeface", font, on: slide.one("a:latin", in: r)))
        }
        if let color = style.color {
          let fill = try slide.one("a:solidFill", in: r)
          edits.append(try slide.attribute("val", color, on: slide.one("a:srgbClr", in: fill)))
        }
      }
    }
    guard !edits.isEmpty else { throw Failure.invalid("Supply at least one design change") }
    try patch(path, edits)
  }
}
