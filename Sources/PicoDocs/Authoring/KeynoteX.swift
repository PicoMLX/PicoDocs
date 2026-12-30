import Foundation

extension Authoring {
  /// Experimental Keynote Interchange Format v1. This is not an IWA .key archive.
  public static func keyx(_ deck: Presentation, assets: Assets = [:]) throws -> Data {
    let pages = try canvases(deck, assets)
    var serializer = KeynoteX()
    var slides: [KeynoteX.Object] = []
    var budget = 16_000_000
    for page in pages {
      try Task.checkCancellation()
      let value = try serializer.slide(page)
      budget -= try JSONSerialization.data(withJSONObject: value).count
      guard budget >= 0 else { throw Failure.limit("Keynote X slide JSON exceeds 16 MB") }
      slides.append(value)
    }
    let root = KeynoteX.model(
      "presentation", ["slide_size": KeynoteX.size(960, 540), "slides": slides])
    var pkg = try OOXMLPackageWriter()
    try pkg.addData("manifest.json", Data(#"{"package_version":"1.0"}"#.utf8))
    try pkg.addData("presets.json", Data("[]".utf8))
    try pkg.addData("main.json", JSONSerialization.data(withJSONObject: root, options: .sortedKeys))
    for (file, data) in serializer.resources { try pkg.addData("Data/" + file, data) }
    return try pkg.data()
  }

  public enum KeynoteEdit: Codable, Sendable {
    case replace(slide: Int, find: String, with: String)
    case notes(slide: Int, text: String)
    case remove(slide: Int)
    case move(slide: Int, to: Int)
    case append(Slide)
  }
  public static func editKeyx(_ edit: KeynoteEdit, in data: Data, assets: Assets = [:]) throws
    -> Data
  {
    var parts = try AuthoringParts(data)
    func object(_ path: String) throws -> KeynoteX.Object {
      guard let data = parts.files[path], data.count <= 16_000_000,
        let json = try JSONSerialization.jsonObject(with: data) as? KeynoteX.Object
      else { throw Failure.invalid("Missing or invalid \(path)") }
      return json
    }
    guard try object("manifest.json")["package_version"] as? String == "1.0",
      parts.files["presets.json"] != nil
    else { throw Failure.unsupported("Expected a Keynote X 1.0 package") }
    var root = try object("main.json")
    guard root["type_identifier"] as? String == KeynoteX.prefix + "presentation",
      var slides = root["slides"] as? [KeynoteX.Object], (1...500).contains(slides.count)
    else { throw Failure.invalid("Check the Keynote X presentation") }
    func index(_ number: Int) throws -> Int {
      guard number > 0, number <= slides.count else {
        throw Failure.invalid("Use one-based slide numbers")
      }
      return number - 1
    }
    switch edit {
    case .replace(let n, let find, let value):
      let i = try index(n)
      try checkText(value)
      guard !find.isEmpty, find.utf8.count <= 32767, let contents = slides[i]["contents"] else {
        throw Failure.invalid("Supply the existing slide text")
      }
      var matches = 0
      let output = try KeynoteX.replace(contents, find, value, 0, &matches)
      guard matches == 1 else { throw Failure.stale("Quote a unique text or run on the slide") }
      slides[i]["contents"] = output
    case .notes(let n, let value):
      try checkText(value)
      slides[try index(n)]["note"] = KeynoteX.model("text", ["string": value])
    case .remove(let n):
      guard slides.count > 1, root["custom_shows"] == nil else {
        throw Failure.unsupported("Cannot remove this slide")
      }
      let i = try index(n)
      if let id = slides[i]["identifier"] as? String {
        guard try JSONSerialization.data(withJSONObject: root).range(of: Data(id.utf8)) != nil,
          try !slides.enumerated().contains(where: {
            try $0.offset != i
              && JSONSerialization.data(withJSONObject: $0.element).range(of: Data(id.utf8)) != nil
          })
        else { throw Failure.unsupported("Referenced slide") }
      }
      slides.remove(at: i)
    case .move(let n, let to):
      let from = try index(n)
      let dest = try index(to)
      slides.insert(slides.remove(at: from), at: dest)
    case .append(let new):
      guard let size = root["slide_size"] as? KeynoteX.Object, size["width"] as? Double == 960,
        size["height"] as? Double == 540, slides.count < 500
      else { throw Failure.unsupported("Append requires a 960 × 540 deck under 500 slides") }
      var writer = KeynoteX(prefix: UUID().uuidString)
      slides.append(try writer.slide(canvases(.init([new]), assets)[0]))
      for (name, bytes) in writer.resources { parts.files["Data/" + name] = bytes }
    }
    root["slides"] = slides
    let output = try JSONSerialization.data(withJSONObject: root, options: .sortedKeys)
    guard output.count <= 16_000_000 else { throw Failure.limit("Keynote X JSON exceeds 16 MB") }
    parts.files["main.json"] = output
    return try parts.data()
  }
}

private struct KeynoteX {
  typealias Object = [String: Any]
  static let prefix = "com.apple.apps.content-language."
  var prefix: String = ""
  var resources: [String: Data] = [:]
  static func model(_ type: String, _ fields: Object) -> Object {
    var value = fields
    value["type_identifier"] = prefix + type
    value["version"] = ["canvas-object", "color.rgba"].contains(type) ? "1.1" : "1.0"
    return value
  }
  static func size(_ w: Double, _ h: Double) -> Object { model("size", ["width": w, "height": h]) }
  static func geometry(_ box: Authoring.Frame) -> Object {
    model(
      "geometry",
      [
        "position": model("position", ["x": box.x, "y": box.y]),
        "size": size(box.width, box.height),
      ])
  }
  static func fill(_ hex: String) -> Object {
    let n = Int(hex, radix: 16) ?? 0
    let rgba = model(
      "color.rgba",
      [
        "red": Double(n >> 16) / 255, "green": Double((n >> 8) & 255) / 255,
        "blue": Double(n & 255) / 255,
      ])
    return model("fill", ["color": model("color", ["rgba": rgba])])
  }
  mutating func slide(_ canvas: Authoring.Canvas) throws -> Object {
    var contents: [Object] = []
    let t = canvas.theme
    func add(_ type: String, _ fields: Object) {
      let item = Self.model("canvas-object", [type: Self.model(type, fields)])
      contents.append(Self.model("slide-object", ["object": item]))
    }
    func box(
      _ rect: Authoring.Frame, _ bg: String?, _ text: String, _ font: String, _ size: Double,
      _ color: String, _ bold: Bool
    ) {
      let character = Self.model(
        "character-properties",
        ["font_size": size, "font_name": font, "bold": bold, "character_fill": Self.fill(color)])
      var fields: Object = [
        "geometry": Self.geometry(rect), "text": Self.model("text", ["string": text]),
        "paragraph_properties": Self.model(
          "paragraph-properties", ["character_properties": character]),
        "stroke": "empty",
        "layout_properties": Self.model("layout-properties", ["shrink_to_fit": true]),
      ]
      if let bg { fields["fill"] = Self.fill(bg) }
      add("textbox", fields)
    }
    for item in canvas.items {
      switch item {
      case .box(let f, let bg, let text, let font, let size, let color, let bold):
        box(f, bg, text, font, size, color, bold)
      case .picture(let media, let p):
        let name = prefix + media.name
        resources[name] = media.asset.data
        let ref = Self.model("resource.indirect-resource", ["filename": name])
        var fields: Object = ["resource": Self.model("resource", ["indirect": ref])]
        if let alt = media.asset.alt { fields["description"] = alt }
        var bounds = p.frame
        if p.cropX > 0 || p.cropY > 0 {
          fields["mask"] = Self.model("image.mask", ["geometry": Self.geometry(bounds)])
          bounds.width /= 1 - 2 * p.cropX
          bounds.height /= 1 - 2 * p.cropY
          bounds.x -= bounds.width * p.cropX
          bounds.y -= bounds.height * p.cropY
        }
        fields["geometry"] = Self.geometry(bounds)
        add("image", fields)
      case .table(let f, let rows, let size):
        let w = f.width / Double(rows[0].count)
        let h = f.height / Double(rows.count)
        for (r, row) in rows.enumerated() {
          for (c, value) in row.enumerated() {
            box(
              .init(f.x + w * Double(c), f.y + h * Double(r), w, h),
              r == 0 ? t.ink : r % 2 == 1 ? t.tint : t.paper, value, t.body, size,
              r == 0 ? t.paper : t.ink, r == 0 || c == 0)
          }
        }
      case .chart: throw Authoring.Failure.unsupported("Use PPTX for native charts")
      }
    }
    var fields: Object = [
      "contents": contents,
      "background": Self.model("slide-background", ["standard": Self.fill(canvas.background)]),
    ]
    if let notes = canvas.notes { fields["note"] = Self.model("text", ["string": notes]) }
    return Self.model("slide", fields)
  }
  static func replace(
    _ source: Any, _ find: String, _ value: String, _ depth: Int, _ matches: inout Int
  ) throws -> Any {
    guard depth < 64 else { throw Authoring.Failure.limit("Keynote X content nested too deeply") }
    if let array = source as? [Any] {
      return try array.map { try replace($0, find, value, depth + 1, &matches) }
    }
    guard var object = source as? Object else { return source }
    if let tag = object["type_identifier"] as? String,
      [prefix + "text", prefix + "text-run"].contains(tag), let text = object["string"] as? String,
      let range = text.range(of: find, options: .literal)
    {
      guard matches == 0, text[range.upperBound...].range(of: find, options: .literal) == nil else {
        throw Authoring.Failure.stale("Ambiguous match")
      }
      object["string"] = text.replacingCharacters(in: range, with: value)
      matches += 1
    } else {
      for key in object.keys {
        if let item = object[key] {
          object[key] = try replace(item, find, value, depth + 1, &matches)
        }
      }
    }
    return object
  }
}
