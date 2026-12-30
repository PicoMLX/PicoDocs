import Foundation

extension Authoring {
  /// Direct, picture-only body paragraphs. The relationship ID changes on replacement.
  public struct WordPicture: Codable, Sendable {
    public let paragraph: Int
    public let id: String
    public let alt: String?
  }
  public static func wordPictures(in data: Data) throws -> [WordPicture] {
    let xml = try wordParts(data).xml(WordEditor.documentPath)
    return try WordBlocks(xml).pictureTargets
  }
}

private struct InlineImage {
  let info: Authoring.WordPicture
  let paragraph, metadata, blip, extent, transform: PartXML.Element
}

extension WordBlocks {
  var pictureTargets: [Authoring.WordPicture] { pictures.map(\.info) }
  fileprivate var pictures: [InlineImage] {
    var result: [InlineImage] = []
    for (offset, p) in body.children.filter({ $0.tag == "p" }).enumerated() {
      let content = p.children.filter { $0.tag != "pPr" }
      guard content.count == 1, let run = content.first, run.tag == "r",
        !p.contains(["sectPr", "pPrChange", "rPrChange", "del", "ins"]),
        run.children.filter({ $0.tag != "rPr" }).count == 1, let drawing = run.first("drawing"),
        drawing.children.count == 1, let inline = drawing.children.first,
        inline.element.qualifiedName == "wp:inline"
      else { continue }
      func one(_ node: WordNode, _ name: String) -> WordNode? {
        let found = node.children.filter { $0.element.qualifiedName == name }
        return found.count == 1 ? found.first : nil
      }
      guard let meta = one(inline, "wp:docPr"), let size = one(inline, "wp:extent"),
        let graphic = one(inline, "a:graphic"), let payload = one(graphic, "a:graphicData"),
        let picture = one(payload, "pic:pic"), let fill = one(picture, "pic:blipFill"),
        let blip = one(fill, "a:blip"), blip.children.isEmpty,
        blip.element.attributes["r:link"] == nil,
        let id = blip.element.attributes["r:embed"], !id.isEmpty,
        !fill.children.contains(where: {
          $0.element.qualifiedName == "a:srcRect" && !$0.element.attributes.isEmpty
        }),
        let props = one(picture, "pic:spPr"), let transform = one(props, "a:xfrm"),
        let ext = one(transform, "a:ext")
      else { continue }
      result.append(
        .init(
          info: .init(paragraph: offset + 1, id: id, alt: meta.element.attributes["descr"]),
          paragraph: p.element, metadata: meta.element, blip: blip.element, extent: size.element,
          transform: ext.element))
    }
    return result
  }
}

extension AuthoringParts {
  private mutating func attachWord(_ key: String, _ assets: Authoring.Assets) throws -> (
    Authoring.Media, String
  ) {
    guard let asset = assets[key] else { throw Failure.invalid("Supply a local Word image asset") }
    let media = try Authoring.Media(asset, index: 1)
    let id = "img" + UUID().uuidString
    let name = "media/" + id + (media.name.hasSuffix(".png") ? ".png" : ".jpeg")
    files["word/" + name] = asset.data
    try declare("word/" + name, name.hasSuffix(".png") ? "image/png" : "image/jpeg")
    let path = "word/_rels/document.xml.rels"
    let link = Self.link(id, "image", name)
    if files[path] == nil {
      files[path] = Data(Self.relationships(link).utf8)
    } else {
      try append(path, link, to: "Relationships")
    }
    return (media, id)
  }

  mutating func wordPicture(
    _ edit: Authoring.WordEdit, assets: Authoring.Assets, expectedMarker: String? = nil
  ) throws {
    let path = WordEditor.documentPath
    let xml = try xml(path)
    let index = try WordBlocks(xml)
    func alt(_ value: String) -> String {
      OOXMLPackageWriter.escapeAttribute(value).replacingOccurrences(of: "\n", with: "&#10;")
        .replacingOccurrences(of: "\r", with: "&#13;").replacingOccurrences(of: "\t", with: "&#9;")
    }
    func fit(_ ratio: Double, _ width: Double, _ height: Double) -> (Int, Int) {
      (max(1, Int(min(width, height * ratio))), max(1, Int(min(height, width / ratio))))
    }
    switch edit {
    case .picture(let number, let expected, let key, let width):
      let points = width ?? 360
      guard (1...468).contains(points),
        let anchor = index.items.first(where: { $0.target.location == .paragraph(number) })
      else { throw Failure.invalid("Use an editable paragraph and image width of 1–468 points") }
      guard anchor.target.text.utf8.elementsEqual(expected.utf8) else {
        throw Failure.stale("Refresh paragraph text")
      }
      let highest =
        xml.all("wp:docPr").compactMap { $0.attributes["id"].flatMap(UInt32.init) }.max() ?? 0
      guard highest < UInt32.max else { throw Failure.limit("No free drawing IDs") }
      let (media, id) = try attachWord(key, assets)
      let size = fit(media.ratio, points * 12700, 360 * 12700)
      let run = WordprocessingMLExporter.inlinePicture(
        cx: size.0, cy: size.1, docPrID: Int(highest) + 1, name: id,
        descr: " descr=\"\(alt(media.asset.alt ?? ""))\"", blip: "<a:blip r:embed=\"\(id)\"/>")
      let opening =
        #"<w:p xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">"#
      let point = anchor.paragraph.element.range.upperBound
      try patch(path, [.init(range: point..<point, replacement: opening + run + "</w:p>")])
    case .replacePicture(let number, let expected, _), .removePicture(let number, let expected):
      guard let image = index.pictures.first(where: { $0.info.paragraph == number }),
        image.info.id.utf8.elementsEqual(expected.utf8)
      else { throw Failure.stale("Refresh wordPictures") }
      guard case .replacePicture(_, _, let key) = edit else {
        guard index.bodyCount > 1 else { throw Failure.invalid("Keep at least one body block") }
        return try patch(path, [.init(range: image.paragraph.range, replacement: "")])
      }
      // A relationship can stay unchanged when an author reassigns a template field.
      if let expectedMarker {
        guard let current = image.info.alt, current.utf8.elementsEqual(expectedMarker.utf8) else {
          throw Failure.stale("Refresh the Word picture field")
        }
        if let alt = assets[key]?.alt, alt.contains("{{") || alt.contains("}}") {
          throw Failure.invalid("Use a picture description without template markers")
        }
      }
      guard let w = image.extent.attributes["cx"].flatMap(UInt32.init),
        let h = image.extent.attributes["cy"].flatMap(UInt32.init), w > 0, h > 0
      else { throw Failure.unsupported("Unknown picture dimensions") }
      let (media, id) = try attachWord(key, assets)
      var edits = [try xml.attribute("r:embed", id, on: image.blip)]
      let size = fit(media.ratio, Double(w), Double(h))
      for element in [image.extent, image.transform] {
        edits.append(try xml.attribute("cx", String(size.0), on: element))
        edits.append(try xml.attribute("cy", String(size.1), on: element))
      }
      // Preserve ordinary descriptions by default, but consume a filled field marker.
      if let label = media.asset.alt ?? expectedMarker.map({ _ in "" }) {
        if let range = OOXMLSourceXML.attribute("descr", on: image.metadata, in: xml.bytes) {
          edits.append(.init(range: range, replacement: alt(label)))
        } else {
          let point = image.metadata.opening.upperBound - (image.metadata.selfClosing ? 2 : 1)
          edits.append(.init(range: point..<point, replacement: " descr=\"\(alt(label))\""))
        }
      }
      try patch(path, edits)
    default: throw Failure.invalid("Choose a Word picture edit")
    }
  }
}
