import Foundation

extension Authoring {
  /// All positions are one-based. A move destination is the final slide position.
  public enum SlideEdit: Codable, Sendable {
    case replace(slide: Int, shape: UInt32, paragraph: Int, find: String, with: String)
    case move(slide: Int, to: Int)
    case duplicate(slide: Int)
    case remove(slide: Int)
    case append(Slide)
    case picture(slide: Int, image: Picture)
    case replacePicture(slide: Int, number: Int, asset: String)
    case cell(slide: Int, table: Int, row: Int, column: Int, expected: String, value: String)
    case design(slide: Int, shape: UInt32, expected: String, style: SlideStyle)
    case background(slide: Int, color: String)
    case seriesValue(slide: Int, series: Int, point: Int, expected: Double, value: Double)
    case chartValue(slide: Int, point: Int, expected: Double, value: Double)
    case masterFooter(expected: String, text: String)
    case notes(slide: Int, text: String)
  }
}

extension PowerPointTextEditor {
  public func applying(_ edit: Authoring.SlideEdit, to data: Data, assets: Authoring.Assets = [:])
    throws -> Data
  {
    var deck = try Deck(data)
    guard !deck.isProtected else { throw EditError.unsupportedPresentation }
    func at(_ index: Int) throws -> Deck.Slide {
      guard index > 0, index <= deck.slides.count else {
        throw Authoring.Failure.invalid("Use an existing slide number starting at 1")
      }
      return deck.slides[index - 1]
    }
    if case .replace(let slide, let shape, let paragraph, let find, let replacement) = edit {
      let source = try deck.text(of: at(slide))
      let targets = source.targets.filter {
        $0.run.shapeID == shape && $0.run.paragraphNumber == paragraph
      }
      guard !targets.isEmpty, targets.count <= 256, !find.isEmpty
      else { throw EditError.staleRun }
      let joined = targets.map(\.run.text).joined()
      guard let range = joined.range(of: find, options: .literal),
        joined.range(of: find, options: [.literal, .backwards]) == range
      else { throw EditError.staleRun }
      try Authoring.checkText(replacement)
      let start = joined[..<range.lowerBound].utf8.count
      let end = start + find.utf8.count
      var cursor = 0
      var remaining = replacement[...]
      var edits: [Edit] = []
      var touched: [OOXMLSourceXML.Element] = []
      for target in targets {
        let run = target.run
        let bytes = run.text.utf8
        let lower = max(0, start - cursor)
        let upper = min(bytes.count, end - cursor)
        defer { cursor += bytes.count }
        guard lower < upper else { continue }
        touched.append(target.element)
        let old = String(decoding: bytes.dropFirst(lower).prefix(upper - lower), as: UTF8.self)
        let take = cursor + upper == end ? remaining.count : min(old.count, remaining.count)
        let value =
          String(decoding: bytes.prefix(lower), as: UTF8.self) + remaining.prefix(take)
          + String(decoding: bytes.dropFirst(upper), as: UTF8.self)
        remaining = remaining.dropFirst(take)
        edits.append(.init(run: run, replacement: String(value)))
      }
      guard let first = touched.first, let last = touched.last else { throw EditError.staleRun }
      let xml = try PartXML(Data(source.bytes))
      // Never join across fields, hard breaks, linked or unsupported runs.
      let span = first.opening.lowerBound..<last.range.upperBound
      let inside = xml.elements.filter { span.contains($0.opening.lowerBound) }
      guard inside.filter({ $0.name == "t" }).count == edits.count,
        !inside.contains(where: { ["fld", "br", "tab"].contains($0.name) })
      else { throw EditError.unsupportedReplacement }
      return try applyEdits(edits, to: data)
    }
    var parts = try AuthoringParts(data)
    let root = "ppt/presentation.xml"
    let presentation = try parts.xml(root)
    let list = try presentation.one("p:sldIdLst")
    let ids = presentation.all("p:sldId", in: list)
    guard ids.compactMap({ $0.attributes["id"].flatMap(UInt32.init) }) == deck.slides.map(\.id),
      ids.count == deck.slides.count,
      !ids.isEmpty,
      deck.slides.allSatisfy({
        $0.path.hasPrefix("ppt/slides/") && $0.path.split(separator: "/").count == 3
      })
    else { throw EditError.unsupportedPresentation }
    switch edit {
    case .replace: throw EditError.staleRun
    case .design(let index, let id, let expected, let style):
      if style.frame != nil {
        let size = try presentation.one("p:sldSz")
        guard size.attributes["cx"] == "12192000", size.attributes["cy"] == "6858000" else {
          throw Authoring.Failure.unsupported("Shape positioning requires a widescreen presentation")
        }
      }
      try parts.design(at(index).path, id: id, expected: expected, style: style)
    case .background(let index, let color):
      try parts.setBackground(at(index).path, color: color)
    case .seriesValue(let index, let number, let point, let old, let value):
      try parts.chartPoint(at(index).path, seriesNumber: number, point: point, expected: old, value: value)
    case .chartValue(let index, let point, let old, let value):
      try parts.chartPoint(at(index).path, point: point, expected: old, value: value)
    case .masterFooter(let expected, let text):
      try OfficeMaster.validateFooter(text)
      let path = "ppt/slideMasters/slideMaster1.xml"
      let master = try parts.xml(path)
      let marker = master.all("p:cNvPr").filter { $0.attributes["name"] == "PicoDocs footer" }
      guard marker.count == 1, let tag = marker.first,
        let shape = master.all("p:sp").first(where: { $0.body.contains(tag.opening.lowerBound) })
      else { throw Authoring.Failure.unsupported("Expected a PicoDocs master footer") }
      let value = try master.one("a:t",in:shape)
      guard !value.selfClosing, value.text.utf8.elementsEqual(expected.utf8) else { throw EditError.staleRun }
      try parts.patch(path,[.init(range:value.body,replacement:OOXMLPackageWriter.escape(text))])
    case .move(let index, let destination):
      _ = try at(index)
      _ = try at(destination)
      if index == destination { return data }
      var ordered = ids.map { presentation.string($0.range) }
      ordered.insert(ordered.remove(at: index - 1), at: destination - 1)
      try parts.patch(root, zip(ids, ordered).map { .init(range: $0.range, replacement: $1) })
    case .duplicate(let index):
      let old = try at(index)
      let path = try parts.newSlide(presentation, after: ids[index - 1])
      parts.files[path] = parts.files[old.path]
      let rel = Self.rels(old.path)
      let links = try parts.xml(rel)
      guard
        !links.all("Relationship").contains(where: {
          $0.attributes["Type"]?.lowercased().contains("comment") == true
        })
      else { throw EditError.unsupportedPresentation }
      let newRel = Self.rels(path)
      parts.files[newRel] = parts.files[rel]
      if let note = try parts.notes(old.path) {
        let newNote = "ppt/notesSlides/n\(UUID().uuidString).xml"
        parts.files[newNote] = parts.files[note.path]
        try parts.declare(newNote, "notesSlide")
        try parts.patch(newRel, [links.attribute("Target", "/" + newNote, on: note.link)])
        let backlinks = try parts.xml(Self.rels(note.path))
        let back = backlinks.all("Relationship").filter {
          $0.attributes["Type"]?.hasSuffix("/slide") == true
            && $0.attributes["Target"].map {
              PowerPointConverter.resolvePartPath($0, relativeTo: "ppt/notesSlides")
            } == old.path
        }
        guard back.count == 1 else { throw EditError.unsupportedPresentation }
        parts.files[Self.rels(newNote)] = parts.files[Self.rels(note.path)]
        try parts.patch(
          Self.rels(newNote), [backlinks.attribute("Target", "/" + path, on: back[0])])
      }
    case .remove(let index):
      let old = try at(index)
      guard ids.count > 1, presentation.all("p:custShowLst").isEmpty,
        presentation.all("p14:sectionLst").isEmpty
      else { throw EditError.unsupportedPresentation }
      try parts.removeSlide(old.path, id: ids[index - 1])
    case .append(let slide):
      let size = try presentation.one("p:sldSz")
      guard size.attributes["cx"] == "12192000", size.attributes["cy"] == "6858000" else {
        throw Authoring.Failure.unsupported("Append requires a standard widescreen presentation")
      }
      guard slide.plot == nil else {
        throw Authoring.Failure.unsupported("Append a chart during creation")
      }
      let page = try Authoring.canvases(.init([slide]), assets)[0]
      let path = try parts.newSlide(presentation, after: ids[ids.count - 1])
      parts.files[path] = Data(page.xml().utf8)
      let links = try parts.xml(Self.rels(deck.slides[0].path))
      let layout = links.all("Relationship").filter {
        $0.attributes["Type"]?.hasSuffix("/slideLayout") == true
      }
      guard layout.count == 1, layout[0].attributes["TargetMode"] != "External",
        let target = layout[0].attributes["Target"]
      else { throw EditError.unsupportedPresentation }
      // An appended canvas already carries its artwork. Do not inherit the
      // first slide's title rule or column panels from a generated master.
      let blank = "ppt/slideLayouts/slideLayout1.xml"
      var destination = target
      if parts.files[blank] != nil, parts.files["ppt/slideMasters/slideMaster1.xml"] != nil,
        try parts.xml(blank).all("p:sldLayout").first?.attributes["type"] == "blank",
        try parts.xml("ppt/slideMasters/slideMaster1.xml").all("p:sldLayoutId").map({ $0.attributes["r:id"] ?? "" }) == ["rId1","layout2","layout3","layout4","layout5"] {
        destination = "../slideLayouts/slideLayout1.xml"
      }
      parts.files[Self.rels(path)] = Data(
        AuthoringParts.relationships(AuthoringParts.link("layout", "slideLayout", destination)).utf8)
      for (index, item) in page.items.enumerated() {
        if case .picture(let media, _) = item { try parts.attach(media, path, Authoring.Canvas.pictureLink(index)) }
      }
      if let notes = slide.notes { try parts.setNotes(notes, path) }
    case .picture(let index, let image):
      let path = try at(index).path
      let xml = try parts.xml(path)
      guard let asset = assets[image.asset], let frame = image.frame else {
        throw Authoring.Failure.invalid("Include an asset and a picture frame")
      }
      let media = try Authoring.Media(asset, index: 1)
      let link = "img" + UUID().uuidString
      let id = xml.all("p:cNvPr").compactMap { $0.attributes["id"].flatMap(UInt32.init) }.max() ?? 1
      guard id < UInt32.max else { throw EditError.unsupportedPresentation }
      try parts.attach(media, path, link)
      let tree = try xml.one("p:spTree")
      guard !tree.selfClosing else { throw EditError.unsupportedPresentation }
      // Only a direct extension list terminates the shape tree. A shape or
      // nested group may have its own extensions earlier in the stream.
      var end = tree.body.upperBound
      try OOXMLSourceXML.scan(Data(xml.bytes), unsupported: EditError.unsupportedPresentation) {
        element, ancestors, closing in
        if closing, element.name == "extLst", element.namespace == tree.namespace,
           ancestors.last?.opening == tree.opening {
          end = min(end, element.opening.lowerBound)
        }
      }
      let picture = try Authoring.pictureXML(
        media, Authoring.Placement(image, media, defaultFrame: frame), id: Int(id) + 1, link: link)
      try parts.patch(path, [.init(range: end..<end, replacement: picture)])
    case .replacePicture(let index, let number, let key):
      let path = try at(index).path
      let xml = try parts.xml(path)
      let pics = xml.all("p:pic")
      guard let asset = assets[key], number > 0, number <= pics.count else {
        throw Authoring.Failure.invalid("Check picture number and asset")
      }
      let blip = try xml.one("a:blip", in: pics[number - 1])
      let link = "img" + UUID().uuidString
      try parts.attach(Authoring.Media(asset, index: 1), path, link)
      var edits = [try xml.attribute("r:embed", link, on: blip)]
      if let alt = asset.alt {
        let metadata = try xml.one("p:cNvPr", in: pics[number - 1])
        let description = OOXMLPackageWriter.escapeAttribute(alt)
          .replacingOccurrences(of: "\r", with: "&#13;")
          .replacingOccurrences(of: "\n", with: "&#10;")
          .replacingOccurrences(of: "\t", with: "&#9;")
        if let range = OOXMLSourceXML.attribute("descr", on: metadata, in: xml.bytes) {
          edits.append(.init(range: range, replacement: description))
        } else {
          let offset = metadata.opening.upperBound - (metadata.selfClosing ? 2 : 1)
          edits.append(.init(range: offset..<offset, replacement: " descr=\"\(description)\""))
        }
      }
      try parts.patch(path, edits)
    case .notes(let index, let text): try parts.setNotes(text, at(index).path)
    case .cell(let index, let table, let row, let column, let expected, let value):
      let path = try at(index).path
      let xml = try parts.xml(path)
      var parent: PartXML.Element?
      for (tag, n) in [("a:tbl", table), ("a:tr", row), ("a:tc", column)] {
        let all = xml.all(tag, in: parent)
        guard n > 0, n <= all.count else {
          throw Authoring.Failure.invalid("Check table, row and column")
        }
        parent = all[n - 1]
      }
      try Authoring.checkText(value)
      let text = try xml.one("a:t", in: parent)
      guard !text.selfClosing, text.text.utf8.elementsEqual(expected.utf8),
        xml.all("a:fld", in: parent).isEmpty
      else { throw EditError.staleRun }
      try parts.patch(
        path, [.init(range: text.body, replacement: OOXMLPackageWriter.escape(value))])
    }
    let output = try parts.data()
    _ = try Deck(output)
    return output
  }
  static func rels(_ path: String) -> String {
    let file = path as NSString
    return file.deletingLastPathComponent + "/_rels/" + file.lastPathComponent + ".rels"
  }
}
