import Foundation
import ZIPFoundation

extension Authoring {
  /// A bounded structural view. Actions are candidates. Validate a plan against the same revision.
  public struct EditContext: Codable, Sendable {
    public let format: Format
    public let actions: [String]
    public var pages: Int?
    public var slides: Int?
    public var slide: Int?
    public var pictures: Int?
    public var tables: Int?
    public var hasNotes: Bool?
    public var charts: Int?
    public var paragraphStyles: [String]?
    public var sheets: [String]?
    public var hasFormulas: Bool?
    public var example: String?
  }

  public static func editContext(in data: Data, format: Format, slide: Int? = nil) throws
    -> EditContext
  {
    try Task.checkCancellation()
    guard data.count <= 32 << 20 else { throw Failure.limit("Use files up to 32 MiB") }
    guard slide == nil || format == .pptx else { throw Failure.invalid("Use slide with PPTX") }
    var result = EditContext(
      format: format,
      actions: capabilities.first { $0.format == format }?.edit.filter { $0 != "office" } ?? [])
    switch format {
    case .pptx:
      let deck = try PowerPointTextEditor.Deck(data)
      guard !deck.isProtected else { throw Failure.unsupported("Protected presentation") }
      result.slides = deck.slides.count
      if let slide {
        guard slide > 0, slide <= deck.slides.count else {
          throw Failure.invalid("Select an existing slide starting at 1")
        }
        let parts = try AuthoringParts(data)
        let path = deck.slides[slide - 1].path
        let xml = try parts.xml(path)
        result.slide = slide
        result.charts = xml.all("c:chart").count
        result.pictures = xml.all("p:pic").count
        result.tables = xml.all("a:tbl").count
        result.hasNotes =
          parts.files[PowerPointTextEditor.rels(path)] == nil ? false : try parts.notes(path) != nil
      }
      result.example = #"{"notes":{"slide":1,"text":"Discuss costs"}}"#
    case .docx:
      let parts = try wordParts(data)
      let xml = try parts.xml(WordEditor.documentPath)
      if parts.files["word/styles.xml"] != nil {
        result.paragraphStyles = try parts.paragraphStyles().prefix(64).map { $0 }
      }
      result.tables = xml.all("w:tbl").count
      result.example = #"{"insertAfter":{"paragraph":1,"expected":"Draft","text":"Next"}}"#
    case .xlsx:
      let package = try SpreadsheetPackage(
        archive: Archive(data: data, accessMode: .read, pathEncoding: nil))
      guard !package.isSigned, package.sheets.count <= 64,
        package.sheets.allSatisfy({ $0.name.utf8.count <= 256 })
      else {
        throw Failure.unsupported("Use an unsigned workbook with up to 64 sheets")
      }
      let parts = try AuthoringParts(data)
      let hasFormulas = try package.sheets.contains { try !parts.xml($0.partPath).all("f").isEmpty }
      let labels =
        !hasFormulas
        && !parts.files.keys.contains { $0.hasPrefix("xl/charts/") || $0.hasPrefix("xl/tables/") }
      result = EditContext(
        format: format, actions: ["grid", "formulas", "office"], sheets: package.sheets.map(\.name),
        hasFormulas: hasFormulas)
      if labels {
        result.example =
          #"{"office":{"target":{"worksheetText":{"sheet":"Data","cell":"A1","expected":"Draft"}},"value":{"text":"Approved"}}}"#
      } else {
        result.example = #"{"grid":{"sheet":"Data","change":{"removeRow":{"_0":2}}}}"#
      }
    case .pdf:
      #if canImport(PDFKit)
        result.pages = try checkedPDF(data).pageCount
        result.example = #"{"rotate":{"page":1,"clockwise":90}}"#
      #else
        throw Failure.unsupported("PDF editing requires PDFKit")
      #endif
    default:
      guard EditPlan.textFormats.contains(format), data.count <= 8_000_000,
        let text = String(
          data: data.dropFirst(data.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0), encoding: .utf8)
      else {
        throw Failure.unsupported("Use a supported UTF-8 source up to 8 MB")
      }
      _ = try source(text, as: format)
      result.example =
        [.csv, .tsv].contains(format)
        ? #"{"cell":{"row":1,"column":1,"expected":"A","value":"B"}}"#
        : #"{"replace":{"find":"Draft","with":"Approved"}}"#
    }
    return result
  }

  public static func inspectForPlan(_ data: Data, format: Format, offset: Int = 0, limit: Int = 20)
    throws -> OfficePage
  {
    if [.pptx, .xlsx, .docx].contains(format) {
      return try inspectOffice(data, format: format, offset: offset, limit: limit)
    }
    guard offset == 0, (1...100).contains(limit) else {
      throw Failure.invalid("Use offset zero for text or PDF")
    }
    _ = try editContext(in: data, format: format)
    return OfficePage(format: format, targets: [], nextOffset: nil, skipped: 0)
  }
}
