import Foundation

extension Authoring {
  public enum Format: String, Codable, Sendable {
    case docx, xlsx, pptx, potx, pdf, keyx, pages, numbers, key
    case txt, md, html, json, xml, csv, tsv, rtf
  }
  public struct Capability: Codable, Sendable {
    public let format: Format
    public let create, edit, experimental: [String]
    /// The target kinds returned by inspectOffice, when available.
    public let inspect: [String]?
    init(
      _ format: Format, create: [String] = [], edit: [String] = [],
      experimental: [String] = [], inspect: [String]? = nil
    )
    {
      self.format = format
      self.create = create
      self.edit = edit
      self.experimental = experimental
      self.inspect = inspect
    }
  }
  public static var capabilities: [Capability] {
    var result: [Capability] = [
      .init(.docx, create: ["document", "markdown"], edit: ["office", "style", "richParagraph", "comment", "footnote", "revision", "contents", "header", "footer", "replace", "append", "paragraph", "insertAfter", "removeParagraph", "cell", "insertRow", "removeRow", "picture", "replacePicture", "removePicture"],
        inspect: ["paragraph", "tableCell", "picture"]),
      .init(.xlsx, create: ["workbook", "markdown"], edit: ["office", "literalCell", "literalGrid", "formulaGrid", "tableGrid", "chartGrid", "sharedStringsGrid", "structuredReferences", "sparseGrid", "multiSeriesGrid", "formulas"],
        inspect: ["number", "formula", "worksheetText"]),
      .init(.potx, create: ["presentation", "markdown"]),
      .init(
        .pptx, create: ["presentation", "markdown"],
        edit: [
          "office", "replace", "move", "duplicate", "remove", "append", "picture", "replacePicture", "cell",
          "notes", "masterFooter", "chartValue", "seriesValue", "design", "background",
        ], inspect: ["slideText"]),
      .init(
        .keyx, create: ["presentation", "markdown"],
        edit: ["replace", "move", "remove", "append", "notes", "cell", "picture", "replacePicture"],
        experimental: ["table", "chart"]),
      .init(
        .pages, create: ["document", "markdown"], edit: ["equalLengthASCII"],
        experimental: ["document", "markdown", "nativeTemplate", "replacePhrase", "simpleBody"]),
      .init(
        .key, create: ["presentation", "markdown"], edit: ["equalLengthASCII"],
        experimental: ["presentation", "markdown", "nativeTemplate", "singleRunUnicode"]),
      .init(
        .numbers, create: ["workbook", "markdown"], edit: ["number", "plainText"],
        experimental: ["workbook", "markdown", "nativeTemplate", "date", "boolean"]),
    ]
    #if canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
      var edits: [String] = []
      #if canImport(PDFKit)
        edits = ["move", "remove", "duplicate", "rotate", "insert", "note"]
      #endif
      result.append(.init(.pdf, create: ["document", "presentation", "markdown"], edit: edits))
    #endif
    result += textCapabilities
    return result
  }
  public enum Content: Codable, Sendable {
    case document(Document)
    case workbook(Workbook)
    case presentation(Presentation)
    case markdown(String)
    case source(String)
    case nativeTemplate(NativeTemplate)
  }
  public struct Request: Codable, Sendable {
    public var format: Format
    public var content: Content
    public var brand: BrandKit?
    public var master: PowerPointMaster?
    public init(_ format: Format, _ content: Content, master: PowerPointMaster? = nil, brand: BrandKit? = nil) {
      self.brand = brand
      self.master = master
      self.format = format
      self.content = content
    }
  }
  public static func create(_ request: Request, assets: Assets = [:]) throws -> Data {
    if let brand = request.brand {
      return try create(brand.applying(to: request), assets: assets)
    }
    if request.master != nil || request.format == .potx {
      let deck: Presentation
      switch request.content {
      case .presentation(let p): deck = p
      case .markdown(let text): deck = try .init(markdown:text)
      default: throw Failure.invalid("Use a presentation or Markdown for PowerPoint masters")
      }
      guard [.pptx,.potx].contains(request.format) else { throw Failure.invalid("Use a PowerPoint master with PPTX or POTX") }
      return try powerPoint(deck,assets:assets,master:request.master ?? .init(),template: request.format == .potx)
    }
    switch (request.format, request.content) {
    case (let format, .source(let value)):
      return try source(value, as: format)
    case (let format, .nativeTemplate(let template)):
      return try instantiate(template, format: format, assets: assets)
    case (.pages, .document(let doc)): return try pages(doc)
    case (.pages, .markdown(let value)): return try pages(.init(markdown: value))
    case (.docx, .document(let doc)): return try docx(doc, assets: assets)
    case (.numbers, .workbook(let book)): return try numbers(book)
    case (.numbers, .markdown(let value)): return try numbers(.init(markdown: value))
    case (.xlsx, .workbook(let book)): return try xlsx(book)
    case (.pptx, .presentation(let deck)): return try pptx(deck, assets: assets)
    case (.key, .presentation(let deck)): return try keynote(deck)
    case (.key, .markdown(let value)): return try keynote(.init(markdown: value, nativeBullets: true))
    case (.keyx, .markdown(let value)): return try keyx(.init(markdown: value), assets: assets)
    case (.keyx, .presentation(let deck)): return try keyx(deck, assets: assets)
    case (.pptx, .markdown(let value)): return try pptx(.init(markdown: value), assets: assets)
    case (.xlsx, .markdown(let value)): return try xlsx(.init(markdown: value))
    case (.docx, .markdown(let value)): return try docx(.init(markdown: value), assets: assets)
    #if canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
      case (.pdf, .presentation(let deck)): return try pdf(presentation: deck, assets: assets)
      case (.pdf, .document(let doc)): return try pdf(document: doc, assets: assets)
      case (.pdf, .markdown(let value)):
        return try pdf(document: .init(markdown: value), assets: assets)
    #endif
    case (let format, .markdown(let input)): return try renderText(input, as: format)
    default:
      throw Failure.unsupported(
        "Check Authoring.capabilities for valid \(request.format.rawValue) inputs")
    }
  }
  public static func create(json: Data, assets: Assets = [:]) throws -> Data {
    try create(decodeRequest(Request.self, json: json), assets: assets)
  }

  static func decodeRequest<T: Decodable>(_ type: T.Type, json: Data) throws -> T {
    try Task.checkCancellation()
    guard json.count <= 8_000_000 else { throw Failure.limit("JSON exceeds 8 MB") }
    do { return try JSONDecoder().decode(type, from: json) } catch let error
      as DecodingError
    {
      let context: DecodingError.Context
      switch error {
      case .keyNotFound(_, let info), .typeMismatch(_, let info), .valueNotFound(_, let info),
        .dataCorrupted(let info):
        context = info
      @unknown default: throw Failure.invalid("Invalid authoring JSON")
      }
      let path = context.codingPath.map(\.stringValue).joined(separator: ".")
      throw Failure.invalid("\(path.prefix(200)) \(context.debugDescription.prefix(300))")
    }
  }

  public enum Edit: Codable, Sendable {
    case office(target: OfficeTarget, value: OfficeValue)
    case text(format: Format, change: TextChange)
    case pdf(PDFEdit)
    case native([NativeEdit])
    case docx(WordEdit)
    case pptx(SlideEdit)
    case keyx(KeynoteEdit)
    case grid(sheet: String, change: GridEdit)
    case formulas([FormulaEdit])
    case xlsx(sheet: String, cell: String, expected: Cell, value: Cell)
  }
  /// The caller supplies the trusted file format separately from the model's edit.
  public static func apply(
    json: Data, to data: Data, format: Format, assets: Assets = [:]
  ) throws -> Data {
    let edit = try decodeRequest(Edit.self, json: json)
    let required: Format
    switch edit {
    case .office(let target, _): required = target.format
    case .text(let kind, _):
      guard textCapabilities.contains(where: { $0.format == kind }) else {
        throw Failure.invalid("Choose a text format for a text edit")
      }
      required = kind
    case .native(let changes):
      guard let first = changes.first, changes.allSatisfy({ $0.format == first.format }) else {
        throw Failure.invalid("Supply edits for one native format")
      }
      required = first.format
    case .pdf: required = .pdf
    case .docx: required = .docx
    case .xlsx, .grid, .formulas: required = .xlsx
    case .pptx: required = .pptx
    case .keyx: required = .keyx
    }
    guard required == format else {
      throw Failure.invalid("The edit requires \(required.rawValue). Choose an edit for \(format.rawValue)")
    }
    return try apply(edit, to: data, assets: assets)
  }

  public static func apply(_ edit: Edit, to data: Data, assets: Assets = [:]) throws -> Data {
    switch edit {
    case .office(let target, let value): return try target.replace(with: value, in: data, assets: assets)
    case .text(let format, let change): return try editText(change, in: data, format: format)
    case .pdf(let op): return try editPDF(op, in: data, assets: assets)
    case .native(let changes): return try editNative(changes, in: data)
    case .docx(let change): return try editWord(change, in: data, assets: assets)
    case .pptx(let change):
      return try PowerPointTextEditor().applying(change, to: data, assets: assets)
    case .keyx(let change): return try editKeyx(change, in: data, assets: assets)
    case .grid(let name, let change):
      return try XLSXCellEditor().applying(change, sheet: name, to: data)
    case .formulas(let changes): return try editFormulas(changes,in:data)
    case .xlsx(let sheet, let cell, let expected, let value):
      func literal(_ cell: Cell) throws -> XLSXCellEditor.Value {
        switch cell {
        case .text(let string): return .text(string)
        case .number(let n, nil) where n.isFinite: return .number(n)
        default:
          throw Failure.unsupported("Supply an unformatted number or plain text for cell edits")
        }
      }
      let address = XLSXCellEditor.Address(sheetName: sheet, cell: cell)
      return try XLSXCellEditor().applyEdits(
        [.init(address: address, expected: literal(expected), replacement: literal(value))],
        to: data)
    }
  }
}

extension Authoring.Request {
  private enum Field: String, CodingKey {
    case format, master, brand, source, document, workbook, presentation, markdown, nativeTemplate
  }
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: Field.self)
    format = try values.decode(Authoring.Format.self, forKey: .format)
    master = try values.decodeIfPresent(Authoring.PowerPointMaster.self, forKey: .master)
    brand = try values.decodeIfPresent(Authoring.BrandKit.self, forKey: .brand)
    let keys = values.allKeys.filter { $0 != .format && $0 != .master && $0 != .brand }
    guard keys.count == 1, let key = keys.first else {
      throw Authoring.Failure.invalid(
        "Include exactly one of document, workbook, presentation, markdown, source or nativeTemplate"
      )
    }
    switch key {
    case .source: content = .source(try values.decode(String.self, forKey: key))
    case .nativeTemplate:
      content = .nativeTemplate(try values.decode(Authoring.NativeTemplate.self, forKey: key))
    case .document: content = .document(try values.decode(Authoring.Document.self, forKey: key))
    case .workbook: content = .workbook(try values.decode(Authoring.Workbook.self, forKey: key))
    case .presentation:
      content = .presentation(try values.decode(Authoring.Presentation.self, forKey: key))
    case .markdown: content = .markdown(try values.decode(String.self, forKey: key))
    case .format, .master, .brand: throw Authoring.Failure.invalid("Missing content")
    }
  }
  public func encode(to encoder: Encoder) throws {
    var values = encoder.container(keyedBy: Field.self)
    try values.encode(format, forKey: .format)
    try values.encodeIfPresent(master, forKey: .master)
    try values.encodeIfPresent(brand, forKey: .brand)
    switch content {
    case .source(let text): try values.encode(text, forKey: .source)
    case .nativeTemplate(let t): try values.encode(t, forKey: .nativeTemplate)
    case .document(let d): try values.encode(d, forKey: .document)
    case .workbook(let b): try values.encode(b, forKey: .workbook)
    case .presentation(let p): try values.encode(p, forKey: .presentation)
    case .markdown(let m): try values.encode(m, forKey: .markdown)
    }
  }
}
