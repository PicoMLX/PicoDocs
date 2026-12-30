import Foundation

extension AuthoringParts {
  static let types = "[Content_Types].xml"
  static let deckLinks = "ppt/_rels/presentation.xml.rels"
  static func link(_ id: String, _ type: String, _ target: String) -> String {
    #"<Relationship Id="\#(id)" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/\#(type)" Target="\#(OOXMLPackageWriter.escapeAttribute(target))"/>"#
  }
  static func relationships(_ body: String) -> String {
    #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\#(body)</Relationships>"#
  }
  mutating func declare(_ path: String, _ type: String) throws {
    let mime =
      type.contains("/")
      ? type : "application/vnd.openxmlformats-officedocument.presentationml." + type + "+xml"
    try append(Self.types, #"<Override PartName="/\#(path)" ContentType="\#(mime)"/>"#, to: "Types")
  }
  mutating func attach(_ media: Authoring.Media, _ slide: String, _ id: String) throws {
    let path = "ppt/media/" + UUID().uuidString + media.name
    files[path] = media.asset.data
    try declare(path, media.name.hasSuffix(".png") ? "image/png" : "image/jpeg")
    try append(
      PowerPointTextEditor.rels(slide), Self.link(id, "image", "/" + path), to: "Relationships")
  }
  mutating func newSlide(_ presentation: PartXML, after element: PartXML.Element) throws -> String {
    let id =
      presentation.all("p:sldId").compactMap { $0.attributes["id"].flatMap(UInt32.init) }.max()
      ?? 255
    guard id < 2_147_483_647 else { throw Failure.limit("No available slide ID") }
    let link = "s" + UUID().uuidString
    let path = "ppt/slides/" + link + ".xml"
    let end = element.range.upperBound
    try patch(
      "ppt/presentation.xml",
      [.init(range: end..<end, replacement: #"<p:sldId id="\#(id+1)" r:id="\#(link)"/>"#)])
    try append(Self.deckLinks, Self.link(link, "slide", "/" + path), to: "Relationships")
    try declare(path, "slide")
    return path
  }
  func notes(_ slide: String) throws -> (link: PartXML.Element, path: String)? {
    let relationships = try xml(PowerPointTextEditor.rels(slide))
    let notes = relationships.all("Relationship").filter {
      $0.attributes["Type"]?.hasSuffix("/notesSlide") == true
    }
    guard let link = notes.first else { return nil }
    guard notes.count == 1, link.attributes["TargetMode"] != "External",
      let target = link.attributes["Target"]
    else { throw Failure.unsupported("Ambiguous notes") }
    let path = PowerPointConverter.resolvePartPath(target, relativeTo: "ppt/slides")
    guard path.hasPrefix("ppt/notesSlides/"), path.split(separator: "/").count == 3,
      files[path] != nil
    else { throw Failure.unsupported("Unknown notes path") }
    return (link, path)
  }
  mutating func setNotes(_ value: String, _ slide: String) throws {
    try Authoring.checkText(value)
    let lines = value.components(separatedBy: "\n")
    var links = PPTXExporter.SlideRelationships(notes: true)
    let body = try PPTXExporter.notesXML(
      lines.map { .init(text: $0) }, fragmentSlides: [:], relationships: &links)
    if let note = try notes(slide) {
      let old = try xml(note.path)
      let placeholders = old.all("p:ph").filter { $0.attributes["type"] == "body" }
      guard placeholders.count == 1,
        let shape = old.all("p:sp").first(where: {
          $0.body.contains(placeholders[0].opening.lowerBound)
        })
      else { throw Failure.unsupported("Expected a notes body placeholder") }
      let target = try old.one("p:txBody", in: shape)
      let source = try PartXML(Data(body.utf8))
      try patch(
        note.path,
        [.init(range: target.range, replacement: source.string(try source.one("p:txBody").range))])
      return
    }
    let masters = try xml(Self.deckLinks).all("Relationship").filter {
      $0.attributes["Type"]?.hasSuffix("/notesMaster") == true
    }
    var master = "ppt/notesMasters/notesMaster1.xml"
    if let first = masters.first {
      guard masters.count == 1, let target = first.attributes["Target"],
        first.attributes["TargetMode"] != "External"
      else { throw Failure.unsupported("Ambiguous notes master") }
      master = PowerPointConverter.resolvePartPath(target, relativeTo: "ppt")
      guard files[master] != nil else { throw PicoDocsError.fileCorrupted }
    } else {
      let root = "ppt/presentation.xml"
      let doc = try xml(root)
      let start = try doc.one("p:sldMasterIdLst").range.upperBound
      let id = "m" + UUID().uuidString
      guard files[master] == nil, files[PowerPointTextEditor.rels(master)] == nil,
        files["ppt/theme/theme1.xml"] != nil, doc.all("p:notesMasterIdLst").isEmpty
      else { throw Failure.unsupported("Check notes master and theme") }
      try patch(
        root,
        [
          .init(
            range: start..<start,
            replacement:
              #"<p:notesMasterIdLst><p:notesMasterId r:id="\#(id)"/></p:notesMasterIdLst>"#)
        ])
      try append(Self.deckLinks, Self.link(id, "notesMaster", "/" + master), to: "Relationships")
      files[master] = Data(PPTXTemplates.notesMaster.utf8)
      files[PowerPointTextEditor.rels(master)] = Data(
        Self.relationships(Self.link("theme", "theme", "../theme/theme1.xml")).utf8)
      try declare(master, "notesMaster")
    }
    let path = "ppt/notesSlides/n" + UUID().uuidString + ".xml"
    files[path] = Data(body.utf8)
    try declare(path, "notesSlide")
    try append(
      PowerPointTextEditor.rels(slide),
      Self.link("n" + UUID().uuidString, "notesSlide", "/" + path), to: "Relationships")
    files[PowerPointTextEditor.rels(path)] = Data(
      Self.relationships(
        Self.link("slide", "slide", "/" + slide) + Self.link("master", "notesMaster", "/" + master)
      ).utf8)
  }
  mutating func removeSlide(_ path: String, id: PartXML.Element) throws {
    let note = try notes(path)
    let removed = Set([path, note?.path].compactMap { $0 })
    let rels = Set(removed.map(PowerPointTextEditor.rels))
    let doc = try xml(Self.deckLinks)
    let links = doc.all("Relationship").filter { $0.attributes["Id"] == id.attributes["r:id"] }
    guard links.count == 1 else { throw Failure.unsupported("Unknown slide link") }
    for name in files.keys where name.hasSuffix(".rels") && !rels.contains(name) {
      let base = ((name as NSString).deletingLastPathComponent as NSString)
        .deletingLastPathComponent
      for link in try xml(name).all("Relationship")
      where link.attributes["TargetMode"] != "External" {
        if name == Self.deckLinks && link.attributes["Id"] == id.attributes["r:id"] { continue }
        if let target = link.attributes["Target"],
          removed.contains(PowerPointConverter.resolvePartPath(target, relativeTo: base))
        {
          throw Failure.unsupported("Remove incoming slide or notes links first")
        }
      }
    }
    try patch(Self.deckLinks, [.init(range: links[0].range, replacement: "")])
    try patch("ppt/presentation.xml", [.init(range: id.range, replacement: "")])
    let types = try xml(Self.types)
    try patch(
      Self.types,
      types.all("Override").filter {
        removed.contains(String(($0.attributes["PartName"] ?? "").dropFirst()))
      }.map { .init(range: $0.range, replacement: "") })
    for name in removed.union(rels) { files[name] = nil }
  }
}
