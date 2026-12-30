import Foundation

extension Authoring {
  /// Experimental widescreen .key generation for text decks. This never
  /// delegates to the JSON-based Keynote X writer.
  public static func keynote(_ presentation: Presentation) throws -> Data {
    guard presentation.theme == nil, presentation.slides.count <= 100 else {
      throw Failure.unsupported("Use up to 100 slides with the built-in Keynote theme")
    }
    let slides = presentation.slides.isEmpty ? [Slide("")] : presentation.slides
    var writer = try NativeWriter("Slides")
    var budget = 2_000_000
    for index in slides.indices.reversed() {
      let slide = slides[index]
      try Task.checkCancellation()
      guard [.title, .text, .section, .closing, .blank].contains(slide.layout ?? .text),
        slide.entries == nil, slide.image == nil, slide.second == nil, slide.rows == nil, slide.plot == nil,
        slide.shapes?.isEmpty != false, slide.background == nil
      else {
        throw Failure.unsupported(
          "Use PPTX or Keynote X for rich slides. Native Keynote supports title, body and notes")
      }
      let body = slide.body ?? ""
      let notes = slide.notes ?? ""
      try checkText(slide.title, limit: 400)
      try checkText(body, limit: 4096)
      try checkText(notes, limit: 32768)
      guard !slide.title.contains("\n"),
        ![slide.title, body, notes].contains(where: { $0.contains("\u{fffc}") || $0.contains("\r") }
        )
      else {
        throw Failure.invalid("Use a one-line title, LF breaks and no attachment markers")
      }
      budget -= slide.title.utf8.count + body.utf8.count + notes.utf8.count
      guard budget >= 0 else { throw Failure.limit("Keynote text exceeds 2 MB") }
      try writer.makeSlide(index, title: slide.title, body: body, notes: notes)
    }
    try writer.slideTree(slides)
    try writer.slideInventory(slides.count)
    return try writer.parts.data()
  }
}

extension NativeWriter {
  // In the 14.5 starter all slide-local object IDs are three-byte
  // varints. Offset subsequent copies by 1,000, leaving master and style
  // references unchanged. Remapping ONLY runs on immutable seed bytes,
  // before inserting any untrusted text.
  fileprivate static let node = 32476, slide = 32477
  fileprivate static let localIDs = [
    32477, 32491, 32484, 32487, 32485, 32498, 32501, 32505, 32500, 32511, 32512, 32778, 32478,
    32517, 32518,
  ]
  fileprivate static func shifted(_ bytes: Bytes, by delta: Int, ids: [Int]) throws -> Bytes {
    guard delta > 0 else { return bytes }
    var result = bytes
    var i = 0
    while i + 2 < bytes.count {
      if bytes[i] >= 128, bytes[i + 1] >= 128, bytes[i + 2] < 128 {
        let n = Int(bytes[i] & 127) + Int(bytes[i + 1] & 127) * 128 + Int(bytes[i + 2]) * 16384
        if ids.contains(n) {
          let replacement = Wire.varint(n + delta)
          guard replacement.count == 3 else { throw invalid }
          result.replaceSubrange(i..<i + 3, with: replacement)
          i += 3
          continue
        }
      }
      i += 1
    }
    return result
  }

  fileprivate mutating func makeSlide(_ index: Int, title: String, body: String, notes: String)
    throws
  {
    let delta = index * 1000
    let bytes = try Self.shifted(stream("Index/Slide-32477.iwa"), by: delta, ids: Self.localIDs)
    var patches: [Wire.Splice] = []
    let values = [32485 + delta: title, 32500 + delta: body, 32518 + delta: notes]
    let objects = try Wire.objects(in: bytes)
    guard Set(objects.map { Int($0.identifier) }) == Set(Self.localIDs.map { $0 + delta }) else {
      throw Self.invalid
    }
    for object in objects where object.type == 2001 {
      guard let value = values[Int(object.identifier)] else { continue }
      let original = Array(bytes[object.payload])
      guard var runs = try Self.values(5, in: original).first else { throw Self.invalid }
      for (position, unit) in value.utf16.enumerated() where unit == 10 {
        runs += Self.field(1, Self.scalar(1, position + 1))
      }
      let payload = try Self.setting(
        original, [3: Self.field(3, Array(value.utf8)), 5: Self.field(5, runs)])
      patches += try Wire.replacing(object, with: payload)
    }
    let data = try Wire.applying(patches, to: bytes, in: bytes.indices, maximumBytes: 500000)
    parts.files["Index/Slide-\(Self.slide+delta).iwa"] = try IWAEditingPackage.framed(data)
  }

  fileprivate mutating func slideTree(_ slides: [Authoring.Slide]) throws {
    let bytes = try stream(Self.document)
    let records = try Wire.objects(in: bytes)
    guard let show = records.first(where: { $0.type == 2 }), let env = show.envelope,
      let node = records.first(where: { $0.identifier == Self.node }), let nodeEnv = node.envelope
    else { throw Self.invalid }
    let nodes = slides.indices.map { Self.node + 1000 * $0 }
    let tree = nodes.flatMap { Self.ref(2, $0) }
    let root = try Self.setting(Array(bytes[show.payload]), [3: Self.field(3, tree)])
    let refs = show.references.map(Int.init) + nodes.dropFirst()
    let showRecord = try Self.record(show, in: bytes, payload: root, references: Array(refs))
    var copies: Bytes = []
    for (i, slide) in slides.enumerated() {
      let payload = try Self.setting(
        Array(bytes[node.payload]), [8: Self.scalar(8, slide.notes?.isEmpty == false ? 1 : 0)])
      let record = try Self.record(node, in: bytes, payload: payload)
      copies += try Self.shifted(record, by: 1000 * i, ids: [Self.node, Self.slide])
    }
    let result = try Wire.applying(
      [
        .init(range: env.headerPrefix.lowerBound..<show.payload.upperBound, bytes: showRecord),
        .init(range: nodeEnv.headerPrefix.lowerBound..<node.payload.upperBound, bytes: copies),
      ], to: bytes, in: bytes.indices, maximumBytes: IWAEditingPackage.maximumStreamBytes)
    parts.files[Self.document] = try IWAEditingPackage.framed(result)
  }

  fileprivate static func identity(_ id: Int) -> Bytes {
    let uuid = scalar(1, Int.random(in: 1...Int.max)) + scalar(2, Int.random(in: 1...Int.max))
    return field(11, scalar(1, id) + field(2, uuid))
  }

  fileprivate mutating func slideInventory(_ count: Int) throws {
    guard count > 1 else { return }
    try update(Self.metadata, type: 11006) { payload in
      var components: Bytes = []
      for component in try Self.values(3, in: payload) {

        let id = try Self.values(1, in: component).first
        if id == Wire.varint(1) {
          // Register additional slide components and node identities with
          // the document, preserving existing theme and view references.
          var document = component
          for i in 1..<count {
            document += Self.field(6, Self.scalar(1, Self.slide + i * 1000))
            document += Self.identity(Self.node + i * 1000)
          }
          components += Self.field(3, document)
          continue
        }
        components += Self.field(3, component)
        if id == Wire.varint(Self.slide) {
          for i in 1..<count {
            let delta = i * 1000
            let name = "Slide-\(Self.slide+delta)"
            let uuids = Self.localIDs.flatMap { Self.identity($0 + delta) }
            let clone = try Self.setting(
              component,
              [
                1: Self.scalar(1, Self.slide + delta),
                3: Self.field(3, Array(name.utf8)), 11: uuids,
              ])
            components += Self.field(3, clone)
          }
        }
      }
      return try Self.setting(
        payload, [1: Self.scalar(1, 32924 + (count - 1) * 1000), 3: components])
    }
  }
}
