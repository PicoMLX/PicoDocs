#if canImport(PDFKit)
  import PDFKit
  import Foundation
  import Testing
  @testable import PicoDocs

  struct AuthoringPDFEditTests {
    typealias A = Authoring
    func make(_ title: String) throws -> Data { try A.pdf(document: .init([.heading(title)])) }

    @Test func editablePages() throws {
      let source = try make("Summary")
      let other = try A.pdf(
        document: .init([.paragraph("First"), .pageBreak, .paragraph("Second")]))
      var bytes = try A.apply(
        .pdf(.insert(asset: "extra", at: 1)), to: source, assets: ["extra": .init(other)])
      func update(_ edit: A.PDFEdit) throws {
        let encoded = try JSONEncoder().encode(A.Edit.pdf(edit))
        bytes = try A.apply(JSONDecoder().decode(A.Edit.self, from: encoded), to: bytes)
      }
      try update(.move(page: 3, to: 1))
      try update(.duplicate(page: 2))
      try update(.rotate(page: 3, clockwise: 90))
      try update(.remove(page: 2))
      try update(.note(page: 1, text: "確認 ☕"))
      let file = try #require(PDFDocument(data: bytes))
      #expect(file.pageCount == 3)
      for (index, title) in ["Summary", "First", "Second"].enumerated() {
        #expect(file.page(at: index)?.string?.contains(title) == true)
      }
      #expect(file.page(at: 1)?.rotation == 90)
      #expect(file.page(at: 0)?.annotations.first?.contents == "確認 ☕")
      #expect(PDFDocument(data: source)?.pageCount == 1)
    }

    @Test func refusesUnsafePDFEdits() throws {
      let data = try make("Report")
      let invalid: [A.PDFEdit] = [
        .remove(page: 1), .duplicate(page: Int.min), .move(page: 1, to: Int.max),
        .rotate(page: 1, clockwise: 91), .insert(asset: "missing", at: 2),
        .note(page: 0, text: "note"),
      ]
      for op in invalid { #expect(throws: (any Error).self) { try A.editPDF(op, in: data) } }
      for bytes in [Data(), Data("%PDF-1.4\n%%EOF".utf8), Data(data.prefix(200))] {
        #expect(throws: (any Error).self) { try A.editPDF(.duplicate(page: 1), in: bytes) }
      }
    }
  }
#endif
