import Foundation

#if canImport(PDFKit)
  import PDFKit
#endif

extension Authoring {
  /// One-based page numbers. A move destination is the final position.
  public enum PDFEdit: Codable, Sendable {
    case move(page: Int, to: Int)
    case remove(page: Int)
    case duplicate(page: Int)
    case rotate(page: Int, clockwise: Int)
    case insert(asset: String, at: Int)
    case note(page: Int, text: String)
  }

  #if canImport(PDFKit)
    static func checkedPDF(_ bytes: Data) throws -> PDFDocument {
      let limit = 64 * 1024 * 1024
      try Task.checkCancellation()
      guard bytes.count <= limit else { throw Failure.limit("Use a PDF up to 64 MiB") }
      guard bytes.starts(with: "%PDF-".utf8),
        bytes.suffix(1024).range(of: Data("%%EOF".utf8)) != nil,
        let provider = CGDataProvider(data: bytes as CFData), let file = CGPDFDocument(provider),
        !file.isEncrypted, let catalog = file.catalog
      else {
        throw Failure.invalid("Supply a complete, unencrypted PDF")
      }
      for key in ["AcroForm", "Perms", "OpenAction", "AA", "Collection"] {
        if CGPDFDictionaryGetObject(catalog, key, nil) {
          throw Failure.unsupported("PDF contains forms, permissions, actions or a portfolio")
        }
      }
      guard (1...1000).contains(file.numberOfPages) else {
        throw Failure.limit("Use 1–1000 PDF pages")
      }
      guard let doc = PDFDocument(data: bytes), !doc.isEncrypted, !doc.isLocked,
        doc.pageCount == file.numberOfPages
      else { throw Failure.invalid("Unreadable PDF pages") }
      for index in 0..<doc.pageCount {
        try Task.checkCancellation()
        guard let page = file.page(at: index + 1), let dictionary = page.dictionary,
          !CGPDFDictionaryGetObject(dictionary, "AA", nil)
        else {
          throw Failure.unsupported("Missing PDF page or page action")
        }
        let box = page.getBoxRect(.mediaBox)
        guard box.minX.isFinite, box.minY.isFinite, (1...14400).contains(box.width),
          (1...14400).contains(box.height)
        else { throw Failure.invalid("Invalid PDF page bounds") }
      }
      return doc
    }
  #endif
  public static func editPDF(_ edit: PDFEdit, in data: Data, assets: Assets = [:]) throws -> Data {
    #if canImport(PDFKit)
      let limit = 64 * 1024 * 1024
      let doc = try checkedPDF(data)
      let count = doc.pageCount
      var expected = count
      func page(_ number: Int) throws -> PDFPage {
        guard (1...count).contains(number), let result = doc.page(at: number - 1) else {
          throw Failure.invalid("Choose a page from 1 to \(count)")
        }
        return result
      }
      var donor: PDFDocument?
      switch edit {
      case .move(let from, let to):
        let original = try page(from)
        _ = try page(to)
        if from == to { return data }
        doc.removePage(at: from - 1)
        doc.insert(original, at: to - 1)
      case .remove(let number):
        _ = try page(number)
        guard count > 1 else { throw Failure.invalid("Keep at least one PDF page") }
        doc.removePage(at: number - 1)
        expected -= 1
      case .duplicate(let number):
        _ = try page(number)
        guard count < 1000 else { throw Failure.limit("At most 1000 pages") }
        donor = try checkedPDF(data)
        guard let copy = donor?.page(at: number - 1) else {
          throw Failure.invalid("Unable to copy page")
        }
        doc.insert(copy, at: number)
        expected += 1
      case .rotate(let number, let degrees):
        guard [-270, -180, -90, 90, 180, 270].contains(degrees) else {
          throw Failure.invalid("Rotate by 90, 180 or 270 degrees in either direction")
        }
        let original = try page(number)
        original.rotation = (original.rotation % 360 + degrees + 720) % 360
      case .insert(let key, let position):
        guard let asset = assets[key], (1...count + 1).contains(position) else {
          throw Failure.invalid(
            "Provide a PDF asset and an insertion position from 1 to \(count+1)")
        }
        guard asset.data.count <= limit - data.count else {
          throw Failure.limit("Combined PDFs exceed 64 MiB")
        }
        let other = try checkedPDF(asset.data)
        donor = other
        expected += other.pageCount
        guard expected <= 1000 else { throw Failure.limit("At most 1000 pages") }
        for index in 0..<other.pageCount {
          try Task.checkCancellation()
          guard let next = other.page(at: index) else {
            throw Failure.invalid("Missing insertion page")
          }
          doc.insert(next, at: position - 1 + index)
        }
      case .note(let number, let text):
        try checkText(text, limit: 8192)
        let target = try page(number)
        let box = target.bounds(for: .cropBox)
        guard !text.isEmpty, box.width >= 36, box.height >= 36, box.maxX.isFinite, box.maxY.isFinite
        else {
          throw Failure.invalid("Use a nonempty comment on a page at least 36 points across")
        }
        let note = PDFAnnotation(
          bounds: CGRect(x: box.maxX - 30, y: box.maxY - 30, width: 22, height: 22),
          forType: .text, withProperties: nil)
        note.contents = text
        target.addAnnotation(note)
      }
      try Task.checkCancellation()
      guard let bytes = withExtendedLifetime(donor, { doc.dataRepresentation() }),
        try checkedPDF(bytes).pageCount == expected
      else { throw Failure.invalid("PDF write verification failed") }
      return bytes
    #else
      throw Failure.unsupported("PDF editing requires PDFKit")
    #endif
  }
}
