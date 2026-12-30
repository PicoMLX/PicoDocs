import Foundation

extension Authoring {
  /// Shared defaults for a family of files. The caller owns all image bytes.
  public struct BrandKit: Codable, Sendable {
    public static let formats: [Format] = [.docx, .xlsx, .pptx, .potx]
    public var name: String
    public var theme: Theme
    public var footer: String?
    public var slideLogo: String?

    public init(_ name: String, theme: Theme, footer: String? = nil, slideLogo: String? = nil) {
      self.name = name
      self.theme = theme
      self.footer = footer
      self.slideLogo = slideLogo
    }

    func applying(to request: Request) throws -> Request {
      try theme.validate()
      try checkText(name, limit: 64)
      try checkText(footer ?? "", limit: 128)
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, request.master == nil
      else {
        throw Failure.invalid("Name the brand and omit the separate PowerPoint master")
      }
      var content = request.content
      if case .markdown(let text) = content {
        switch request.format {
        case .docx: content = .document(try .init(markdown: text))
        case .xlsx: content = .workbook(try .init(markdown: text))
        case .pptx, .potx: content = .presentation(try .init(markdown: text))
        default: break
        }
      }
      switch (request.format, content) {
      case (.docx, .document(var doc)):
        doc.theme = theme
        doc.header = doc.header ?? name
        doc.footer = doc.footer ?? footer
        doc.pageNumbers = doc.pageNumbers ?? true
        return .init(.docx, .document(doc))
      case (.xlsx, .workbook(var book)):
        book.theme = theme
        return .init(.xlsx, .workbook(book))
      case (.pptx, .presentation(var deck)), (.potx, .presentation(var deck)):
        deck.theme = theme
        return .init(
          request.format, .presentation(deck), master: .init(name, footer: footer, logo: slideLogo))
      default: throw Failure.unsupported("Use a brand with Office content or Markdown")
      }
    }
  }
}

extension Authoring.OfficeTemplate {
  public static let discoverableFormats: [Authoring.Format] = [.docx, .pptx, .xlsx]

  /// Compile whole-field {{name}} markers in editable text or a Word picture's alt text.
  /// A caller can augment this map with explicit numeric and formula targets.
  public static func discover(in data: Data, format: Authoring.Format) throws -> Self {
    try Task.checkCancellation()
    guard data.count <= 16 << 20 else {
      throw Authoring.Failure.limit("Use a template up to 16 MiB")
    }
    return try Authoring.withOfficeTargets(data, format: format) { count, target in
      var fields: [Field] = []
      var types: [String: Bool] = [:]
      for i in 0..<count {
        try Task.checkCancellation()
        let location = target(i)
        let value: String
        var picture = false
        switch location {
        case .paragraph(_, let s), .tableCell(_, _, _, let s), .worksheetText(_, _, let s):
          value = s
        case .slideText(let run): value = run.text
        case .picture(_, _, let alt):
          value = alt ?? ""
          picture = true
        default: continue
        }
        guard value.contains("{{") || value.contains("}}") else { continue }
        guard value.utf8.count <= 84, value.hasPrefix("{{"), value.hasSuffix("}}") else {
          throw Authoring.Failure.invalid("Put each {{name}} alone in one editable field")
        }
        let name = String(value.dropFirst(2).dropLast(2))
        guard !name.isEmpty,
          name.unicodeScalars.allSatisfy({
            CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)
          }), types[name] == nil || types[name] == picture
        else {
          throw Authoring.Failure.invalid(
            "Use distinct text and image names with letters, digits, dot, dash or underscore")
        }
        types[name] = picture
        guard fields.count < 32 else {
          throw Authoring.Failure.limit("Use up to 32 template locations")
        }
        fields.append(.init(name, location))
      }
      guard !fields.isEmpty else {
        throw Authoring.Failure.invalid("No editable {{name}} markers found")
      }
      return Self(format, fields: fields)
    }
  }

  public func render(from original: Data, json: Data, assets: Authoring.Assets = [:]) throws -> Data
  {
    try render(
      from: original,
      values: Authoring.decodeRequest([String: Authoring.OfficeValue].self, json: json),
      assets: assets)
  }
}
