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
    case cell(slide: Int, table: Int, row: Int, column: Int, expected: String, value: String)
    case picture(slide: Int, image: Picture)
    case replacePicture(slide: Int, number: Int, asset: String)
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
    case .cell(let n, let ordinal, let row, let column, let expected, let value):
      try checkText(value)
      let i = try index(n)
      guard var contents = slides[i]["contents"] as? [KeynoteX.Object] else {
        throw Failure.unsupported("Missing Keynote slide contents")
      }
      let tables = contents.indices.filter {
        (contents[$0]["object"] as? KeynoteX.Object)?["table"] != nil
      }
      guard ordinal > 0, ordinal <= tables.count, row > 0, column > 0 else {
        throw Failure.invalid("Choose a one-based table, row and column")
      }
      let item = tables[ordinal - 1]
      guard var object = contents[item]["object"] as? KeynoteX.Object,
        var table = object["table"] as? KeynoteX.Object,
        table["merges"] == nil, var rows = table["content"] as? [KeynoteX.Object],
        rows.count == table["number_of_rows"] as? Int, row <= rows.count,
        rows.allSatisfy({ $0["row_index"] == nil }),
        var cells = rows[row - 1]["cells"] as? [KeynoteX.Object],
        cells.count == table["number_of_columns"] as? Int, column <= cells.count,
        cells.allSatisfy({ $0["column_index"] == nil })
      else {
        throw Failure.unsupported("Choose an existing cell in a dense unmerged Keynote table")
      }
      let cell = cells[column - 1]
      guard cell["formula"] == nil, cell["unformatted_value"] == nil,
        let current = cell["value"] as? String, current.utf8.elementsEqual(expected.utf8)
      else {
        throw Failure.stale("Check the original literal Keynote cell text")
      }
      cells[column - 1]["value"] = value
      rows[row - 1]["cells"] = cells
      table["content"] = rows
      object["table"] = table
      contents[item]["object"] = object
      slides[i]["contents"] = contents
    case .picture(let n, _), .replacePicture(let n, _, _):
      let i = try index(n)
      guard let size = root["slide_size"] as? KeynoteX.Object, size["width"] as? Double == 960,
        size["height"] as? Double == 540
      else {
        throw Failure.unsupported("Image edits require a 960 × 540 Keynote X deck")
      }
      var writer = KeynoteX(prefix: UUID().uuidString)
      try writer.editPicture(edit, in: &slides[i], media: media(assets))
      for (name, bytes) in writer.resources { parts.files["Data/" + name] = bytes }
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
    // Canvas objects introduced charts in 1.2. Older versions drop the chart
    // discriminator during decoding, leaving an empty union.
    switch type {
    case "canvas-object" where fields["chart"] != nil: value["version"] = "1.2"
    case "canvas-object", "color.rgba": value["version"] = "1.1"
    default: value["version"] = "1.0"
    }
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
        add("image", pictureFields(media, p))
      case .table(let f, let rows, let size):
        let w = f.width / Double(rows[0].count)
        let h = f.height / Double(rows.count)
        let content: [Object] = rows.enumerated().map { r, row in
          let cells: [Object] = row.enumerated().map { c, value in
            let fill = r == 0 ? t.ink : r % 2 == 1 ? t.tint : t.paper
            let style = Self.model(
              "table.cell-properties",
              [
                "fill": Self.fill(fill), "text_wrap": true, "vertical_alignment": "center",
              ])
            let text = Self.model(
              "character-properties",
              [
                "font_name": t.body, "font_size": size, "bold": r == 0 || c == 0,
                "character_fill": Self.fill(r == 0 ? t.paper : t.ink),
              ])
            return Self.model(
              "table.cell",
              [
                "value": value, "cell_properties": style,
                "text_properties": Self.model(
                  "paragraph-properties", ["character_properties": text]),
              ])
          }
          return Self.model("table.row", ["row_height": h, "cells": cells])
        }
        add(
          "table",
          [
            "geometry": Self.geometry(f), "number_of_columns": rows[0].count,
            "number_of_rows": rows.count, "number_of_header_rows": 1, "number_of_header_columns": 0,
            "default_row_height": h, "default_column_width": w, "content": content,
          ])
      case .chart(let frame, let plot):
          guard plot.chart.additionalValues?.isEmpty != false else {
            throw Authoring.Failure.unsupported("Export multi-series plots as PPTX")
          }
        // Keynote positions the plot area itself. Its axis labels and
        // title extend past that frame on import.
        let plotArea = Authoring.Frame(
          frame.x + 64, frame.y + 44, frame.width - 80, frame.height - 84)
        try plotArea.validate()
        let rows = plot.sheet.rows.dropFirst()
        let labels = rows.compactMap { $0[plot.chart.labels - 1].label }
        let values = rows.compactMap { $0[plot.chart.values - 1].numeric }
        let points: [Object] = values.map { value in
          Self.model(
            "chart-data.chart-data-row",
            [
              "values": [
                Self.model("chart-data.chart-data-value", ["number": value])
              ]
            ])
        }
        let data = Self.model(
          "chart-data",
          [
            "chart_data_source": "chart_data_grid",
            "plot_direction": "columns_as_series", "column_labels": [plot.chart.title],
            "row_labels": labels, "rows": points,
          ])
        let title = Self.model(
          "label", ["is_visible": true, "text": Self.model("text", ["string": plot.chart.title])])
        let series = Self.model("chart-series", ["series_index": 0, "fill": Self.fill(t.ink)])
        add(
          "chart",
          [
            "column": Self.model(
              "column-chart",
              [
                "geometry": Self.geometry(plotArea),
                "data": data, "title": title, "show_legend": false, "series": [series],
              ])
          ])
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
      guard matches == 0, text.range(of: find, options: [.literal, .backwards]) == range else {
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

extension KeynoteX {
  fileprivate mutating func pictureFields(_ media: Authoring.Media, _ p: Authoring.Placement)
    -> Object
  {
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
    return fields
  }

  // Refit the new resource inside the existing visible rectangle. Avoid
  // overwriting transforms and shape masks we do not know how to reproduce.
  fileprivate static func viewport(_ image: Object) throws -> Authoring.Frame {
    let unsupported = Authoring.Failure.unsupported("Choose a simple, rectangular Keynote image")
    func frame(_ raw: Any?) throws -> Authoring.Frame {
      guard let geometry = raw as? Object,
        Set(geometry.keys).isSubset(of: ["type_identifier", "version", "position", "size"]),
        let position = geometry["position"] as? Object, let size = geometry["size"] as? Object,
        let x = position["x"] as? Double, let y = position["y"] as? Double,
        let width = size["width"] as? Double, let height = size["height"] as? Double
      else { throw unsupported }
      return .init(x, y, width, height)
    }
    let original = try frame(image["geometry"])
    guard let raw = image["mask"] else { return original }
    guard let mask = raw as? Object,
      Set(mask.keys).isSubset(of: ["type_identifier", "version", "geometry"])
    else { throw unsupported }
    return try frame(mask["geometry"])
  }

  fileprivate mutating func editPicture(
    _ edit: Authoring.KeynoteEdit, in slide: inout Object, media: [String: Authoring.Media]
  ) throws {
    typealias Failure = Authoring.Failure
    guard var contents = slide["contents"] as? [Object] else {
      throw Failure.unsupported("Missing Keynote slide contents")
    }
    let picture: Authoring.Picture
    var target: Int?
    switch edit {
    case .picture(_, let input):
      picture = input
    case .replacePicture(_, let number, let asset):
      let images = contents.indices.filter { (contents[$0]["object"] as? Object)?["image"] != nil }
      guard number > 0, number <= images.count else {
        throw Failure.invalid("Choose an existing top-level image starting at 1")
      }
      let i = images[number - 1]
      guard let object = contents[i]["object"] as? Object, let image = object["image"] as? Object
      else { throw Failure.invalid("Malformed Keynote image") }
      picture = .init(
        asset, fit: image["mask"] == nil ? .contain : .cover, frame: try Self.viewport(image))
      target = i
    default: throw Failure.invalid("Expected a Keynote image edit")
    }
    guard let frame = picture.frame, let asset = media[picture.asset] else {
      throw Failure.invalid("Supply an image frame and a local PNG or JPEG asset")
    }
    let fields = pictureFields(asset, try Authoring.Placement(picture, asset, defaultFrame: frame))
    if let target, var object = contents[target]["object"] as? Object,
      var image = object["image"] as? Object
    {
      image["mask"] = nil
      image.merge(fields) { _, new in new }
      object["image"] = image
      contents[target]["object"] = object
    } else {
      let item = Self.model("canvas-object", ["image": Self.model("image", fields)])
      contents.append(Self.model("slide-object", ["object": item]))
    }
    slide["contents"] = contents
  }
}
